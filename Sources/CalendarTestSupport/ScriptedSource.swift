package import CalendarCore
import Synchronization

/// A provider that exists only in memory. A test can make it slow, let it fail, and see what it was asked for.
package final class ScriptedSource: CalendarSource {
    package enum Call: Sendable, Equatable {
        case calendars
        case events(CalendarID, TimeSpan)
        case event(EventID, CalendarID)
        case busyTimes([CalendarID], TimeSpan)
    }

    private struct State {
        var entries: [CalendarEntry]
        var events: [Event]
        var calls: [Call] = []
        var failure: SourceError?
        var isStalled = false
        var stalled: [Int: CheckedContinuation<Void, Never>] = [:]
        var nextID = 0
    }

    private let state: Mutex<State>

    package init(entries: [CalendarEntry], events: [Event]) { state = Mutex(State(entries: entries, events: events)) }

    package convenience init(_ calendar: InventedCalendar) { self.init(entries: InventedCalendar.entries, events: calendar.events) }

    /// What it was asked for, in order.
    package var calls: [Call] { state.withLock { $0.calls } }
    /// How many calls are waiting because of ``stall()``.
    package var stalledCount: Int { state.withLock { $0.stalled.count } }

    /// All events as they are now.
    package var events: [Event] { state.withLock { $0.events } }

    /// Changes the calendar, as its owner or an approved change does.
    package func change(_ body: (inout [Event]) -> Void) { state.withLock { body(&$0.events) } }

    /// Every call fails like this from now on, or works again.
    package func fail(with error: SourceError?) { state.withLock { $0.failure = error } }

    /// Every call waits from now on, until ``release()`` or until its task is cancelled.
    package func stall() { state.withLock { $0.isStalled = true } }

    package func release() {
        let waiting = state.withLock { state in
            state.isStalled = false
            defer { state.stalled = [:] }
            return state.stalled.values
        }
        for continuation in waiting { continuation.resume() }
    }

    package func calendars() async throws(SourceError) -> [CalendarEntry] {
        try await begin(.calendars)
        return state.withLock { $0.entries }
    }

    package func events(in calendar: CalendarID, overlapping range: TimeSpan) async throws(SourceError) -> EventList {
        try await begin(.events(calendar, range))
        return try events(in: calendar)
    }

    package func event(_ id: EventID, in calendar: CalendarID) async throws(SourceError) -> EventList {
        try await begin(.event(id, calendar))
        return EventList(try events(in: calendar).events.filter { event in
            if case .changedDate(id, _) = event.repetition { true } else { event.id == id }
        })
    }

    package func busyTimes(in calendars: [CalendarID], range: TimeSpan, daysIn zone: Zone) async throws(SourceError) -> BusyTimes? {
        try await begin(.busyTimes(calendars, range))
        var spans: [TimeSpan] = []
        for calendar in calendars {
            let expansion = Expansion(try events(in: calendar).events, in: range, daysIn: zone, limit: 10_000)
            guard let times = BusyTimes(expansion, in: range, daysIn: zone) else { return nil }
            spans += times.busy
        }
        return BusyTimes(spans, in: range)
    }

    private func events(in calendar: CalendarID) throws(SourceError) -> EventList {
        let (isKnown, events) = state.withLock { state in
            (state.entries.contains { $0.id == calendar }, state.events.filter { $0.calendar == calendar })
        }
        guard isKnown else { throw .refused }
        return EventList(events)
    }

    private func begin(_ call: Call) async throws(SourceError) {
        let id = state.withLock { state in
            state.calls.append(call)
            state.nextID += 1
            return state.nextID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let goesOn = state.withLock { state in
                    if !state.isStalled || Task.isCancelled { return true }
                    state.stalled[id] = continuation
                    return false
                }
                if goesOn { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.stalled.removeValue(forKey: id) }?.resume()
        }
        if Task.isCancelled { throw .cancelled }
        if let failure = state.withLock({ $0.failure }) { throw failure }
    }
}
