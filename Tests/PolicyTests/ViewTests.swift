import CalendarCore
import Testing

@testable import Policy

@Suite struct ViewTests {
    private func see(_ found: EventDate?, _ role: Role, known: Set<EmailAddress> = []) throws -> Result<EventView, Refusal> {
        try role.view(of: found, in: calendar(), known: KnownPeople(known), now: now)
    }

    private func visible(_ found: EventDate, _ role: Role) throws -> VisibleEvent? {
        if case .event(let event) = try see(found, role).get() { event } else { nil }
    }

    @Test func detailsAreLeftOutUnlessGranted() throws {
        let found = try event(notes: "Join at meet.example.com/abc", guests: [bob])
        let plain = try #require(try visible(found, role([.read])))
        #expect(plain.title?.text.untrustedValue == "Lunch")
        #expect(plain.notes == .notGranted && plain.people == .notGranted && plain.meetingLink == .notGranted && plain.attachmentNames == .notGranted)
        #expect(plain.place?.text.untrustedValue == "Café, [link left out]")

        for detail in Detail.allCases {
            let event = try #require(try visible(found, role([.read], details: [detail])))
            #expect((event.notes != .notGranted) == (detail == .notes))
            #expect((event.people != .notGranted) == (detail == .guests))
            #expect((event.meetingLink != .notGranted) == (detail == .meetingLinks))
            #expect((event.attachmentNames != .notGranted) == (detail == .attachmentNames))
        }
        guard case .shown(let notes) = try visible(found, role([.read], details: [.notes]))?.notes else { Issue.record("no notes"); return }
        #expect(notes?.text.untrustedValue == "Join at [link left out]")
        guard case .shown(let all) = try visible(found, role([.read], details: [.notes, .meetingLinks]))?.notes else { Issue.record("no notes"); return }
        #expect(all?.text.untrustedValue == "Join at meet.example.com/abc")
    }

    @Test func privateEventsAreOnlyBusy() throws {
        let found = try event(visibility: .onlyOwner)
        #expect(try see(found, role([.read])) == .success(.busy(found.time)))
        #expect(try visible(found, role([.read], seesPrivate: true)) != nil)
        #expect(try see(event(visibility: .onlyOwner, isBusy: false), role([.read])) == .failure(.privateEvent))
    }

    @Test func eventsOutsideTheRoleLookMissing() throws {
        let reader = try role([.read]), stranger = Organizer.other(bob.person)
        let cases: [(EventDate?, Refusal)] = try [
            (nil, .notFound), (event(status: .cancelled), .notFound), (event(in: 31), .eventOutsideWindow), (event(in: -11), .eventOutsideWindow),
            (event(organizer: stranger), .unknownOrganizer), (event(organizer: .unknown), .unknownOrganizer),
            // Not even that somebody unknown sent something private.
            (event(visibility: .onlyOwner, organizer: stranger), .unknownOrganizer),
        ]
        for (found, reason) in cases {
            #expect(try see(found, reader) == .failure(reason))
            #expect(reason.answer(for: reader) == .notFound)
        }
        let other = try role([.read], .only([CalendarName("work")]))
        #expect(try see(event(), other) == .failure(.calendarNotAllowed))
        #expect(Refusal.calendarNotAllowed.answer(for: other) == .notFound)
        #expect(try see(event(), role([])) == .failure(.actionNotGranted(.read)))
    }

    @Test func organizersTheOwnerKnows() throws {
        let found = try event(organizer: .other(bob.person)), address = try #require(EmailAddress("BOB@example.com"))
        #expect(try see(found, role([.read]), known: [address]).get() != .busy(found.time))
        #expect(try see(found, role([.read], seesUnknown: true)).get() != .busy(found.time))
        // A name proves nothing, not even one that looks like a known address.
        let liar = Organizer.other(Person(name: "bob@example.com", address: "eve@example.com"))
        #expect(try see(event(organizer: liar), role([.read]), known: [address]) == .failure(.unknownOrganizer))
        #expect(try see(event(organizer: .other(Person(name: "Bob", address: nil))), role([.read]), known: [address]) == .failure(.unknownOrganizer))
    }

    /// At Google, whoever sends an invitation can also say that the owner accepted it. So that proves nothing.
    @Test func anAnswerDoesNotMakeSomebodyKnown() throws {
        for answer in [Guest.Answer.accepted, .tentative] {
            let invited = Guest(person: owner.person, answer: answer, isOwner: true)
            #expect(try see(event(organizer: .other(Person(name: "Bob", address: "eve@example.com")), guests: [invited]), role([.read])) == .failure(.unknownOrganizer))
        }
    }

    @Test func ranges() throws {
        func span(_ from: Int, _ to: Int) throws -> TimeSpan {
            try #require(TimeSpan(from: Instant(secondsSince1970: now.secondsSince1970 + from * 86_400), to: Instant(secondsSince1970: now.secondsSince1970 + to * 86_400)))
        }
        let home = try CalendarName("home"), work = try CalendarName("work")
        let reader = try role([.read], .only([home])), looker = try role([.availability], .only([home]))
        #expect(try reader.decideList(of: [home], in: span(-100, 100), now: now) == .success(span(-10, 30)))
        #expect(try reader.decideList(of: [home], in: span(1, 2), now: now) == .success(span(1, 2)))
        #expect(try reader.decideList(of: [home], in: span(30, 40), now: now) == .failure(.timeOutsideWindow))
        #expect(try reader.decideList(of: [home, work], in: span(1, 2), now: now) == .failure(.calendarNotAllowed))
        #expect(try reader.decideAvailability(of: [home], in: span(1, 2), now: now) == .failure(.actionNotGranted(.availability)))
        #expect(try looker.decideAvailability(of: [home], in: span(1, 2), now: now) == .success(span(1, 2)))
        #expect(try looker.decideList(of: [home], in: span(1, 2), now: now) == .failure(.actionNotGranted(.read)))
        #expect(try looker.visible([calendar("work"), calendar("home")]).map(\.name) == [home])
        #expect(try role([.edit]).visible([calendar()]).isEmpty)
    }
}

@Suite struct LinkTests {
    @Test(arguments: [
        "https://meet.example.com/a", "HTTPS://MEET.example.com", "zoom.example/j/123?pwd=1", "www.example.com", "tel:+491234", "ht\u{200B}tps://x.example",
        "https%3A%2F%2Fmeet.example.com", "<a href=\"https://meet.example.com/a\">",
    ])
    func leftOut(_ link: String) {
        let text = EventText("Before \(link) after", limit: 1000).withoutLinks.text.untrustedValue
        #expect(text.hasPrefix("Before ") && text.hasSuffix(" after") && text.contains(EventText.linkMark))
        #expect(!text.lowercased().contains("example"))
    }

    @Test(arguments: ["Room 1.5", "Lunch and/or dinner", "Dr. Example", "10:30, 2nd floor"])
    func kept(_ text: String) { #expect(EventText(text, limit: 100).withoutLinks.text.untrustedValue == text) }
}
