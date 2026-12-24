import CalendarCore
import Foundation
import Testing

private func date(_ text: some StringProtocol) throws -> CivilDate {
    let number = try #require(Int(String(text).filter { $0 != "-" }))
    return try #require(CivilDate(year: number / 10_000, month: number / 100 % 100, day: number % 100))
}

private func allDay(_ first: String, days: Int = 1) throws -> EventTime {
    let start = try date(first), end = try #require(start.adding(days: days))
    return try #require(EventTime.allDay(start: start, end: end))
}

/// - Parameter clock: `09:30`.
private func timed(_ day: String, _ clock: String, in name: String = "Europe/Berlin", minutes: Int = 60) throws -> EventTime {
    let zone = try #require(Zone(name)), parts = clock.split(separator: ":").compactMap { Int($0) }
    let civil = try #require(CivilTime(date: date(day), hour: parts[0], minute: parts[1]))
    let start = ZonedTime(civil, in: zone)
    let end = try #require(ZonedTime(Instant(secondsSince1970: start.instant.secondsSince1970 + minutes * 60), in: zone))
    return try #require(EventTime.timed(start: start, end: end))
}

private func years(_ from: Int, _ to: Int) throws -> TimeSpan {
    try #require(TimeSpan(from: allDay("\(from)-01-01").span(daysIn: .utc).start, to: allDay("\(to)-01-01").span(daysIn: .utc).start))
}

private func series(_ time: EventTime, _ lines: String...) throws -> Series {
    try Series(time: time, repeats: Repeats(lines: lines, for: time))
}

/// The starts, as `2027-03-28` or `2027-03-28T09:30:00`.
private func starts(_ series: Series, _ range: TimeSpan, limit: Int = 100) throws -> [String] {
    try series.occurrences(in: range, daysIn: .utc, limit: limit).items.map {
        switch $0.time.kind {
        case .allDay(let start, _): start.description
        case .timed(let start, _): start.civil.description
        }
    }
}

@Suite struct RuleFixtureTests {
    /// The dates that python-dateutil gives for random rules. See scripts/make-rule-fixture.py.
    @Test(arguments: [1, 2])
    func sameDatesAsAnotherImplementation(part: Int) throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/rules-\(part).txt")
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").dropFirst()
        #expect(lines.count == 750)
        let range = try years(1990, 2100)
        for line in lines {
            let fields = line.split(separator: "|"), expected = try fields[2].split(separator: ",").map { try date($0).description }
            let series = try series(allDay(String(fields[1])), "RRULE:\(fields[0])")
            #expect(try starts(series, range, limit: 12) == expected, "\(line)")
            // Starting to look later gives the same dates.
            if expected.count > 3 {
                let later = try #require(TimeSpan(from: allDay(expected[2]).span(daysIn: .utc).start, to: range.end))
                #expect(try starts(series, later, limit: 10) == Array(expected.dropFirst(2)), "\(line)")
            }
            // Reading what is written gives the same rule.
            let rule = try #require(series.repeats.rule)
            #expect(try RecurrenceRule(rule.description) == rule)
            #expect(try Repeats(lines: series.repeats.lines, for: series.time) == series.repeats)
        }
    }

    /// Splitting at any date changes nothing.
    @Test(arguments: [1, 2])
    func splittingKeepsAllDates(part: Int) throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/rules-\(part).txt")
        let range = try years(1990, 2100)
        for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n").dropFirst().prefix(300) {
            let fields = line.split(separator: "|")
            let whole = try series(allDay(String(fields[1])), "RRULE:\(fields[0])")
            let dates = try whole.occurrences(in: range, daysIn: .utc, limit: 8).items
            guard dates.count > 2 else { continue }
            let index = dates.count / 2, parts = try whole.split(at: dates[index].key)
            #expect(try starts(#require(parts.before), range) == starts(whole, range).prefix(index).map(\.self), "\(line)")
            #expect(try starts(parts.after, range, limit: 8 - index) == dates[index...].map { $0.time.startDate.description }, "\(line)")
        }
    }
}

@Suite struct SeriesTests {
    @Test func staysAtTheSameTimeOnTheClock() throws {
        let weekly = try series(timed("2027-03-21", "09:30"), "RRULE:FREQ=WEEKLY;COUNT=3")
        let found = try weekly.occurrences(in: years(2027, 2028), daysIn: .utc, limit: 9).items
        #expect(try starts(weekly, years(2027, 2028)) == ["2027-03-21T09:30:00", "2027-03-28T09:30:00", "2027-04-04T09:30:00"])
        let seconds = found.map { $0.time.span(daysIn: .utc).start.secondsSince1970 }
        // The first week is an hour shorter.
        #expect(seconds[1] - seconds[0] == 7 * 86_400 - 3600)
        #expect(seconds[2] - seconds[1] == 7 * 86_400)
    }

