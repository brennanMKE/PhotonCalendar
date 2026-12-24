package import CalendarCore

/// What decides whether a role can use a calendar. It comes from the provider and the owner, never from the agent.
package struct CalendarFacts: Sendable, Equatable {
    package let name: CalendarName
    /// Whether others can see it. Say yes if the provider doesn't tell.
    package let isShared: Bool
    package let isWritable: Bool

    package init(name: CalendarName, isShared: Bool, isWritable: Bool) {
        self.name = name
        self.isShared = isShared
        self.isWritable = isWritable
    }
}

/// People whose invitations agents may see.
package struct KnownPeople: Sendable, Equatable {
    package let addresses: Set<EmailAddress>

    package init(_ addresses: Set<EmailAddress> = []) { self.addresses = addresses }

    func include(_ organizer: Organizer) -> Bool {
        switch organizer {
        case .owner: true
        // The name proves nothing.
        case .other(let person): person.address.map(addresses.contains) ?? false
        case .unknown: false
        }
    }
}

/// What an agent wants to change. Existing events are looked up in the calendar, and are `nil` if not found.
package enum ChangeRequest: Sendable, Equatable {
    case add(EventContent)
    /// - Parameter dates: all dates that the change is for, as they are now, if it is for more than one.
    case change(EventDate?, to: EventContent, dates: EventContent? = nil)
    case remove(EventDate?, dates: EventContent? = nil)
    case answer(EventDate?)
}

package enum ChangeDecision: Sendable, Equatable {
    /// `Changes` still counts, and checks again before it makes the change.
    case allowed(needsApproval: Bool)
    case refused(Refusal)
}

/// Decisions. Whether the role has the action is always checked first, so that answer never depends on what is in
/// the calendar.
extension Role {
    /// The calendars that the role can see, in the same order.
    package func visible(_ calendars: [CalendarFacts]) -> [CalendarFacts] {
        guard actions.contains(.read) || actions.contains(.availability) else { return [] }
        return calendars.filter { allows($0.name) }
    }

    /// Whether the role may see when the owner is busy in these calendars.
    ///
    /// All events count, also those that the role can't see.
    /// - Returns: the part of `range` that the role can see.
    package func decideAvailability(of names: [CalendarName], in range: TimeSpan, now: Instant) -> Result<TimeSpan, Refusal> {
        decideRange(.availability, names, range, now)
    }

    /// Whether the role may list the events of these calendars. The results must still go through
    /// ``view(of:in:known:now:)``, before anything is counted or cut off at a limit.
    /// - Returns: the part of `range` that the role can see.
    package func decideList(of names: [CalendarName], in range: TimeSpan, now: Instant) -> Result<TimeSpan, Refusal> {
        decideRange(.read, names, range, now)
    }

    /// Whether the role may make a change, and whether the owner has to approve it.
    /// - Parameters:
    ///   - asProposal: the agent only suggests it.
    ///   - work: a limit for all requests of one change together.
    package func decide(
        _ request: ChangeRequest, asProposal: Bool = false, in calendar: CalendarFacts, known: KnownPeople, now: Instant, work: WorkLimit = WorkLimit()
    ) -> ChangeDecision {
        do throws(Refusal) {
            // What the role lacks for every such request, before looking at the event.
            let isAnswer = if case .answer = request { true } else { false }
            if isAnswer {
                try require(.respond)
            } else if asProposal {
                if !actions.contains(.invite) { try require(.propose) }
            } else if !actions.contains(.invite) {
                try require(.edit)
            }
            let (old, new, dates): (EventDate??, EventContent?, EventContent?) = switch request {
            case .add(let content): (nil, content, nil)
            case .change(let event, let content, let dates): (event, content, dates)
            case .remove(let event, let dates): (event, nil, dates)
            case .answer(let event): (event, nil, nil)
            }
            if old != nil { try require(.read) }
            guard allows(calendar.name) else { throw .calendarNotAllowed }

            var involvesOthers = new.map { !$0.guests.isEmpty } ?? false
            if let old {
                let event = try requireVisible(old, known: known, now: now).event
                if isAnswer {
                    guard case .other = event.organizer else { throw .notInvited }
                    guard event.guests.items.contains(where: \.isOwner) else { throw .notInvited }
                    guard calendar.isWritable else { throw .calendarNotWritable }
                    return .allowed(needsApproval: true)
                }
                // First what doesn't depend on the guests and the organizer, because the role may hide them.
                guard calendar.isWritable else { throw .calendarNotWritable }
                let mayNeedApproval = asProposal || actions.contains(.invite)
                if !mayNeedApproval, calendar.isShared, case .any = calendars { throw .sharedCalendar }
                for content in [new, dates].compactMap(\.self) {
                    guard isInWindow(content, allDates: !mayNeedApproval, now: now, work) else { throw .timeOutsideWindow }
                }
                guard event.organizer == .owner else { throw .notOrganizer }
                if event.involvesOthers, !actions.contains(.invite) { throw .hasGuests }
                if new != nil {
                    guard !event.isCut else { throw .eventNotComplete }
                    if case .unreadable = event.repetition { throw .eventNotComplete }
                }
                involvesOthers = involvesOthers || event.involvesOthers
            }
            guard calendar.isWritable else { throw .calendarNotWritable }

            let needsApproval = involvesOthers || asProposal
            if involvesOthers {
                try require(.invite)
            } else if asProposal {
                try require(.propose)
            } else {
                try require(.edit)
                if calendar.isShared, case .any = calendars { throw .sharedCalendar }
            }
            if let new {
                guard new.guests.count <= guestsPerEvent else {
                    throw old == nil || details.contains(.guests) ? .tooManyGuests(limit: guestsPerEvent) : .hasGuests
                }
                guard isInWindow(new, allDates: !needsApproval, now: now, work) else { throw .timeOutsideWindow }
            }
            // Dates that the role can't see must not go away either.
            if let dates {
                guard isInWindow(dates, allDates: !needsApproval, now: now, work) else { throw .timeOutsideWindow }
            }
            return .allowed(needsApproval: needsApproval)
        } catch {
            return .refused(error)
        }
    }

