import CalendarCore
import CalendarTestSupport
import Testing

@Suite(.timeLimit(.minutes(1))) struct InventedCalendarTests {
    private let berlin = Zone("Europe/Berlin")!

    private func week(_ month: Int, _ day: Int) throws -> (InventedCalendar, TimeSpan) {
        let date = try #require(CivilDate(year: 2027, month: month, day: day)), monday = try #require(date.adding(days: -date.weekday.rawValue))
        let next = try #require(monday.adding(days: 7)), time = try #require(EventTime.allDay(start: monday, end: next))
        return (InventedCalendar(around: date, in: berlin), time.span(daysIn: berlin))
    }

    @Test func theSameDayGivesTheSameEvents() throws {
        #expect(try week(6, 2).0.events == week(6, 5).0.events)
        #expect(try week(6, 2).0.events != week(6, 9).0.events)
    }

    @Test func everybodyIsInvented() throws {
        let events = try week(6, 2).0.events
        var people = events.flatMap { $0.guests.items.map(\.person) }
        for event in events { if case .other(let person) = event.organizer { people.append(person) } }
        #expect(people.count > 5)
        for person in people {
            let address = try #require(person.address).text.untrustedValue
            #expect(address.hasSuffix("@example.com") || address.hasSuffix("@example.net"))
        }
    }

    @Test func aWeekWithChangedDates() async throws {
        let (calendar, range) = try week(6, 2), source = ScriptedSource(calendar)
        let list = try await source.events(in: InventedCalendar.work, overlapping: range)
        let found = Expansion(list.events, in: range, daysIn: berlin, limit: 100)
        // Five stand-ups less the cancelled one, the review and the offer.
        #expect(found.dates.count == 6 && found.unclear.isEmpty)
        let moved = try #require(found.dates.first { $0.event.id == EventID("standup-1") })
        let standup = try #require(EventID("standup")), key = try #require(moved.key)
        #expect(try list.date(of: standup, key: key) == moved)
        #expect(try list.date(of: standup, key: nil) == nil)
        #expect(OccurrenceKey(key.description) == key)
        #expect(source.calls == [.events(InventedCalendar.work, range)])
    }

    @Test func slowAndFailing() async throws {
        let (calendar, range) = try week(6, 2), source = ScriptedSource(calendar)
        source.fail(with: .unavailable)
        await #expect(throws: SourceError.unavailable) { try await source.calendars() }
        source.fail(with: nil)
        let other = try #require(CalendarID("other"))
        await #expect(throws: SourceError.refused) { try await source.events(in: other, overlapping: range) }

        source.stall()
        let waiting = Task { try await source.calendars() }
        while source.stalledCount == 0 { await Task.yield() }
        source.release()
        #expect(try await waiting.value.count == 3)

        source.stall()
        let cancelled = Task { try await source.calendars() }
        while source.stalledCount == 0 { await Task.yield() }
        cancelled.cancel()
        await #expect(throws: SourceError.cancelled) { try await cancelled.value }
        #expect(source.stalledCount == 0)
    }

    @Test func busyTimes() async throws {
        let (calendar, range) = try week(3, 24), source = ScriptedSource(calendar)
        let times = try #require(try await source.busyTimes(in: [InventedCalendar.personal, InventedCalendar.work], range: range, daysIn: berlin))
        // The gym twice, the dentist, the private evening, four stand-ups, the review and the offer. Not the birthday.
        #expect(times.busy.count == 10)
    }
}
