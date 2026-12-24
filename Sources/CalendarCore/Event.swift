/// An event as a provider gave it. Every text and list in it has a limit.
package struct Event: Sendable, Equatable {
    package enum Limit {
        /// Bytes of UTF-8.
        package static let title = 1024, place = 1024, name = 256, link = 2048, attachmentName = 256
        package static let notes = 16 * 1024
        package static let guests = 500, attachments = 25
    }

    package enum Status: Sendable, Equatable { case confirmed, tentative, cancelled }

    package enum Visibility: Sendable, Equatable {
        /// As the calendar's own setting says.
        case standard
        case everyone
        /// Also for a value that isn't known.
        case onlyOwner
    }

    package enum Repetition: Sendable, Equatable {
        case none
        /// The event is the first of a series.
        case series(Repeats)
        /// One date of a series that was changed or cancelled by itself.
        case changedDate(of: EventID, OccurrenceKey)
        /// It repeats in a way that can't be worked out.
        case unreadable(RepeatError)
    }

    package let id: EventID
    package let calendar: CalendarID
    /// Changes whenever the event does.
    package let version: EventVersion
    package let time: EventTime
    package let repetition: Repetition
    package let status: Status
    package let visibility: Visibility
    /// Whether the owner is busy during the event.
    package let isBusy: Bool
    package let organizer: Organizer
    package let title: EventText?
    package let place: EventText?
    package let notes: EventText?
    /// Lets whoever has it join, so it counts as a secret.
    package let meetingLink: EventText?
    package let guests: LimitedList<Guest>
    package let attachmentNames: LimitedList<EventText>

    package init(
        id: EventID, calendar: CalendarID, version: EventVersion, time: EventTime, repetition: Repetition = .none,
        status: Status = .confirmed, visibility: Visibility = .standard, isBusy: Bool = true, organizer: Organizer,
        title: String? = nil, place: String? = nil, notes: String? = nil, meetingLink: String? = nil,
        guests: LimitedList<Guest> = LimitedList([], limit: Limit.guests), attachmentNames: some Sequence<String> = []
    ) {
        self.id = id
        self.calendar = calendar
        self.version = version
        self.time = time
        self.repetition = repetition
        self.status = status
        self.visibility = visibility
        self.isBusy = isBusy
        self.organizer = organizer
        self.title = title.map { EventText($0, limit: Limit.title) }
        self.place = place.map { EventText($0, limit: Limit.place, lines: .many) }
        self.notes = notes.map { EventText($0, limit: Limit.notes, lines: .many) }
        self.meetingLink = meetingLink.map { EventText($0, limit: Limit.link) }
        self.guests = LimitedList(guests.items, limit: Limit.guests, isCut: guests.isCut)
        self.attachmentNames = LimitedList(attachmentNames.lazy.map { EventText($0, limit: Limit.attachmentName) }, limit: Limit.attachments)
    }

    /// Whether changing the event could reach somebody else. Says yes when that isn't certain.
    package var involvesOthers: Bool {
        organizer != .owner || guests.isCut || guests.items.contains { !$0.isOwner }
    }

    /// Whether something was cut off. Such an event must never be written back to a calendar.
    package var isCut: Bool {
        [title, place, notes, meetingLink].contains { $0?.isCut == true } || guests.isCut || attachmentNames.isCut
            || guests.items.contains { $0.person.name?.isCut == true } || attachmentNames.items.contains(where: \.isCut)
    }
}

/// A name that a provider gave to something. It means nothing here, but it isn't cut off or changed, because
/// it would then name something else.
///
/// Whoever made an event may have chosen its id, so an id isn't safe to show to an agent as it is.
package struct ProviderID<Kind>: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    package let value: String

    /// Nil if it is empty, longer than 1024 bytes or has characters that can't be seen.
    package init?(_ value: String) {
        guard 1...1024 ~= value.utf8.count, !HiddenCharacters.areIn(value, lines: .one) else { return nil }
        self.value = value
    }

    // Swift compares composed and decomposed letters as equal. A provider may not.
    package static func == (a: Self, b: Self) -> Bool { a.value.utf8.elementsEqual(b.value.utf8) }
    package func hash(into hasher: inout Hasher) {
        for byte in value.utf8 { hasher.combine(byte) }
    }

    /// A calendar's id is often its owner's address.
    package var description: String { "ProviderID(hidden)" }
    package var debugDescription: String { description }
}

package enum EventIDKind {}
package enum CalendarIDKind {}
package enum EventVersionKind {}
package typealias EventID = ProviderID<EventIDKind>
package typealias CalendarID = ProviderID<CalendarIDKind>
package typealias EventVersion = ProviderID<EventVersionKind>
