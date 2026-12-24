import CalendarCore
import Testing

private func date(_ y: Int, _ m: Int, _ d: Int) throws -> CivilDate { try #require(CivilDate(year: y, month: m, day: d)) }

private func time(_ y: Int, _ m: Int, _ d: Int, _ hour: Int, _ minute: Int = 0) throws -> CivilTime {
    try #require(CivilTime(date: date(y, m, d), hour: hour, minute: minute))
}

@Suite struct CivilDateTests {
    @Test func everyDayInTheRange() throws {
        var expected = (year: 1, month: 1, day: 1)
        for number in try date(1, 1, 1).dayNumber...date(9999, 12, 31).dayNumber {
            guard let date = CivilDate(dayNumber: number), date.dayNumber == number,
                  (date.year, date.month, date.day) == expected
            else {
                Issue.record("wrong at \(number)")
                return
            }
            expected.day += 1
            if expected.day > CivilDate.days(inMonth: expected.month, of: expected.year) { expected = (expected.year, expected.month + 1, 1) }
            if expected.month > 12 { expected = (expected.year + 1, 1, 1) }
        }
        #expect(expected.year == 10_000)
    }

    @Test func knownDates() throws {
        #expect(try date(1970, 1, 1).dayNumber == 0)
        #expect(try date(2000, 3, 1).dayNumber == 11_017)
        #expect(try date(1970, 1, 1).weekday == .thursday)
        #expect(try date(2026, 12, 23).weekday == .wednesday)
        #expect(try date(1, 1, 1).weekday == .monday)
        #expect(try date(2027, 3, 8).description == "2027-03-08")
    }

    @Test func datesThatDoNotExist() throws {
        #expect(CivilDate(year: 2027, month: 2, day: 29) == nil)
        #expect(CivilDate(year: 1900, month: 2, day: 29) == nil)
        #expect(CivilDate(year: 2000, month: 2, day: 29) != nil)
        #expect(CivilDate(year: 2027, month: 4, day: 31) == nil)
        #expect(CivilDate(year: 2027, month: 13, day: 1) == nil)
        #expect(CivilDate(year: 0, month: 1, day: 1) == nil)
        #expect(CivilDate(year: 10_000, month: 1, day: 1) == nil)
        #expect(try date(9999, 12, 31).adding(days: 1) == nil)
        #expect(try date(2027, 1, 1).adding(days: .max) == nil)
        #expect(try CivilTime(date: date(2027, 1, 1), hour: 24, minute: 0) == nil)
        #expect(try CivilTime(date: date(2027, 1, 1), hour: 23, minute: 59, second: 60) == nil)
    }
}

@Suite struct ZoneTests {
    @Test(arguments: ["PST", "GMT+2", "GMT+0200", "", "../etc/passwd", "Europe/Nowhere", "Europe/Berlin\n", "/"])
    func refusedNames(_ name: String) { #expect(Zone(name) == nil) }

    @Test(arguments: ["UTC", "Europe/Berlin", "America/Argentina/Buenos_Aires", "Etc/GMT+5"])
    func knownNames(_ name: String) { #expect(Zone(name)?.name == name) }

    /// Local time, and the moments in UTC at which a clock there shows it.
    @Test func clockChanges() throws {
        let berlin = try #require(Zone("Europe/Berlin"))
        let utc = { (t: CivilTime) in ZonedTime(t, in: .utc).instant }
        #expect(try berlin.reading(of: time(2027, 3, 28, 1, 59)) == .once(utc(time(2027, 3, 28, 0, 59))))
        #expect(try berlin.reading(of: time(2027, 3, 28, 2, 30)) == .skipped(utc(time(2027, 3, 28, 1, 30))))
        #expect(try berlin.reading(of: time(2027, 3, 28, 3)) == .once(utc(time(2027, 3, 28, 1))))
        #expect(try berlin.reading(of: time(2027, 10, 31, 2, 30)) == .twice(utc(time(2027, 10, 31, 0, 30)), utc(time(2027, 10, 31, 1, 30))))
        #expect(try berlin.reading(of: time(2027, 10, 31, 3)) == .once(utc(time(2027, 10, 31, 2))))
    }

    @Test func unusualZones() throws {
        let utc = { (t: CivilTime) in ZonedTime(t, in: .utc).instant }
        // Half an hour of summer time.
        let lordHowe = try #require(Zone("Australia/Lord_Howe"))
        #expect(try lordHowe.reading(of: time(2027, 10, 3, 2, 15)) == .skipped(utc(time(2027, 10, 2, 15, 45))))
        #expect(try lordHowe.reading(of: time(2027, 4, 4, 1, 45)) == .twice(utc(time(2027, 4, 3, 14, 45)), utc(time(2027, 4, 3, 15, 15))))
        // Samoa skipped a whole day.
        let apia = try #require(Zone("Pacific/Apia"))
        for hour in [0, 12, 23] {
            #expect(try apia.reading(of: time(2011, 12, 30, hour)) == .skipped(utc(time(2011, 12, 30, 10).advanced(hours: hour))))
        }
        #expect(try apia.reading(of: time(2011, 12, 29, 23)) == .once(utc(time(2011, 12, 30, 9))))
        #expect(try apia.reading(of: time(2011, 12, 31, 0)) == .once(utc(time(2011, 12, 30, 10))))
        let nepal = try #require(Zone("Asia/Kathmandu"))
        #expect(try nepal.reading(of: time(2027, 1, 1, 5, 45)) == .once(utc(time(2027, 1, 1, 0))))
    }

    /// Every half hour of a year, in both directions.
    @Test(arguments: ["Europe/Berlin", "America/New_York", "Australia/Lord_Howe", "Africa/Casablanca", "Pacific/Kiritimati", "America/St_Johns"])
    func momentsSurviveTheWayThroughTheClock(_ name: String) throws {
        let zone = try #require(Zone(name))
        let start = try ZonedTime(time(2027, 1, 1, 0), in: .utc).instant.secondsSince1970
        for step in 0..<(366 * 48) {
            let instant = Instant(secondsSince1970: start + step * 1800)
            #expect(ZonedTime(instant, in: zone)?.instant == instant)
        }
    }

    @Test func farAwayMoments() {
        for seconds in [Int.min, Int.max, -100_000_000_000, 300_000_000_000] {
            #expect(ZonedTime(Instant(secondsSince1970: seconds), in: .utc) == nil)
        }
    }
}

extension CivilTime {
    fileprivate func advanced(hours: Int) throws -> CivilTime {
        let instant = ZonedTime(self, in: .utc).instant
        return try #require(Zone.utc.civilTime(at: Instant(secondsSince1970: instant.secondsSince1970 + hours * 3600)))
    }
}

@Suite struct EventTimeTests {
    @Test(arguments: ["Pacific/Kiritimati", "Etc/GMT+12", "Europe/Berlin", "UTC"])
    func noZoneMovesAnAllDayEvent(_ name: String) throws {
        let zone = try #require(Zone(name))
        let event = try #require(EventTime.allDay(start: date(2027, 3, 28), end: date(2027, 3, 29)))
        #expect(try event.kind == .allDay(start: date(2027, 3, 28), end: date(2027, 3, 29)))
        let span = event.span(daysIn: zone)
        #expect(try zone.civilTime(at: span.start) == time(2027, 3, 28, 0))
        #expect(try zone.civilTime(at: span.end) == time(2027, 3, 29, 0))
        // The day on which the clocks are put forward has 23 hours.
        #expect(span.end.secondsSince1970 - span.start.secondsSince1970 == (name == "Europe/Berlin" ? 23 : 24) * 3600)
    }

    @Test func order() throws {
        #expect(try EventTime.allDay(start: date(2027, 1, 2), end: date(2027, 1, 2)) == nil)
        let berlin = try #require(Zone("Europe/Berlin")), newYork = try #require(Zone("America/New_York"))
        let departure = try ZonedTime(time(2027, 5, 1, 13), in: berlin)
        // Earlier on the clock, but later.
        let arrival = try ZonedTime(time(2027, 5, 1, 12, 30), in: newYork)
        #expect(EventTime.timed(start: departure, end: arrival) != nil)
        #expect(EventTime.timed(start: arrival, end: departure) == nil)
        #expect(EventTime.timed(start: arrival, end: arrival) != nil)
        // From the first to the second 02:30 of the same night.
        let first = try ZonedTime(time(2027, 10, 31, 2, 30), in: berlin)
        let second = try ZonedTime(time(2027, 10, 31, 2, 30), in: berlin, isSecond: true)
        #expect(EventTime.timed(start: first, end: second) != nil)
        #expect(EventTime.timed(start: second, end: first) == nil)
        #expect(try !ZonedTime(time(2027, 6, 1, 2), in: berlin, isSecond: true).isSecond)
    }

    @Test func overlapping() throws {
        func span(_ a: Int, _ b: Int) throws -> TimeSpan { try #require(TimeSpan(from: .init(secondsSince1970: a), to: .init(secondsSince1970: b))) }
        #expect(try span(0, 10).overlaps(span(9, 20)))
        #expect(try !span(0, 10).overlaps(span(10, 20)))
        #expect(try !span(10, 20).overlaps(span(0, 10)))
        #expect(try span(5, 5).overlaps(span(0, 10)))
        #expect(try span(0, 10).overlaps(span(5, 5)))
        #expect(try span(0, 0).overlaps(span(0, 10)))
        #expect(try !span(10, 10).overlaps(span(0, 10)))
        #expect(TimeSpan(from: .init(secondsSince1970: 1), to: .init(secondsSince1970: 0)) == nil)
    }

    /// Whether the system knows time zones at all.
    @Test func missingZones() {
        #expect(Zone.hasData())
        #expect(!Zone.hasData { _, _ in nil } && !Zone.hasData { _, _ in 0 })
        // Without summer time.
        #expect(!Zone.hasData { zone, _ in ["Europe/Berlin": 3600, "America/Los_Angeles": -28_800, "Asia/Kolkata": 19_800][zone] })
    }
}
