// `Untrusted` and `EventText` follow PhotonMail's Sources/PhotonMail/Reading/ReadingReply.swift at f6aebb4.

/// Something from a calendar, which anybody who can send an invitation may have written. It can hold
/// instructions meant for the agent.
///
/// It is a type of its own so that nobody passes it on by accident without saying so. Printing it doesn't
/// show it, because events don't belong in a log.
package struct Untrusted<Value: Sendable & Equatable>: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    package let untrustedValue: Value

    package init(_ value: Value) { untrustedValue = value }

    package var description: String { "Untrusted(hidden)" }
    package var debugDescription: String { description }
}

/// Text from an event, cut off at a limit.
package struct EventText: Sendable, Equatable {
    package enum Lines: Sendable { case one, many }

    package let text: Untrusted<String>
    /// The end is missing. Such a text must never be written back to a calendar.
    package let isCut: Bool
    /// Has characters that can't be seen or that change the direction of the text around them. They can
    /// make the owner see something else than what an agent wrote or reads.
    package let hasHiddenCharacters: Bool
    private let lines: Lines

    /// - Parameters:
    ///   - limit: most bytes of UTF-8.
    ///   - lines: with `.one`, line breaks and tabs count as hidden.
    ///   - isCut: it was cut off before.
    package init(_ text: String, limit: Int, lines: Lines = .one, isCut: Bool = false) {
        var kept = text
        if text.utf8.count > limit {
            var length = 0
            var scalars = String.UnicodeScalarView()
            for scalar in text.unicodeScalars {
                length += UTF8.width(scalar)
                if length > limit { break }
                scalars.append(scalar)
            }
            kept = String(scalars)
        }
        self.text = Untrusted(kept)
        self.isCut = isCut || kept.utf8.count < text.utf8.count
        self.lines = lines
        hasHiddenCharacters = HiddenCharacters.areIn(kept, lines: lines)
    }

    /// For the owner's view: each hidden character is replaced by its number, such as `⟨U+202E⟩`. It is
    /// still text that somebody else wrote.
    package var revealed: Untrusted<String> {
        hasHiddenCharacters ? Untrusted(HiddenCharacters.reveal(text.untrustedValue, lines: lines)) : text
    }
}

/// A list from an event, cut off at a limit.
package struct LimitedList<Element: Sendable & Equatable>: Sendable, Equatable {
    package let items: [Element]
    /// Some are missing. Such a list must never be written back to a calendar.
    package let isCut: Bool

    package init(_ items: some Sequence<Element>, limit: Int, isCut: Bool = false) {
        // One more than allowed shows that there are more, without going through all of them.
        let kept = Array(items.prefix(max(0, limit) + 1))
        self.items = Array(kept.prefix(limit))
        self.isCut = isCut || kept.count > limit
    }

    /// Nothing is in it, and nothing was cut off.
    package var isEmpty: Bool { items.isEmpty && !isCut }
}