    @Test func aSkippedTimeIsLeftOutAndDoesNotCount() throws {
        let daily = try series(timed("2027-03-27", "02:30"), "RRULE:FREQ=DAILY;COUNT=3")
        #expect(try starts(daily, years(2027, 2028)) == ["2027-03-27T02:30:00", "2027-03-29T02:30:00", "2027-03-30T02:30:00"])
    }

    @Test func aTimeThatComesTwiceIsTakenOnce() throws {
        let daily = try series(timed("2027-10-30", "02:30"), "RRULE:FREQ=DAILY;COUNT=3")
        let found = try daily.occurrences(in: years(2027, 2028), daysIn: .utc, limit: 9).items
        #expect(found.count == 3)
        #expect(found[1].time.span(daysIn: .utc).start.secondsSince1970 - found[0].time.span(daysIn: .utc).start.secondsSince1970 == 86_400)
    }

    @Test func everyDateIsAsLongAsTheFirst() throws {
        let nights = try series(timed("2027-03-26", "22:00", minutes: 480), "RRULE:FREQ=DAILY;COUNT=3")
        for night in try nights.occurrences(in: years(2027, 2028), daysIn: .utc, limit: 9).items {
            let span = night.time.span(daysIn: .utc)
            #expect(span.end.secondsSince1970 - span.start.secondsSince1970 == 8 * 3600)
        }
    }

    @Test func unusualZones() throws {
        // Half an hour of summer time, and a day that Samoa left out.
        let lordHowe = try series(timed("2027-10-02", "02:15", in: "Australia/Lord_Howe"), "RRULE:FREQ=DAILY;COUNT=2")
        #expect(try starts(lordHowe, years(2027, 2028)) == ["2027-10-02T02:15:00", "2027-10-04T02:15:00"])
        let apia = try series(timed("2011-12-28", "12:00", in: "Pacific/Apia"), "RRULE:FREQ=DAILY;COUNT=4")
        #expect(try starts(apia, years(2011, 2013)) == ["2011-12-28T12:00:00", "2011-12-29T12:00:00", "2011-12-31T12:00:00", "2012-01-01T12:00:00"])
    }

