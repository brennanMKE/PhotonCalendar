import CalendarCore
import Testing

@Suite struct EventTextTests {
    @Test func cutsAtTheLimit() {
        #expect(EventText("abcd", limit: 4).isCut == false)
        let cut = EventText("abcé", limit: 4)
        #expect(cut.isCut)
        #expect(cut.text.untrustedValue == "abc")
        #expect(EventText("abc", limit: 4, isCut: true).isCut)
    }

    @Test(arguments: [
        "\u{202E}abc", "a\u{200B}b", "a\u{2066}b", "a\u{0}b", "a\u{1B}[2J", "a\rb", "a\u{AD}b", "\u{FEFF}a", "a\u{2028}b", "a\u{3164}b",
        "a\u{2800}b", "a\u{E0041}", "a\u{E0100}", "a\u{200D}b", "\u{200D}", "é\u{200D}\u{200C}", "a\u{FE0F}", "é\u{FE0F}\u{FE0F}",
    ])
    func findsHiddenCharacters(_ text: String) {
        let shown = EventText(text, limit: 100, lines: .many)
        #expect(shown.hasHiddenCharacters)
        #expect(shown.revealed.untrustedValue.contains("⟨U+"))
        #expect(!EventText(shown.revealed.untrustedValue, limit: 1000).hasHiddenCharacters)
    }

    @Test(arguments: ["Lunch", "Café 東京", "👨‍👩‍👧 ❤️ 1️⃣", "می‌خواهم", "क्‍ष", "שלום", "\u{601}2027"])
    func leavesOrdinaryTextAlone(_ text: String) {
        let shown = EventText(text, limit: 100)
        #expect(!shown.hasHiddenCharacters)
        #expect(shown.revealed.untrustedValue == text)
    }

    @Test func namesTheCharacter() {
        #expect(EventText("a\u{202E}b", limit: 10).revealed.untrustedValue == "a⟨U+202E⟩b")
        #expect(EventText("a\u{7}b", limit: 10).revealed.untrustedValue == "a⟨U+0007⟩b")
    }

    @Test func lineBreaksAreHiddenOnlyInOneLine() {
        #expect(EventText("a\nb\tc", limit: 10, lines: .one).hasHiddenCharacters)
        #expect(!EventText("a\nb\tc", limit: 10, lines: .many).hasHiddenCharacters)
    }
}

@Suite struct EventTests {
    private func event(
        organizer: Organizer = .owner, title: String? = nil, notes: String? = nil,
        guests: LimitedList<Guest> = LimitedList([], limit: 500), attachments: [String] = []
    ) throws -> Event {
        let day = try #require(CivilDate(year: 2027, month: 1, day: 1)), next = try #require(day.adding(days: 1))
        return try Event(
            id: #require(EventID("event-1")), calendar: #require(CalendarID("alice@example.com")), version: #require(EventVersion("\"1\"")),
            time: #require(EventTime.allDay(start: day, end: next)), organizer: organizer, title: title, place: "Room secret-place",
            notes: notes, meetingLink: "https://meet.example.com/secret-link", guests: guests, attachmentNames: attachments)
    }

    private let bob = Guest(person: Person(name: "Bob secret-name", address: "Bob@Example.com"))
    private let owner = Guest(person: Person(name: nil, address: "alice@example.com"), isOwner: true)

    @Test func everyTextAndListHasALimit() throws {
        let long = String(repeating: "x", count: 100_000)
        #expect(try !event(title: "Lunch").isCut)
        let title = try event(title: long)
        #expect(title.isCut && title.title?.text.untrustedValue.utf8.count == Event.Limit.title)
        let notes = try event(notes: long)
        #expect(notes.isCut && notes.notes?.text.untrustedValue.utf8.count == Event.Limit.notes)
        // Even if the provider's code allowed more.
        let guests = try event(guests: LimitedList(Array(repeating: bob, count: 600), limit: 1000))
        #expect(guests.isCut && guests.guests.items.count == Event.Limit.guests)
        let files = try event(attachments: Array(repeating: "a.pdf", count: 26))
        #expect(files.isCut && files.attachmentNames.items.count == Event.Limit.attachments)
        #expect(try event(attachments: [long]).isCut)
        #expect(try event(guests: LimitedList([Guest(person: Person(name: long, address: nil))], limit: 1)).isCut)
        #expect(EventID(long) == nil)
    }

    @Test func knowsWhetherOthersAreInvolved() throws {
        #expect(try !event().involvesOthers)
        #expect(try !event(guests: LimitedList([owner], limit: 5)).involvesOthers)
        #expect(try event(guests: LimitedList([owner, bob], limit: 5)).involvesOthers)
        #expect(try event(guests: LimitedList([owner, bob], limit: 1)).involvesOthers)
        #expect(try event(organizer: .unknown).involvesOthers)
        #expect(try event(organizer: .other(bob.person)).involvesOthers)
        // Somebody whose address can't be read still counts.
        #expect(try event(guests: LimitedList([Guest(person: Person(name: nil, address: "?"))], limit: 5)).involvesOthers)
    }

    @Test func printingShowsNothingFromTheEvent() throws {
        let event = try event(title: "secret-title", notes: "secret-notes", guests: LimitedList([bob], limit: 5), attachments: ["secret-file"])
        for text in ["\(event)", String(reflecting: event)] {
            #expect(!text.contains("secret-"))
            #expect(!text.lowercased().contains("example.com"))
        }
    }

    @Test func idsAreComparedByteByByte() {
        #expect(EventID("caf\u{E9}") != EventID("cafe\u{301}"))
        #expect(EventID("") == nil)
        #expect(EventID("a\u{200B}") == nil)
        #expect(EventID("a\n") == nil)
    }
}

@Suite struct EmailAddressTests {
    @Test func ignoresCase() { #expect(EmailAddress("Bob@Example.com") == EmailAddress("bob@example.com")) }

    @Test(arguments: ["", "bob", "@example.com", "bob@", "a@b@example.com", "Bob <bob@example.com>", "bob@example.com,eve@example.com",
                      "bob @example.com", "bob@example.com\n", "bob\u{200B}@example.com", "bob\u{202E}@example.com"])
    func refuses(_ text: String) { #expect(EmailAddress(text) == nil) }
}
