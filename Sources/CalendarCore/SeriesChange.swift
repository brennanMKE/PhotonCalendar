/// Which dates of a repeating event a change is for. There is no default: the agent has to say it.
package enum ChangeScope: Sendable, Hashable, CaseIterable { case thisOne, thisAndLater, all }

extension Series {
    /// Takes one date out.
    package func removing(_ key: OccurrenceKey) throws(RepeatError) -> Series {
        guard try contains(key) else { throw .noSuchDate }
        guard repeats.removed.count < Repeats.Limit.dates else { throw .tooLong }
        return Series(time: time, repeats: Repeats(rule: repeats.rule, added: repeats.added.subtracting([key]), removed: repeats.removed.union([key])))
    }

    /// Splits the series before one date. Together the two have the same dates as before.
    /// - Returns: `before` is nil if `key` is the first date: then the change is for all of them.
    package func split(at key: OccurrenceKey) throws(RepeatError) -> (before: Series?, after: Series) {
        guard try contains(key) else { throw .noSuchDate }
        guard key != OccurrenceKey(time) else { return (nil, self) }
        // An added date doesn't follow the rule, so the rule can't go on from it.
        guard let rule = repeats.rule, let position = try position(byRule: key), let start = time.starting(at: key) else { throw .needsNewRule }

        let lastBefore: RecurrenceRule.End
        switch key {
        case .date(let date):
            guard let day = date.adding(days: -1) else { throw .noSuchDate }
            lastBefore = .date(day)
        case .instant(let instant): lastBefore = .instant(Instant(secondsSince1970: instant.secondsSince1970 - 1))
        }
        var endAfter = rule.end
        if case .count(let count) = rule.end { endAfter = .count(count - position) }
        let before = Repeats(rule: rule.ending(lastBefore), added: repeats.added.filter { $0 < key }, removed: repeats.removed.filter { $0 < key })
        let after = Repeats(rule: rule.ending(endAfter), added: repeats.added.filter { $0 > key }, removed: repeats.removed.filter { $0 > key })
        return (Series(time: time, repeats: before), Series(time: start, repeats: after))
    }

    /// Moves all dates, so that the first one is at `new`. Dates that were added or taken out move along.
    ///
    /// Fails with `needsNewRule` where it isn't clear what the owner would expect, such as moving "every Tuesday"
    /// to a Wednesday.
    package func moved(to new: EventTime) throws(RepeatError) -> Series {
        guard new.isAllDay == time.isAllDay else {
            guard repeats.added.isEmpty, repeats.removed.isEmpty, new.startDate == time.startDate else { throw .needsNewRule }
            return Series(time: new, repeats: Repeats(rule: try repeats.rule.map { rule throws(RepeatError) in try rule.ending(end(of: rule, movedTo: new, by: 0)) }))
        }
        let days = new.startDate.dayNumber - time.startDate.dayNumber
        if days != 0, let rule = repeats.rule {
            guard !rule.namesDays, rule.frequency == .daily || rule.frequency == .weekly || (repeats.added.isEmpty && repeats.removed.isEmpty)
            else { throw .needsNewRule }
        }
        func move(_ keys: Set<OccurrenceKey>) throws(RepeatError) -> Set<OccurrenceKey> {
            var moved: Set<OccurrenceKey> = []
            for key in keys {
                guard let date = time.starting(at: key)?.startDate.adding(days: days) else { throw .needsNewRule }
                // A time that is skipped on that date isn't in the new series either way.
                if let time = new.starting(on: date) { moved.insert(OccurrenceKey(time)) }
            }
            return moved
        }
        var rule = repeats.rule
        if let old = rule { rule = old.ending(try end(of: old, movedTo: new, by: days)) }
        return try Series(time: new, repeats: Repeats(rule: rule, added: move(repeats.added), removed: move(repeats.removed)))
    }

    /// The same last date as before, for the new time on the clock.
    private func end(of rule: RecurrenceRule, movedTo new: EventTime, by days: Int) throws(RepeatError) -> RecurrenceRule.End {
        let last: CivilDate?
        switch (rule.end, time.kind) {
        case (.never, _), (.count, _): return rule.end
        case (.date(let date), _): last = date
        case (.instant(let instant), .allDay): last = Zone.utc.civilTime(at: instant)?.date
        case (.instant(let instant), .timed(let start, _)):
            guard let end = start.zone.civilTime(at: instant),
                  let sameDay = CivilTime(date: end.date, hour: start.civil.hour, minute: start.civil.minute, second: start.civil.second)
            else { throw .needsNewRule }
            last = ZonedTime(sameDay, in: start.zone).instant <= instant ? end.date : end.date.adding(days: -1)
        }
        guard let last = last?.adding(days: days) else { throw .needsNewRule }
        guard case .timed(let start, _) = new.kind else { return .date(last) }
        guard let civil = CivilTime(date: last, hour: start.civil.hour, minute: start.civil.minute, second: start.civil.second) else { throw .needsNewRule }
        return .instant(ZonedTime(civil, in: start.zone).instant)
    }
}
