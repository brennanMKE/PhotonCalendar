import CalendarCore
import Testing

@Suite struct FreeBusyTests {
    private let berlin = Zone("Europe/Berlin")!

    private func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Instant {
        let date = try #require(CivilDate(year: 2027, month: month, day: day))
        return ZonedTime(try #require(CivilTime(date: date, hour: hour, minute: minute)), in: berlin).instant
    }

    private func span(_ from: Instant, _ to: Instant) throws -> TimeSpan { try #require(TimeSpan(from: from, to: to)) }

    private func event(_ time: EventTime, isBusy: Bool = true, status: Event.Status = .confirmed, _ repetition: Event.Repetition = .none) throws -> Event {
        try Event(id: #require(EventID("e")), calendar: #require(CalendarID("c")), version: #require(EventVersion("1")), time: time,
                  repetition: repetition, status: status, isBusy: isBusy, organizer: .owner)
    }

    private func timed(_ from: Instant, _ to: Instant) throws -> EventTime {
        let start = try #require(ZonedTime(from, in: berlin)), end = try #require(ZonedTime(to, in: berlin))
        return try #require(EventTime.timed(start: start, end: end))
    }

    @Test func merging() throws {
        func s(_ from: Int, _ to: Int) throws -> TimeSpan { try span(.init(secondsSince1970: from), .init(secondsSince1970: to)) }
        let times = try BusyTimes([s(50, 60), s(10, 20), s(15, 30), s(30, 35), s(12, 13), s(90, 200), s(-5, 2), s(70, 70), s(300, 400)], in: s(0, 100))
        #expect(try times.busy == [s(0, 2), s(10, 35), s(50, 60), s(90, 100)])
        #expect(try times.free == [s(2, 10), s(35, 50), s(60, 90)])
        #expect(try BusyTimes([], in: s(0, 100)).free == [s(0, 100)])
        #expect(try BusyTimes([s(-1, 101)], in: s(0, 100)).free.isEmpty)
    }

    @Test func whatCountsAsBusy() throws {
        let day = try #require(CivilDate(year: 2027, month: 6, day: 2)), next = try #require(day.adding(days: 1))
        let events = try [
            event(#require(EventTime.allDay(start: day, end: next))), event(timed(at(6, 3, 23), at(6, 4, 1))),
            event(timed(at(6, 5, 9), at(6, 5, 10)), isBusy: false), event(timed(at(6, 5, 11), at(6, 5, 12)), status: .cancelled),
        ]
        let range = try span(at(6, 1, 0), at(6, 8, 0))
        let times = try #require(BusyTimes(Expansion(events, in: range, daysIn: berlin, limit: 100), in: range, daysIn: berlin))
        #expect(try times.busy == [span(at(6, 2, 0), at(6, 3, 0)), span(at(6, 3, 23), at(6, 4, 1))])
    }

    @Test func nobodyIsFreeIfItIsNotCertain() throws {
        let range = try span(at(6, 1, 0), at(6, 8, 0)), time = try timed(at(6, 5, 9), at(6, 5, 10))
        func times(_ events: [Event], limit: Int = 100) -> BusyTimes? {
            BusyTimes(Expansion(events, in: range, daysIn: berlin, limit: limit), in: range, daysIn: berlin)
        }
        #expect(try times([event(time, .unreadable(.unsupported))]) == nil)
        #expect(try times([event(time), event(time)], limit: 1) == nil)
        // It doesn't matter when an event is that leaves the owner free.
        #expect(try times([event(time, isBusy: false, .unreadable(.unsupported))])?.busy == [])
    }

    @Test func freeTimesWithinHours() throws {
        let hours = try #require(DayHours(days: [.monday, .tuesday, .wednesday, .thursday, .friday], from: 9 * 60, to: 17 * 60, in: berlin))
        // Friday 4 June to Tuesday 8 June.
        let range = try span(at(6, 4, 12), at(6, 8, 10))
        let times = try BusyTimes([span(at(6, 4, 13), at(6, 4, 16, 30)), span(at(6, 7, 8), at(6, 7, 11))], in: range)
        #expect(try times.freeTimes(of: 3600, within: hours, limit: 10).items == [span(at(6, 4, 12), at(6, 4, 13)), span(at(6, 7, 11), at(6, 7, 17)), span(at(6, 8, 9), at(6, 8, 10))])
        #expect(try times.freeTimes(of: 1800, within: hours, limit: 10).items.contains(span(at(6, 4, 16, 30), at(6, 4, 17))))
        let cut = times.freeTimes(of: 3600, within: hours, limit: 1)
        #expect(cut.isCut && cut.items.count == 1)
        #expect(times.freeTimes(of: 9 * 3600, within: hours, limit: 10).items.isEmpty)
    }

    /// The clocks change on 28 March and 31 October, both Sundays.
    @Test func daysWith23And25Hours() throws {
        let wholeDay = try #require(DayHours(days: Set(Weekday.allCases), from: 0, to: 1440, in: berlin))
        for (month, day, length) in [(3, 28, 23), (10, 31, 25), (6, 1, 24)] {
            let start = try at(month, day, 0), next = try #require(CivilDate(year: 2027, month: month, day: day)?.adding(days: 1))
            let range = try span(start, at(next.month, next.day, 0))
            #expect(BusyTimes([], in: range).freeTimes(of: 1, within: wholeDay, limit: 5).items == [range])
            #expect(range.end.secondsSince1970 - range.start.secondsSince1970 == length * 3600)
        }
        // Nights are joined, so a free weekend is one long time.
        let weekend = try span(at(3, 26, 12), at(3, 29, 12))
        #expect(BusyTimes([], in: weekend).freeTimes(of: 1, within: wholeDay, limit: 5).items == [weekend])
        // Nine o'clock is nine o'clock on each side of the change.
        let mornings = try #require(DayHours(days: Set(Weekday.allCases), from: 540, to: 600, in: berlin))
        #expect(try BusyTimes([], in: weekend).freeTimes(of: 1, within: mornings, limit: 5).items
            == [span(at(3, 27, 9), at(3, 27, 10)), span(at(3, 28, 9), at(3, 28, 10)), span(at(3, 29, 9), at(3, 29, 10))])
    }

    @Test func hoursThatCannotBe() {
        #expect(DayHours(days: [.monday], from: 600, to: 600, in: berlin) == nil)
        #expect(DayHours(days: [.monday], from: -1, to: 600, in: berlin) == nil)
        #expect(DayHours(days: [.monday], from: 0, to: 1441, in: berlin) == nil)
        #expect(DayHours(days: [], from: 0, to: 60, in: berlin) == nil)
    }
}
