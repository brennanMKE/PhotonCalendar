package import CalendarCore

/// What an agent wants to be different. What is `nil` stays as it is.
package struct EventEdits: Sendable, Equatable {
    package enum Repeating: Sendable, Equatable {
        case once
        case rule(RecurrenceRule)
    }

    /// For the date that the agent named. With a scope of more than that date, the others move by as much.
    package var time: EventTime?
    package var repeating: Repeating?
    package var title: String?
    package var place: String?
    package var notes: String?
    package var guests: [EventContent.Invitee]?
    package var visibility: Event.Visibility?
    package var isBusy: Bool?

    package init() {}
}

/// The event that a change is about, as it is in the calendar now.
package struct ChangedEvent: Sendable, Equatable {
    package let date: EventDate
    /// The series that the date belongs to. Needed for a change of more than one date.
    package let series: Event?

    package init(date: EventDate, series: Event? = nil) {
        self.date = date
        if case .series = date.event.repetition { self.series = series ?? date.event } else { self.series = series }
    }

    fileprivate var repeats: Bool { if case .none = date.event.repetition { false } else { true } }
}

/// A change with everything that would reach the provider. Nothing can alter it, and ``hash`` covers all of it.
///
/// It isn't permitted yet: that is for the roles and the owner to decide.
package struct PlannedChange: Sendable, Equatable {
    package enum Problem: Error, Sendable, Equatable {
        /// The event repeats, so the agent has to say for which dates the change is.
        case scopeNeeded
        case notRepeating
        /// Parts of the event weren't read, or weren't understood. Writing it back would lose them.
        case notComplete
        case nothingChanges
        /// Only a whole event can repeat, not one date of it.
        case repeatsOfOneDate
        case content(EventContent.Problem)
        case repeats(RepeatError)
    }

    package struct Target: Sendable, Equatable {
        package let event: EventID
        /// The change is only for this version of the event.
        package let version: EventVersion
        /// One date of the event, if that date isn't an event of its own yet.
        package let date: OccurrenceKey?

        init(event: EventID, version: EventVersion, date: OccurrenceKey?) {
            self.event = event
            self.version = version
            self.date = date
        }
    }

    /// One request to the provider.
    package enum Step: Sendable, Equatable {
        /// The id is given here, so that the same event can't be added twice.
        case add(EventID, EventContent)
        case replace(Target, old: EventContent, new: EventContent)
        case remove(Target, old: EventContent)
    }

    package let calendar: CalendarID
    /// Nil if the event doesn't repeat.
    package let scope: ChangeScope?
    /// In this order. The first one fails if somebody else changed the event meanwhile, before anything was done.
    package let steps: [Step]
    /// Something the owner should know that the new event doesn't show.
    package let sideEffects: Set<SideEffect>
    package let hash: SIMD8<UInt32>

    package enum SideEffect: Sendable, Hashable, CaseIterable {
        /// Dates that were changed one by one may get lost or stay as they are.
        case datesChangedAlone
        /// The later dates become a new event without them.
        case losesMeetingLink, losesAttachments
    }

    private init(calendar: CalendarID, scope: ChangeScope?, steps: [Step], sideEffects: Set<SideEffect> = []) {
        self.calendar = calendar
        self.scope = scope
        self.steps = steps
        self.sideEffects = sideEffects
        hash = ChangeHash.of(calendar, scope, steps)
    }

    /// Any steps, for tests of what keeps them.
    init(testing calendar: CalendarID, _ scope: ChangeScope?, _ steps: [Step]) { self.init(calendar: calendar, scope: scope, steps: steps) }

    /// Everybody but the owner who may hear of it: guests before and after.
    package var people: Set<EmailAddress> {
        steps.reduce(into: []) { people, step in
            switch step {
            case .add(_, let new): people.formUnion(new.guests.map(\.address))
            case .replace(_, let old, let new): people.formUnion((old.guests + new.guests).map(\.address))
            case .remove(_, let old): people.formUnion(old.guests.map(\.address))
            }
        }
    }

    /// - Parameter id: for the new event, and never used before.
    package static func adding(_ content: EventContent, as id: EventID, to calendar: CalendarID) -> PlannedChange {
        PlannedChange(calendar: calendar, scope: nil, steps: [.add(id, content)])
    }

    /// - Parameter id: for the later dates, if they become an event of their own.
    package static func changing(
        _ event: ChangedEvent, _ edits: EventEdits, scope: ChangeScope?, newID id: EventID
    ) throws(Problem) -> PlannedChange {
        let date = event.date, calendar = date.event.calendar
        guard let scope = try checked(scope, event), scope != .thisOne else {
            let old = try content(of: date.event, time: date.time, repeats: nil), target = target(date)
            // Whether it is the only date, or one of many.
            guard edits.repeating == nil || !event.repeats else { throw .repeatsOfOneDate }
            let new = try applied(edits, to: old, time: edits.time ?? date.time, repeats: nil)
            guard new != old else { throw .nothingChanges }
            return PlannedChange(calendar: calendar, scope: scope, steps: [.replace(target, old: old, new: new)])
        }
        let (master, series, old) = try whole(event)
        let target = Target(event: master.id, version: master.version, date: nil)
        guard scope == .thisAndLater, let (before, after) = try split(series, at: date.key) else {
            let new = try applied(edits, to: old, series: series, seen: date.time)
            guard new != old else { throw .nothingChanges }
            return PlannedChange(calendar: calendar, scope: .all, steps: [.replace(target, old: old, new: new)], sideEffects: [.datesChangedAlone])
        }
        // The later dates as they were. Only what differs from that is a change.
        let later = try content(of: master, time: after.time, repeats: after.repeats)
        let new = try applied(edits, to: later, series: after, seen: date.time)
        guard new != later else { throw .nothingChanges }
        var effects: Set<SideEffect> = [.datesChangedAlone]
        if master.meetingLink != nil { effects.insert(.losesMeetingLink) }
        if !master.attachmentNames.isEmpty { effects.insert(.losesAttachments) }
        let shorter = try content(of: master, time: before.time, repeats: before.repeats)
        return PlannedChange(calendar: calendar, scope: scope, steps: [.replace(target, old: old, new: shorter), .add(id, new)], sideEffects: effects)
    }

    package static func removing(_ event: ChangedEvent, scope: ChangeScope?) throws(Problem) -> PlannedChange {
        let date = event.date, calendar = date.event.calendar
        guard let scope = try checked(scope, event), scope != .thisOne else {
            let old = try content(of: date.event, time: date.time, repeats: nil)
            return PlannedChange(calendar: calendar, scope: scope, steps: [.remove(target(date), old: old)])
        }
        let (master, series, old) = try whole(event)
        let target = Target(event: master.id, version: master.version, date: nil)
        guard scope == .thisAndLater, let (before, _) = try split(series, at: date.key) else {
            return PlannedChange(calendar: calendar, scope: .all, steps: [.remove(target, old: old)])
        }
        let shorter = try content(of: master, time: before.time, repeats: before.repeats)
        return PlannedChange(calendar: calendar, scope: scope, steps: [.replace(target, old: old, new: shorter)])
    }

    // MARK: Parts

    private static func checked(_ scope: ChangeScope?, _ event: ChangedEvent) throws(Problem) -> ChangeScope? {
        guard event.repeats else {
            guard scope == nil else { throw .notRepeating }
            return nil
        }
        guard let scope else { throw .scopeNeeded }
        return scope
    }

    private static func target(_ date: EventDate) -> Target {
        // The provider's own event for this date, or the date of the series.
        if case .series = date.event.repetition { return Target(event: date.event.id, version: date.event.version, date: date.key) }
        return Target(event: date.event.id, version: date.event.version, date: nil)
    }

    /// The series as a whole.
    private static func whole(_ event: ChangedEvent) throws(Problem) -> (Event, Series, EventContent) {
        guard let master = event.series, case .series(let repeats) = master.repetition, master.calendar == event.date.event.calendar else { throw .notComplete }
        // The date must be one of this series.
        switch event.date.event.repetition {
        case .changedDate(of: master.id, _): break
        case .series where event.date.event.id == master.id: break
        default: throw .notComplete
        }
        return (master, Series(time: master.time, repeats: repeats), try content(of: master, time: master.time, repeats: repeats))
    }

    /// Nil if the date is the first one, so that the change is for all.
    private static func split(_ series: Series, at key: OccurrenceKey?) throws(Problem) -> (before: Series, after: Series)? {
        guard let key else { throw .notComplete }
        do {
            let (before, after) = try series.split(at: key)
            return before.map { ($0, after) }
        } catch { throw .repeats(error) }
    }

    private static func content(of event: Event, time: EventTime, repeats: Repeats?) throws(Problem) -> EventContent {
        guard !event.isCut else { throw .notComplete }
        if case .unreadable = event.repetition { throw .notComplete }
        var guests: [EventContent.Invitee] = []
        for guest in event.guests.items where !guest.isOwner {
            guard let address = guest.person.address else { throw .notComplete }
            guests.append(.init(address: address, isOptional: guest.isOptional))
        }
        func text(_ text: EventText?) -> String { text?.text.untrustedValue ?? "" }
        do {
            return try EventContent(
                time: time, repeats: repeats, title: text(event.title), place: text(event.place), notes: text(event.notes), guests: guests,
                visibility: event.visibility, isBusy: event.isBusy)
        } catch { throw .notComplete }
    }

    /// - Parameters:
    ///   - series: the dates that the change is for.
    ///   - seen: when the date that the agent named takes place.
    private static func applied(_ edits: EventEdits, to old: EventContent, series: Series, seen: EventTime) throws(Problem) -> EventContent {
        var series = series
        if let time = edits.time, time != seen {
            // The first date moves by as many days as the one that the agent named.
            guard let start = series.time.startDate.adding(days: time.startDate.dayNumber - seen.startDate.dayNumber), let first = time.starting(on: start)
            else { throw .repeats(.needsNewRule) }
            if case .rule = edits.repeating {
                series = Series(time: first, repeats: Repeats(rule: nil))
            } else {
                do { series = try series.moved(to: first) } catch { throw .repeats(error) }
            }
        }
        return try applied(edits, to: old, time: series.time, repeats: series.repeats)
    }

    private static func applied(_ edits: EventEdits, to old: EventContent, time: EventTime, repeats: Repeats?) throws(Problem) -> EventContent {
        let repeats = switch edits.repeating {
        case nil: repeats
        case .once: nil as Repeats?
        case .rule(let rule): Repeats(rule: rule)
        }
        do {
            return try EventContent(
                time: time, repeats: repeats, title: edits.title ?? old.title, place: edits.place ?? old.place, notes: edits.notes ?? old.notes,
                guests: edits.guests ?? old.guests, visibility: edits.visibility ?? old.visibility, isBusy: edits.isBusy ?? old.isBusy)
        } catch { throw .content(error) }
    }
}