    @Test func daysThatNotEveryMonthHas() throws {
        #expect(try starts(series(allDay("2024-02-29"), "RRULE:FREQ=YEARLY"), years(2024, 2034)) == ["2024-02-29", "2028-02-29", "2032-02-29"])
        #expect(try starts(series(allDay("2027-01-31"), "RRULE:FREQ=MONTHLY"), years(2027, 2028))
            == ["2027-01-31", "2027-03-31", "2027-05-31", "2027-07-31", "2027-08-31", "2027-10-31", "2027-12-31"])
        #expect(try starts(series(allDay("2027-01-31"), "RRULE:FREQ=MONTHLY;BYMONTHDAY=-1;COUNT=3"), years(2027, 2028)) == ["2027-01-31", "2027-02-28", "2027-03-31"])
    }

    @Test func weekNumberTakesTheWeekdayFromTheFirstDate() throws {
        #expect(try starts(series(allDay("2027-05-19"), "RRULE:FREQ=YEARLY;BYWEEKNO=20;COUNT=3"), years(2027, 2032)) == ["2027-05-19", "2028-05-17", "2029-05-16"])
    }

    @Test func positionsCountInTheWholePeriod() throws {
        // The first of Wednesday to Friday is the Wednesday, which in the first week was before the first date.
        let weekly = try series(allDay("2029-09-21"), "RRULE:FREQ=WEEKLY;COUNT=3;BYDAY=WE,TH,FR;BYSETPOS=1")
        #expect(try starts(weekly, years(2029, 2030)) == ["2029-09-21", "2029-09-26", "2029-10-03"])
        // The last working day of the year isn't known before the year is over.
        let yearly = try series(allDay("2027-12-31"), "RRULE:FREQ=YEARLY;BYMONTH=6,12;BYDAY=FR;BYSETPOS=-1")
        let toOctober = try #require(TimeSpan(from: allDay("2028-01-01").span(daysIn: .utc).start, to: allDay("2028-10-01").span(daysIn: .utc).start))
        #expect(try starts(yearly, toOctober) == [])
    }

    @Test func aWeekCanReachIntoTheYearBefore() throws {
        // Week 1 of 2015, which has 53 weeks, starts on 29 December 2014.
        let weeks = try series(allDay("2014-12-01"), "RRULE:FREQ=YEARLY;BYWEEKNO=-53;BYDAY=WE,TH")
        #expect(try starts(weeks, years(2014, 2016)) == ["2014-12-01", "2014-12-31", "2015-01-01"])
    }

    @Test func addedAndRemovedDates() throws {
        let days = try series(allDay("2027-01-01"), "RRULE:FREQ=DAILY;COUNT=4", "EXDATE;VALUE=DATE:20270101,20270103", "RDATE;VALUE=DATE:20270104,20270110")
        #expect(try starts(days, years(2027, 2028)) == ["2027-01-02", "2027-01-04", "2027-01-10"])
        let times = try series(timed("2027-01-01", "09:00"), "RRULE:FREQ=DAILY;COUNT=3", "EXDATE;TZID=Europe/Berlin:20270102T090000", "RDATE:20270105T100000Z")
        #expect(try starts(times, years(2027, 2028)) == ["2027-01-01T09:00:00", "2027-01-03T09:00:00", "2027-01-05T11:00:00"])
    }

    @Test func datesThatReachIntoTheRange() throws {
        let long = try series(allDay("2027-01-01", days: 10), "RRULE:FREQ=MONTHLY")
        let range = try #require(TimeSpan(from: allDay("2027-03-10").span(daysIn: .utc).start, to: allDay("2027-04-01").span(daysIn: .utc).start))
        #expect(try starts(long, range) == ["2027-03-01"])
    }

    @Test func theLastMoment() throws {
        #expect(try starts(series(timed("2027-01-01", "09:00"), "RRULE:FREQ=DAILY;UNTIL=20270103T080000Z"), years(2027, 2028)).count == 3)
        #expect(try starts(series(timed("2027-01-01", "09:00"), "RRULE:FREQ=DAILY;UNTIL=20270103T075959Z"), years(2027, 2028)).count == 2)
        #expect(try starts(series(timed("2027-01-01", "09:00"), "RRULE:FREQ=DAILY;UNTIL=20270103"), years(2027, 2028)).count == 3)
    }

    @Test(.timeLimit(.minutes(1))) func workHasALimit() throws {
        let never = try series(allDay("2027-01-01"), "RRULE:FREQ=YEARLY;BYMONTH=2;BYMONTHDAY=30")
        #expect(try starts(never, years(2027, 5000)) == ["2027-01-01"])
        #expect(throws: RepeatError.tooMuchWork) { try starts(never, years(2027, 9999)) }
        let counting = try series(allDay("0001-01-01"), "RRULE:FREQ=DAILY;COUNT=999999999")
        #expect(throws: RepeatError.tooMuchWork) { try starts(counting, years(2027, 2028)) }
        // Without a count there's no need to go through the past.
        #expect(try starts(series(allDay("0001-01-01"), "RRULE:FREQ=DAILY"), years(2027, 2028), limit: 1000).count == 365)
        let cut = try series(allDay("2027-01-01"), "RRULE:FREQ=DAILY").occurrences(in: years(2027, 2028), daysIn: .utc, limit: 5)
        #expect(cut.isCut && cut.items.count == 5)
    }

    @Test(arguments: [
        ("FREQ=HOURLY", RepeatError.unsupported), ("FREQ=DAILY;BYHOUR=9", .unsupported), ("FREQ=DAILY;RSCALE=HEBREW", .unsupported),
        ("", .malformed), ("INTERVAL=2", .malformed), ("FREQ=DAILY;FREQ=DAILY", .malformed), ("FREQ=DAILY;INTERVAL=0", .malformed),
        ("FREQ=DAILY;COUNT=2;UNTIL=20270101", .malformed), ("FREQ=DAILY;COUNT=99999999999999999999", .malformed), ("FREQ=WEEKLY;BYDAY=1MO", .malformed),
        ("FREQ=WEEKLY;BYMONTHDAY=1", .malformed), ("FREQ=MONTHLY;BYDAY=XX", .malformed), ("FREQ=MONTHLY;BYDAY=é", .malformed), ("FREQ=MONTHLY;BYMONTHDAY=0", .malformed),
        ("FREQ=MONTHLY;BYMONTHDAY=1,,2", .malformed), ("FREQ=DAILY;BYSETPOS=1", .malformed), ("FREQ=DAILY;X-OTHER=1", .malformed),
    ])
    func refusedRules(_ text: String, _ error: RepeatError) { #expect(throws: error) { try RecurrenceRule(text) } }

    @Test func refusedLines() throws {
        let day = try allDay("2027-01-01"), time = try timed("2027-01-01", "09:00")
        #expect(throws: RepeatError.unsupported) { try Repeats(lines: ["RRULE:FREQ=DAILY", "RRULE:FREQ=WEEKLY"], for: day) }
        #expect(throws: RepeatError.unsupported) { try Repeats(lines: ["EXRULE:FREQ=DAILY"], for: day) }
        #expect(throws: RepeatError.unsupported) { try Repeats(lines: ["RDATE;VALUE=PERIOD:20270101T000000Z/PT1H"], for: time) }
        #expect(throws: RepeatError.unsupported) { try Repeats(lines: ["EXDATE:20270101"], for: time) }
        #expect(throws: RepeatError.unsupported) { try Repeats(lines: ["EXDATE;TZID=Mars/Base:20270101T090000"], for: time) }
        #expect(throws: RepeatError.malformed) { try Repeats(lines: ["EXDATE:2027"], for: time) }
        let many = "EXDATE;VALUE=DATE:" + (0...Repeats.Limit.dates).compactMap { CivilDate(dayNumber: $0)?.description.filter { $0 != "-" } }.joined(separator: ",")
        #expect(throws: RepeatError.tooLong) { try Repeats(lines: [many], for: day) }
    }
}

