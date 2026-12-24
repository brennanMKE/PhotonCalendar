/// An email address, used to tell people apart.
package struct EmailAddress: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    /// In lowercase, because providers don't tell people apart by case.
    private let value: String

    package static let limit = 320

    /// Nil unless it is one plain address without spaces or characters that can't be seen.
    package init?(_ text: String) {
        guard text.utf8.count <= Self.limit, !HiddenCharacters.areIn(text, lines: .one),
              !text.unicodeScalars.contains(where: { $0.properties.isWhitespace || "<>,;:\"()[]\\".unicodeScalars.contains($0) })
        else { return nil }
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        value = text.lowercased()
    }

    /// The person behind it may have chosen the words in it.
    package var text: Untrusted<String> { Untrusted(value) }

    package var description: String { "EmailAddress(hidden)" }
    package var debugDescription: String { description }
}

package struct Person: Sendable, Equatable {
    /// The name shown beside the address. It proves nothing: whoever made the event can choose it.
    package let name: EventText?
    /// Nil if the provider gave none or it wasn't a plain address. The person still counts.
    package let address: EmailAddress?

    package init(name: String?, address: String?) {
        self.name = name.map { EventText($0, limit: Event.Limit.name) }
        self.address = address.flatMap(EmailAddress.init)
    }
}

/// Somebody, or a room, that an event was sent to.
package struct Guest: Sendable, Equatable {
    package enum Answer: Sendable, Equatable { case none, accepted, tentative, declined }

    package let person: Person
    package let answer: Answer
    package let isOptional: Bool
    /// The owner of the calendar, who is in the list of the events they were invited to.
    package let isOwner: Bool
    /// A room or a thing that can be booked.
    package let isRoom: Bool

    package init(person: Person, answer: Answer = .none, isOptional: Bool = false, isOwner: Bool = false, isRoom: Bool = false) {
        self.person = person
        self.answer = answer
        self.isOptional = isOptional
        self.isOwner = isOwner
        self.isRoom = isRoom
    }
}

package enum Organizer: Sendable, Equatable {
    /// The owner made the event.
    case owner
    case other(Person)
    /// The provider didn't say. Treated as somebody the owner doesn't know.
    case unknown
}
