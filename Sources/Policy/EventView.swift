package import CalendarCore

/// What a role can see of an event.
package enum EventView: Sendable, Equatable {
    /// Something private. Nothing else may be said about it, not even its id.
    case busy(EventTime)
    case event(VisibleEvent)
}

/// An event with only the details that the role names.
package struct VisibleEvent: Sendable, Equatable {
    /// A detail that the role may not see is different from one that isn't there.
    package enum Part<Value: Sendable & Equatable>: Sendable, Equatable {
        case notGranted
        case shown(Value)
    }

    package struct People: Sendable, Equatable {
        package let organizer: Organizer
        package let guests: LimitedList<Guest>
    }

    package let id: EventID
    package let key: OccurrenceKey?
    package let time: EventTime
    package let status: Event.Status
    package let isBusy: Bool
    package let repeats: Bool
    package let title: EventText?
    package let place: EventText?
    package let notes: Part<EventText?>
    package let people: Part<People>
    package let meetingLink: Part<EventText?>
    package let attachmentNames: Part<LimitedList<EventText>>
}

extension Role {
    /// What the role can see of an event that was found in a calendar. The reasons are for the audit log.
    package func view(of found: EventDate?, in calendar: CalendarFacts, known: KnownPeople, now: Instant) -> Result<EventView, Refusal> {
        do throws(Refusal) {
            try require(.read)
            guard allows(calendar.name) else { throw .calendarNotAllowed }
            return .success(.event(strip(try requireVisible(found, known: known, now: now))))
        } catch {
            // Only that there is something, and only if it takes up the owner's time.
            if error == .privateEvent, let found, found.event.isBusy { return .success(.busy(found.time)) }
            return .failure(error)
        }
    }

    private func strip(_ date: EventDate) -> VisibleEvent {
        let event = date.event, showsLinks = details.contains(.meetingLinks)
        func text(_ text: EventText?) -> EventText? { showsLinks ? text : text?.withoutLinks }
        func part<Value>(_ detail: Detail, _ value: @autoclosure () -> Value) -> VisibleEvent.Part<Value> {
            details.contains(detail) ? .shown(value()) : .notGranted
        }
        let repeats = if case .none = event.repetition { false } else { true }
        return VisibleEvent(
            id: event.id, key: date.key, time: date.time, status: event.status, isBusy: event.isBusy, repeats: repeats,
            title: text(event.title), place: text(event.place), notes: part(.notes, text(event.notes)),
            people: part(.guests, .init(organizer: event.organizer, guests: event.guests)),
            meetingLink: part(.meetingLinks, event.meetingLink), attachmentNames: part(.attachmentNames, event.attachmentNames))
    }
}