@Suite struct SeriesChangeTests {
    @Test func removingOne() throws {
        let days = try series(allDay("2027-01-01"), "RRULE:FREQ=DAILY;COUNT=3")
        #expect(try starts(days.removing(.date(date("2027-01-02"))), years(2027, 2028)) == ["2027-01-01", "2027-01-03"])
        #expect(throws: RepeatError.noSuchDate) { try days.removing(.date(date("2027-01-04"))) }
        #expect(throws: RepeatError.noSuchDate) { try days.removing(.date(date("2027-01-02"))).removing(.date(date("2027-01-02"))) }
    }

    @Test func splittingTimes() throws {
        let days = try series(timed("2027-03-26", "09:00"), "RRULE:FREQ=DAILY;COUNT=5", "EXDATE:20270327T080000Z,20270329T070000Z")
        let keys = try days.occurrences(in: years(2027, 2028), daysIn: .utc, limit: 9).items.map(\.key)
        #expect(keys.count == 3)
        let parts = try days.split(at: keys[1])
        #expect(try starts(#require(parts.before), years(2027, 2028)) == ["2027-03-26T09:00:00"])
        #expect(try starts(parts.after, years(2027, 2028)) == ["2027-03-28T09:00:00", "2027-03-30T09:00:00"])
        #expect(parts.before?.repeats.removed.count == 1 && parts.after.repeats.removed.count == 1)
        #expect(try days.split(at: keys[0]).before == nil)
    }

    @Test func anAddedDateCannotStartARule() throws {
        let days = try series(allDay("2027-01-01"), "RRULE:FREQ=WEEKLY", "RDATE;VALUE=DATE:20270105")
        #expect(throws: RepeatError.needsNewRule) { try days.split(at: .date(date("2027-01-05"))) }
    }

    @Test func movingTheTime() throws {
        let old = try series(timed("2027-03-26", "09:00"), "RRULE:FREQ=DAILY;UNTIL=20270329T070000Z", "EXDATE:20270327T080000Z")
        // Later on the clock: the last date is still the last one.
        let new = try old.moved(to: timed("2027-03-26", "15:00"))
        #expect(try starts(new, years(2027, 2028)) == ["2027-03-26T15:00:00", "2027-03-28T15:00:00", "2027-03-29T15:00:00"])
        let later = try old.moved(to: timed("2027-03-27", "08:00"))
        #expect(try starts(later, years(2027, 2028)) == ["2027-03-27T08:00:00", "2027-03-29T08:00:00", "2027-03-30T08:00:00"])
        let days = try series(timed("2027-03-26", "09:00"), "RRULE:FREQ=WEEKLY;BYDAY=FR;UNTIL=20270409T070000Z").moved(to: allDay("2027-03-26"))
        #expect(try starts(days, years(2027, 2028)) == ["2027-03-26", "2027-04-02", "2027-04-09"])
    }

    @Test func movingToADayThatTheRuleDoesNotName() throws {
        let tuesdays = try series(timed("2027-01-05", "09:00"), "RRULE:FREQ=WEEKLY;BYDAY=TU")
        #expect(throws: RepeatError.needsNewRule) { try tuesdays.moved(to: timed("2027-01-06", "09:00")) }
        #expect(try starts(tuesdays.moved(to: timed("2027-01-05", "10:00")), years(2027, 2028), limit: 1) == ["2027-01-05T10:00:00"])
    }
}
