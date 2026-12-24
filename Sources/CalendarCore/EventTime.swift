/// A time on the clock in a zone. The clock time counts, not the moment: if a country changes its rules, a
/// meeting at nine stays at nine.
package struct ZonedTime: Sendable, Hashable, CustomStringConvertible {
    package let civil: CivilTime
    package let zone: Zone
    /// The second of two, when the clocks are put back and a time comes twice.
    package let isSecond: Bool

    /// - Parameter isSecond: ignored where the time comes only once.
    package init(_ civil: CivilTime, in zone: Zone, isSecond: Bool = false) {
        self.civil = civil
        self.zone = zone
        if isSecond, case .twice = zone.reading(of: civil) { self.isSecond = true } else { self.isSecond = false }
    }

    /// Nil outside the years 1 to 9999.
    package init?(_ instant: Instant, in zone: Zone) {
        guard let civil = zone.civilTime(at: instant) else { return nil }
        self.civil = civil
        self.zone = zone
        if case .twice(_, instant) = zone.reading(of: civil) { isSecond = true } else { isSecond = false }
    }

    package var instant: Instant {
        switch zone.reading(of: civil) {
        case .once(let instant), .skipped(let instant): instant
        case .twice(let first, let second): isSecond ? second : first
        }
    }

    package var description: String { "\(civil)[\(zone)]\(isSecond ? " (second)" : "")" }
}

/// When an event is.
package struct EventTime: Sendable, Hashable {
    package enum Kind: Sendable, Hashable {
        /// Whole days, without times, so that no time zone can move them to another day. `end` is the first
        /// day after the event.
        case allDay(start: CivilDate, end: CivilDate)
        /// `end` isn't part of the event. Start and end can be in different zones, such as for a flight.
        case timed(start: ZonedTime, end: ZonedTime)
    }

    package let kind: Kind

    private init(kind: Kind) { self.kind = kind }

    /// - Parameter end: the first day after the event. Nil if that isn't after `start`.
    package static func allDay(start: CivilDate, end: CivilDate) -> EventTime? {
        start < end ? EventTime(kind: .allDay(start: start, end: end)) : nil
    }

    /// Nil if the end is before the start. They can be the same, as for a reminder.
    package static func timed(start: ZonedTime, end: ZonedTime) -> EventTime? {
        start.instant <= end.instant ? EventTime(kind: .timed(start: start, end: end)) : nil
    }

    package var isAllDay: Bool { if case .allDay = kind { true } else { false } }

    /// The moments from start to end.
    /// - Parameter zone: where the days of an all-day event begin and end. It changes nothing else.
    package func span(daysIn zone: Zone) -> TimeSpan {
        switch kind {
        case .timed(let start, let end): TimeSpan(start: start.instant, end: end.instant)
        case .allDay(let start, let end): TimeSpan(start: Self.firstMoment(of: start, in: zone), end: Self.firstMoment(of: end, in: zone))
        }
    }

    private static func firstMoment(of date: CivilDate, in zone: Zone) -> Instant {
        ZonedTime(CivilTime(date: date, hour: 0, minute: 0)!, in: zone).instant
    }
}

/// From `start` up to, but not including, `end`.
package struct TimeSpan: Sendable, Hashable {
    package let start: Instant
    package let end: Instant

    init(start: Instant, end: Instant) {
        self.start = start
        // A whole day that a zone skipped has no moments.
        self.end = max(start, end)
    }

    /// Nil if `end` is before `start`.
    package init?(from start: Instant, to end: Instant) {
        guard start <= end else { return nil }
        self.start = start
        self.end = end
    }

    /// Whether they share a moment. A span without length counts as the moment at which it starts.
    package func overlaps(_ other: TimeSpan) -> Bool {
        if start == other.start { return true }
        return start < other.end && other.start < end
    }
}
