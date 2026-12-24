/// A repeating event's first time and how it repeats.
package struct Series: Sendable, Hashable {
    package let time: EventTime
    package let repeats: Repeats

    package init(time: EventTime, repeats: Repeats) {
        self.time = time
        self.repeats = repeats
    }

    package struct Occurrence: Sendable, Hashable {
        package let key: OccurrenceKey
        package let time: EventTime
    }

    package struct Occurrences: Sendable, Equatable {
        package let items: [Occurrence]
        /// There are more in the range than were asked for.
        package let isCut: Bool
    }

    /// The dates that overlap `range`, in order.
    ///
    /// The first date always belongs to the series, whether or not the rule fits it. A date whose time is skipped
    /// when the clocks are put forward is left out and doesn't count (RFC 5545 section 3.3.10). Of a time that
    /// comes twice, the first is meant.
    /// - Parameters:
    ///   - zone: where the days of an all-day event begin and end.
    ///   - limit: most dates to give.
    ///   - work: a limit for more than this series.
    package func occurrences(in range: TimeSpan, daysIn zone: Zone, limit: Int, work: WorkLimit? = nil) throws(RepeatError) -> Occurrences {
        var found: [Occurrence] = []
        // From before the first date that can reach into the range, to after the last one that can start in it.
        let length = time.span(daysIn: zone).length
        guard let lower = Self.date(range.start.secondsSince1970 - length - 2 * 86_400),
              let upper = Self.date(range.end.secondsSince1970 + 2 * 86_400)
        else { throw .tooMuchWork }

        func take(_ time: EventTime, _ key: OccurrenceKey) {
            if !repeats.removed.contains(key), time.span(daysIn: zone).overlaps(range) { found.append(Occurrence(key: key, time: time)) }
        }
        try forEachByRule(from: lower, through: upper, work) { (time, key) -> Bool in
            take(time, key)
            return found.count <= limit
        }
        let given = Set(found.map(\.key))
        for key in repeats.added where !given.contains(key) {
            if let time = self.time.starting(at: key) { take(time, key) }
        }
        found.sort { $0.key < $1.key }
        return Occurrences(items: Array(found.prefix(limit)), isCut: found.count > limit)
    }

    /// Whether the series has this date.
    package func contains(_ key: OccurrenceKey, work: WorkLimit? = nil) throws(RepeatError) -> Bool {
        if repeats.removed.contains(key) { return false }
        if repeats.added.contains(key) { return true }
        return try position(byRule: key, work: work) != nil
    }

    /// How many dates the first one and the rule give before `key`. Nil if they don't give `key`.
    func position(byRule key: OccurrenceKey, work: WorkLimit? = nil) throws(RepeatError) -> Int? {
        guard let start = time.starting(at: key), let day = start.startDate.adding(days: 1) else { return nil }
        var count = 0
        var position: Int?
        var lower = CivilDate(dayNumber: day.dayNumber - 2) ?? day
        if case .count = repeats.rule?.end { lower = time.startDate }
        try forEachByRule(from: lower, through: day, work) { _, other in
            if other == key { position = count }
            count += 1
            return other < key
        }
        return position
    }

    /// The first date and those that the rule gives, in order, with those taken out.
    /// - Parameter body: returns whether to go on.
    private func forEachByRule(
        from lower: CivilDate, through upper: CivilDate, _ work: WorkLimit?, _ body: (EventTime, OccurrenceKey) -> Bool
    ) throws(RepeatError) {
        guard body(time, OccurrenceKey(time)), let rule = repeats.rule else { return }
        var left = Int.max
        if case .count(let count) = rule.end { left = count - 1 }
        var dates = RuleDates(rule, first: time.startDate, from: lower, through: upper, work: work)
        while left > 0, let date = try dates.next() {
            guard let next = time.starting(on: date) else { continue }
            let key = OccurrenceKey(next)
            switch (rule.end, key) {
            case (.date(let last), _): if date > last { return }
            case (.instant(let last), .instant(let start)): if start > last { return }
            case (.instant(let last), .date(let day)):
                // Some programs write a moment for whole days too. Its day in UTC is meant.
                if let end = Zone.utc.civilTime(at: last), day > end.date { return }
            default: break
            }
            left -= 1
            guard body(next, key) else { return }
        }
    }

    private static func date(_ seconds: Int) -> CivilDate? { Zone.utc.civilTime(at: Instant(secondsSince1970: seconds))?.date }
}

extension TimeSpan {
    var length: Int { end.secondsSince1970 - start.secondsSince1970 }
}

extension EventTime {
    package var startDate: CivilDate {
        switch kind {
        case .allDay(let start, _): start
        case .timed(let start, _): start.civil.date
        }
    }

    /// The same event on another date, at the same time on the clock and just as long (RFC 5545 section 3.8.5.3).
    /// Nil if the time doesn't exist on that date.
    package func starting(on date: CivilDate) -> EventTime? {
        switch kind {
        case .allDay(let start, let end): return date.adding(days: end.dayNumber - start.dayNumber).flatMap { .allDay(start: date, end: $0) }
        case .timed(let start, _):
            guard let civil = CivilTime(date: date, hour: start.civil.hour, minute: start.civil.minute, second: start.civil.second) else { return nil }
            if case .skipped = start.zone.reading(of: civil) { return nil }
            return starting(at: ZonedTime(civil, in: start.zone))
        }
    }

    /// The same event at another moment. Nil if `key` is of the other kind.
    package func starting(at key: OccurrenceKey) -> EventTime? {
        switch (kind, key) {
        case (.allDay, .date(let date)): starting(on: date)
        case (.timed(let start, _), .instant(let instant)): ZonedTime(instant, in: start.zone).flatMap { starting(at: $0) }
        default: nil
        }
    }

    private func starting(at start: ZonedTime) -> EventTime? {
        guard case .timed(let oldStart, let oldEnd) = kind else { return nil }
        let length = oldEnd.instant.secondsSince1970 - oldStart.instant.secondsSince1970
        return ZonedTime(Instant(secondsSince1970: start.instant.secondsSince1970 + length), in: oldEnd.zone).flatMap { .timed(start: start, end: $0) }
    }
}