    /// Whether the role may replace these details of an event. It doesn't depend on the event.
    package func decideReplacing(_ replaced: Set<Detail>) throws(Refusal) {
        if let hidden = Detail.allCases.first(where: { replaced.contains($0) && !details.contains($0) }) { throw .hiddenDetail(hidden) }
    }

    /// Whether the role may replace these texts. It may not if there is a link in one that it doesn't see, because the link would be lost.
    package func decideReplacing(_ texts: [EventText]) throws(Refusal) {
        if !details.contains(.meetingLinks), texts.contains(where: { $0.withoutLinks != $0 }) { throw .hiddenDetail(.meetingLinks) }
    }

    // MARK: Checks

    func require(_ action: Action) throws(Refusal) {
        guard actions.contains(action) else { throw .actionNotGranted(action) }
    }

    package func allows(_ name: CalendarName) -> Bool {
        switch calendars {
        case .any: true
        case .only(let names): names.contains(name)
        }
    }

    private func decideRange(_ action: Action, _ names: [CalendarName], _ range: TimeSpan, _ now: Instant) -> Result<TimeSpan, Refusal> {
        do throws(Refusal) {
            try require(action)
            guard names.allSatisfy(allows) else { throw .calendarNotAllowed }
            let window = window(now: now)
            guard let part = TimeSpan(from: max(range.start, window.start), to: min(range.end, window.end)), part.start < part.end
            else { throw .timeOutsideWindow }
            return .success(part)
        } catch {
            return .failure(error)
        }
    }

    /// Returns the event if it exists and the role can see all of it that the role's details allow.
    @discardableResult
    func requireVisible(_ found: EventDate?, known: KnownPeople, now: Instant) throws(Refusal) -> EventDate {
        guard let found, found.event.status != .cancelled else { throw .notFound }
        guard Self.overlaps(found.time, window(now: now)) else { throw .eventOutsideWindow }
        guard seesUnknownOrganizers || known.include(found.event.organizer) else { throw .unknownOrganizer }
        guard seesPrivateEvents || found.event.visibility != .onlyOwner else { throw .privateEvent }
        return found
    }

    /// Whole days count from their earliest start to their latest end on Earth, because the owner's zone isn't
    /// known here.
    private static func overlaps(_ time: EventTime, _ window: TimeSpan) -> Bool {
        let span = time.span(daysIn: .utc)
        guard time.isAllDay else { return span.overlaps(window) }
        return TimeSpan(from: Instant(secondsSince1970: span.start.secondsSince1970 - 14 * 3600),
                    to: Instant(secondsSince1970: span.end.secondsSince1970 + 12 * 3600))!.overlaps(window)
    }

    /// - Parameter allDates: whether every date of a repeating event has to be in the window, or only the first.
    private func isInWindow(_ content: EventContent, allDates: Bool, now: Instant, _ work: WorkLimit) -> Bool {
        let window = window(now: now)
        guard Self.overlaps(content.time, window) else { return false }
        let span = content.time.span(daysIn: .utc)
        let day = 86_400
        // The end too, so that one long event can't fill the years after the window.
        guard span.end.secondsSince1970 <= window.end.secondsSince1970 + day, span.start.secondsSince1970 >= window.start.secondsSince1970 - day
        else { return false }
        guard allDates, let repeats = content.repeats else { return true }
        let series = Series(time: content.time, repeats: repeats)
        let later = TimeSpan(from: Instant(secondsSince1970: window.end.secondsSince1970 + day), to: .max)!
        let earlier = TimeSpan(from: .min, to: Instant(secondsSince1970: window.start.secondsSince1970 - day))!
        do throws(RepeatError) {
            for range in [later, earlier] {
                guard try series.occurrences(in: range, daysIn: .utc, limit: 1, work: work).items.isEmpty else { return false }
            }
            return true
        } catch {
            return false
        }
    }
}
