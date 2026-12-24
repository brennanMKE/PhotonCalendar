import CalendarCore
import Testing

@Suite struct ExpansionTests {
    private func day(_ number: Int, length: Int = 1) throws -> EventTime {
        let start = try #require(CivilDate(year: 2027, month: 1, day: number)), end = try #require(start.adding(days: length))
        return try #require(EventTime.allDay(start: start, end: end))
    }

    private func event(_ id: String, _ time: EventTime, _ repetition: Event.Repetition = .none, status: Event.Status = .confirmed) throws -> Event {
        try Event(id: #require(EventID(id)), calendar: #require(CalendarID("a")), version: #require(EventVersion("1")),
                  time: time, repetition: repetition, status: status, organizer: .owner)
    }

    private func daily(_ rule: String = "RRULE:FREQ=DAILY;COUNT=5") throws -> Event {
        try event("daily", day(1), .series(Repeats(lines: [rule], for: day(1))))
    }

    private func changed(_ number: Int, to time: EventTime, status: Event.Status = .confirmed) throws -> Event {
        try event("daily-\(number)", time, .changedDate(of: #require(EventID("daily")), OccurrenceKey(day(number))), status: status)
    }

    private func expand(_ events: [Event], from: Int = 1, to: Int = 31, limit: Int = 100) throws -> Expansion {
        let range = try #require(TimeSpan(from: day(from).span(daysIn: .utc).start, to: day(to).span(daysIn: .utc).start))
        return Expansion(events, in: range, daysIn: .utc, limit: limit)
    }

    private func days(_ expansion: Expansion) -> [Int] { expansion.dates.map(\.time.startDate.day) }

    @Test func changedDatesTakeThePlaceOfTheOriginal() throws {
        let moved = try changed(2, to: day(20)), cancelled = try changed(4, to: day(4), status: .cancelled)
        for events in [[moved, try daily(), cancelled], [try daily(), cancelled, moved]] {
            let found = try expand(events)
            #expect(days(found) == [1, 3, 5, 20])
            #expect(found.dates.last?.event.id == EventID("daily-2"))
            #expect(try found.dates.last?.key == OccurrenceKey(day(2)))
        }
        // The date was moved out of the range, or into it.
        #expect(try days(expand([daily(), moved], to: 4)) == [1, 3])
        #expect(try days(expand([daily(), moved], from: 15)) == [20])
    }

    @Test func cancelledEventsAreLeftOut() throws {
        #expect(try days(expand([event("a", day(3), status: .cancelled), event("b", day(2)), event("c", day(1), status: .tentative)])) == [1, 2])
    }

    @Test func whatCannotBeWorkedOutIsReported() throws {
        let hourly = try event("hourly", day(1), .unreadable(.unsupported))
        let endless = try event("endless", day(1), .series(Repeats(lines: ["RRULE:FREQ=DAILY;COUNT=5"], for: day(1))))
        let found = try expand([hourly, endless])
        #expect(found.unclear.map(\.id) == [hourly.id])
        #expect(found.dates.count == 5)
    }

    /// Each of them alone could be worked out.
    @Test func manyLongSeriesAreUnclear() throws {
        let first = try #require(CivilDate(year: 1650, month: 1, day: 1)), time = try #require(EventTime.allDay(start: first, end: first.adding(days: 1)!))
        let events = try (1...30).map { number in
            try event("e\(number)", time, .series(try Repeats(lines: ["RRULE:FREQ=DAILY;COUNT=999999999"], for: time)))
        }
        let result = try expand(events)
        #expect(!result.dates.isEmpty && result.unclear.count > 20 && result.unclear.count < 30)
    }

    @Test func limit() throws {
        let found = try expand([daily("RRULE:FREQ=DAILY"), event("late", day(2))], limit: 3)
        #expect(found.isCut)
        #expect(days(found) == [1, 2, 2])
        #expect(try !expand([daily()], limit: 5).isCut)
        // Changed dates don't use up the limit.
        let few = try expand([daily(), changed(1, to: day(1), status: .cancelled), changed(2, to: day(2), status: .cancelled)], limit: 3)
        #expect(days(few) == [3, 4, 5] && !few.isCut)
    }
}
