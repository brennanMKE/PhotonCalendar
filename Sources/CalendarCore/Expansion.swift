/// One date on which an event takes place.
package struct EventDate: Sendable, Equatable {
    /// The event that says what happens: the series, or the event for a date that was changed by itself.
    package let event: Event
    package let time: EventTime
    /// Nil if the event doesn't repeat.
    package let key: OccurrenceKey?

    package init(event: Event, time: EventTime, key: OccurrenceKey?) {
        self.event = event
        self.time = time
        self.key = key
    }
}

/// The dates of several events within a range.
package struct Expansion: Sendable, Equatable {
    /// By start.
    package let dates: [EventDate]
    /// Events that take place at times that couldn't be worked out. While there are any, nobody may say that the
    /// owner is free.
    package let unclear: [Event]
    /// Some dates are missing because there were too many.
    package let isCut: Bool

    /// - Parameters:
    ///   - events: of one calendar, each with its changed dates if it has any.
    ///   - zone: where the days of all-day events begin and end.
    ///   - limit: most dates.
    package init(_ events: [Event], in range: TimeSpan, daysIn zone: Zone, limit: Int) {
        var changed: [EventID: Set<OccurrenceKey>] = [:]
        for case let (id, key) in events.compactMap(\.changedDate) { changed[id, default: []].insert(key) }

        let work = WorkLimit()
        var dates: [EventDate] = [], unclear: [Event] = [], isCut = false
        for event in events where event.status != .cancelled {
            switch event.repetition {
            case .none:
                if event.time.span(daysIn: zone).overlaps(range) { dates.append(EventDate(event: event, time: event.time, key: nil)) }
            case .changedDate(_, let key):
                if event.time.span(daysIn: zone).overlaps(range) { dates.append(EventDate(event: event, time: event.time, key: key)) }
            case .unreadable: unclear.append(event)
            case .series(let repeats):
                let without = changed[event.id] ?? []
                do throws(RepeatError) {
                    // Those that were changed are left out below, so ask for that many more.
                    let found = try Series(time: event.time, repeats: repeats).occurrences(in: range, daysIn: zone, limit: limit + without.count, work: work)
                    dates += found.items.filter { !without.contains($0.key) }.map { EventDate(event: event, time: $0.time, key: $0.key) }
                    isCut = isCut || found.isCut
                } catch {
                    unclear.append(event)
                }
            }
        }
        let sorted = dates.map { (start: $0.time.span(daysIn: zone).start, date: $0) }.sorted { $0.start < $1.start }.map(\.date)
        self.dates = Array(sorted.prefix(limit))
        self.unclear = unclear
        self.isCut = isCut || sorted.count > limit
    }
}

extension Event {
    fileprivate var changedDate: (EventID, OccurrenceKey)? {
        if case .changedDate(let id, let key) = repetition { (id, key) } else { nil }
    }
}
