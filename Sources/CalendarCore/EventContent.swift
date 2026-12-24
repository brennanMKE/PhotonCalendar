/// Everything about an event that PhotonCalendar can write. The complete event is always given, never only what
/// changes, so that what the owner approves is what the provider gets.
///
/// Nothing is cut off here: what is too long is an error.
package struct EventContent: Sendable, Equatable {
    package struct Invitee: Sendable, Hashable {
        package let address: EmailAddress
        package let isOptional: Bool

        package init(address: EmailAddress, isOptional: Bool = false) {
            self.address = address
            self.isOptional = isOptional
        }
    }

    package enum Problem: Error, Sendable, Equatable {
        package enum Part: Sendable, Equatable { case title, place, notes }
        case tooLong(Part, limit: Int)
        case tooManyGuests(limit: Int)
        case sameGuestTwice
    }

    package let time: EventTime
    package let repeats: Repeats?
    package let title: String
    package let place: String
    package let notes: String
    /// Without the owner.
    package let guests: [Invitee]
    package let visibility: Event.Visibility
    package let isBusy: Bool

    package init(
        time: EventTime, repeats: Repeats? = nil, title: String, place: String = "", notes: String = "", guests: [Invitee] = [],
        visibility: Event.Visibility = .standard, isBusy: Bool = true
    ) throws(Problem) {
        for (part, text, limit) in [(Problem.Part.title, title, Event.Limit.title), (.place, place, Event.Limit.place), (.notes, notes, Event.Limit.notes)]
        where text.utf8.count > limit {
            throw .tooLong(part, limit: limit)
        }
        guard guests.count <= Event.Limit.guests else { throw .tooManyGuests(limit: Event.Limit.guests) }
        guard Set(guests.map(\.address)).count == guests.count else { throw .sameGuestTwice }
        self.time = time
        self.repeats = repeats
        self.title = title
        self.place = place
        self.notes = notes
        self.guests = guests
        self.visibility = visibility
        self.isBusy = isBusy
    }
}

extension EventContent {
    /// Whether the event is what this describes. How lines end in a text doesn't count.
    package func matches(_ event: Event) -> Bool {
        let repeats: Repeats? = if case .series(let repeats) = event.repetition { repeats } else { nil }
        if case .unreadable = event.repetition { return false }
        let others = event.guests.items.filter { !$0.isOwner }
        let guests = others.compactMap { guest in guest.person.address.map { Invitee(address: $0, isOptional: guest.isOptional) } }
        func text(_ text: String) -> String { text.replacing("\r\n", with: "\n").replacing("\r", with: "\n") }
        func isSame(_ found: EventText?, _ wanted: String) -> Bool { text(found?.text.untrustedValue ?? "") == text(wanted) }
        return !event.isCut && event.status != .cancelled && event.time == time && repeats == self.repeats && isSame(event.title, title)
            && isSame(event.place, place) && isSame(event.notes, notes) && guests.count == others.count && Set(guests) == Set(self.guests)
            && event.visibility == visibility && event.isBusy == isBusy
    }
}
