/// When somebody is busy: spans in order that don't touch each other.
///
/// It says nothing about what an event is, nor how many there are at a time.
package struct BusyTimes: Sendable, Equatable {
    package let range: TimeSpan
    package let busy: [TimeSpan]

    /// - Parameter spans: in any order. What lies outside `range` is cut off.
    package init(_ spans: some Sequence<TimeSpan>, in range: TimeSpan) {
        let inside = spans.compactMap { TimeSpan(from: max($0.start, range.start), to: min($0.end, range.end)) }.filter { $0.length > 0 }
        var merged: [TimeSpan] = []
        for span in inside.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, span.start <= last.end {
                merged[merged.count - 1] = TimeSpan(start: last.start, end: max(last.end, span.end))
            } else {
                merged.append(span)
            }
        }
        self.range = range
        busy = merged
    }

    /// Nil if it isn't certain when all events are: then nobody may say that the owner is free.
    /// - Parameter zone: where the days of all-day events begin and end.
    package init?(_ expansion: Expansion, in range: TimeSpan, daysIn zone: Zone) {
        guard expansion.unclear.allSatisfy({ !$0.isBusy }), !expansion.isCut else { return nil }
        self.init(expansion.dates.lazy.filter(\.event.isBusy).map { $0.time.span(daysIn: zone) }, in: range)
    }

    /// The times in between.
    package var free: [TimeSpan] {
        var free: [TimeSpan] = []
        var start = range.start
        for span in busy {
            if start < span.start { free.append(TimeSpan(start: start, end: span.start)) }
            start = span.end
        }
        if start < range.end { free.append(TimeSpan(start: start, end: range.end)) }
        return free
    }
}

/// The hours in which free time is looked for, on the clock of a zone.
package struct DayHours: Sendable, Equatable {
    package let days: Set<Weekday>
    /// Minutes after midnight on the clock.
    package let from: Int
    package let to: Int
    package let zone: Zone

    /// Nil unless `from` is before `to` and both are within one day. `to` can be midnight, 1440.
    package init?(days: Set<Weekday>, from: Int, to: Int, in zone: Zone) {
        guard 0 <= from, from < to, to <= 1440, !days.isEmpty else { return nil }
        self.days = days
        self.from = from
        self.to = to
        self.zone = zone
    }

    /// Most days to look at in one search.
    package static let dayLimit = 1000

    /// These hours on each day that touches `range`, at most ``dayLimit`` of them.
    func spans(in range: TimeSpan) -> [TimeSpan] {
        guard var day = zone.civilTime(at: range.start)?.date else { return [] }
        var spans: [TimeSpan] = []
        for _ in 0..<Self.dayLimit {
            guard let start = moment(from, on: day), start < range.end else { break }
            if days.contains(day.weekday), let end = moment(to, on: day), let span = TimeSpan(from: max(start, range.start), to: min(end, range.end)) {
                spans.append(span)
            }
            guard let next = day.adding(days: 1) else { break }
            day = next
        }
        return spans
    }

    private func moment(_ minutes: Int, on day: CivilDate) -> Instant? {
        guard let day = minutes == 1440 ? day.adding(days: 1) : day else { return nil }
        let minutes = minutes % 1440
        return CivilTime(date: day, hour: minutes / 60, minute: minutes % 60).map { ZonedTime($0, in: zone).instant }
    }
}

extension BusyTimes {
    /// Free times of at least `length` seconds within these hours, in order.
    ///
    /// Each is as long as possible, so a meeting can start anywhere in it. Hours that run on into the next day, as
    /// with the whole day, are joined.
    package func freeTimes(of length: Int, within hours: DayHours, limit: Int) -> LimitedList<TimeSpan> {
        // What isn't within the hours counts as busy.
        let allowed = BusyTimes(hours.spans(in: range), in: range)
        let taken = BusyTimes(busy + allowed.free, in: range)
        return LimitedList(taken.free.lazy.filter { $0.length >= max(1, length) }, limit: limit)
    }
}
