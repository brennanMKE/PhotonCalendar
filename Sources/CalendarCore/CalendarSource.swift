/// Reads calendars at a provider. Making changes is separate: see `Changes`.
///
/// Every call can take long, so no HTTP request may wait for one. Calls can overlap. They end soon when the task is
/// cancelled.
package protocol CalendarSource: Sendable {
    /// All of the owner's calendars.
    func calendars() async throws(SourceError) -> [CalendarEntry]

    /// What is needed to know all events that overlap `range`: single events, series, and each date of those series that
    /// was changed or cancelled by itself. There may be others too.
    func events(in calendar: CalendarID, overlapping range: TimeSpan) async throws(SourceError) -> EventList

    /// One event, and if it is a series, its dates that were changed or cancelled by themselves. Empty if there is none.
    func event(_ id: EventID, in calendar: CalendarID) async throws(SourceError) -> EventList

    /// When the owner is busy in these calendars. It asks for nothing more than that, if the provider can do so.
    /// Nil if it isn't certain.
    /// - Parameter zone: where the days of all-day events begin and end.
    func busyTimes(in calendars: [CalendarID], range: TimeSpan, daysIn zone: Zone) async throws(SourceError) -> BusyTimes?
}

/// A calendar as the provider describes it.
package struct CalendarEntry: Sendable, Equatable {
    package let id: CalendarID
    /// Whether others can see it. Yes if the provider doesn't tell.
    package let isShared: Bool
    package let isWritable: Bool

    package init(id: CalendarID, isShared: Bool, isWritable: Bool) {
        self.id = id
        self.isShared = isShared
        self.isWritable = isWritable
    }
}

package struct EventList: Sendable, Equatable {
    package let events: [Event]
    /// There were more than the provider's code reads.
    package let isCut: Bool

    package init(_ events: [Event], isCut: Bool = false) {
        self.events = events
        self.isCut = isCut
    }
}

/// Why a provider gave no answer. Holds no text from it.
package enum SourceError: Error, Sendable, Hashable {
    /// No connection, or the provider has a problem.
    case unavailable
    /// The login isn't accepted any more. Only the owner can change that.
    case loginRefused
    /// The login doesn't allow this, or there is no such calendar.
    case refused
    /// Too many requests. Later it works again.
    case tooManyRequests
    /// The answer couldn't be understood, or was too large.
    case unreadable
    case cancelled
}

extension OccurrenceKey: CustomStringConvertible {
    /// Such as `20270328` or `20270328T070000Z`.
    package var description: String {
        switch self {
        case .date(let date): "\(DateText.date(date))"
        case .instant(let instant): "\(DateText.utc(instant))"
        }
    }

    /// Reads what ``description`` writes.
    package init?(_ text: some StringProtocol) {
        switch DateText(text) {
        case .date(let date): self = .date(date)
        case .utc(let instant): self = .instant(instant)
        case .clock, nil: return nil
        }
    }
}

extension EventList {
    /// The event as it takes place on the date named by `key`.
    ///
    /// Nil if there is none, also without a key for an event that repeats, since that doesn't say which date.
    package func date(of id: EventID, key: OccurrenceKey?) throws(RepeatError) -> EventDate? {
        if let key {
            let changed = events.first { if case .changedDate(id, key) = $0.repetition { true } else { false } }
            if let changed { return EventDate(event: changed, time: changed.time, key: key) }
        }
        guard let event = events.first(where: { $0.id == id }) else { return nil }
        switch (event.repetition, key) {
        case (.none, nil): return EventDate(event: event, time: event.time, key: nil)
        case (.changedDate(_, let own), nil): return EventDate(event: event, time: event.time, key: own)
        case (.unreadable(let error), _): throw error
        case (.series(let repeats), let key?):
            guard let time = try Series(time: event.time, repeats: repeats).time(of: key) else { return nil }
            return EventDate(event: event, time: time, key: key)
        // Google gives each date an id of its own.
        case (.changedDate(_, let own), let key?) where own == key: return EventDate(event: event, time: event.time, key: own)
        case (.none, _), (.changedDate, _), (.series, nil): return nil
        }
    }
}

extension Series {
    /// When the date named by `key` takes place. Nil if the series doesn't have it.
    package func time(of key: OccurrenceKey) throws(RepeatError) -> EventTime? {
        guard try contains(key) else { return nil }
        return key == OccurrenceKey(time) ? time : time.starting(at: key)
    }
}
