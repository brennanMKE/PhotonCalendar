import CalendarCore
import Testing

@testable import Policy

@Suite struct ChangeTests {
    private func decide(_ request: ChangeRequest, _ role: Role, asProposal: Bool = false, in facts: CalendarFacts? = nil) throws -> ChangeDecision {
        try role.decide(request, asProposal: asProposal, in: facts ?? calendar(), known: KnownPeople([#require(EmailAddress("bob@example.com"))]), now: now)
    }

    /// Every action alone, with `read` where the event has to be known, on every kind of request.
    @Test func everyActionGrantedAloneAndRefused() throws {
        let invitation = try event(organizer: .other(bob.person), guests: [owner])
        let requests: [(ChangeRequest, asProposal: Bool, needed: Action, approval: Bool)] = try [
            (.add(content()), false, .edit, false), (.change(event(), to: content()), false, .edit, false), (.remove(event()), false, .edit, false),
            (.add(content()), true, .propose, true), (.change(event(), to: content()), true, .propose, true), (.remove(event()), true, .propose, true),
            (.add(content(guests: ["eve@example.com"])), false, .invite, true), (.add(content(guests: ["eve@example.com"])), true, .invite, true),
            (.change(event(guests: [bob]), to: content()), false, .invite, true), (.change(event(), to: content(guests: ["eve@example.com"])), false, .invite, true),
            (.remove(event(guests: [bob])), false, .invite, true), (.remove(event(guests: [bob])), true, .invite, true),
            (.answer(invitation), false, .respond, true),
        ]
        for (request, asProposal, needed, approval) in requests {
            for action in Action.allCases {
                let decision = try decide(request, role([.read, action]), asProposal: asProposal)
                if action == needed {
                    #expect(decision == .allowed(needsApproval: approval), "\(needed) \(asProposal)")
                } else {
                    // The other reason stands for `invite` too, but an agent gets another answer.
                    if decision == .refused(.hasGuests), needed == .invite { continue }
                    guard case .refused(.actionNotGranted) = decision else { Issue.record("\(action) allowed what needs \(needed)"); continue }
                }
            }
            let without = try decide(request, role(Set(Action.allCases).subtracting([needed])), asProposal: asProposal)
            #expect(without == .refused(.actionNotGranted(needed)) || needed == .invite && without == .refused(.hasGuests))
        }
    }

    /// A refusal doesn't say more about an event than the role shows of it.
    @Test func refusalsTellNothingHidden() throws {
        let alone = try event(), withGuest = try event(guests: [bob]), ofBob = try event(organizer: .other(bob.person))
        func answer(_ request: ChangeRequest, _ role: Role, shared: Bool = false) throws -> Refusal.Answer? {
            guard case .refused(let refusal) = try decide(request, role, in: calendar(isShared: shared)) else { return nil }
            return refusal.answer(for: role)
        }
        let (blind, seeing) = try (role([.read, .edit]), role([.read, .edit], details: [.guests]))
        let far = try content(in: 90), endless = try content(repeats: "FREQ=DAILY")
        for event in [alone, withGuest, ofBob] {
            for role in [blind, seeing] {
                // Its own mistakes first, which are the same for every event. They cost nothing, so they could be made to find out.
                for new in [far, endless] {
                    #expect(try answer(.change(event, to: new), role) == .timeOutsideWindow(daysBack: 10, daysAhead: 30))
                    #expect(try answer(.remove(event, dates: new), role) == .timeOutsideWindow(daysBack: 10, daysAhead: 30))
                }
                #expect(try answer(.remove(event), role, shared: true) == .calendarReadOnly)
            }
        }
        for event in [withGuest, ofBob] {
            #expect(try answer(.change(event, to: content()), blind) == .eventNotChangeable && answer(.remove(event), blind) == .eventNotChangeable)
        }
        #expect(try answer(.remove(withGuest), seeing) == .actionNotGranted(.invite) && answer(.remove(ofBob), seeing) == .notOrganizer)
        #expect(try answer(.remove(alone), blind) == nil)
        // One that may invite doesn't learn how many there are.
        let many = try content(guests: ["a@example.com", "b@example.com", "c@example.com"])
        #expect(try answer(.change(withGuest, to: many), role([.read, .invite])) == .eventNotChangeable)
        #expect(try answer(.change(withGuest, to: many), role([.read, .invite], details: [.guests])) == .tooManyGuests(limit: 2))
    }

    /// With every permission there is, nothing that touches a guest goes without approval.
    @Test func guestsAlwaysNeedApproval() throws {
        let all = try Role(name: "all", actions: Set(Action.allCases), calendars: .only([CalendarName("home")]), daysBack: 1000, daysAhead: 1000,
                           details: Set(Detail.allCases), seesPrivateEvents: true, seesUnknownOrganizers: true, changesPerHour: 200, guestsPerEvent: 50, guestsPerDay: 100)
        let nameless = Guest(person: Person(name: nil, address: nil)), room = Guest(person: Person(name: "Room", address: "room@example.com"), isRoom: true)
        for guest in [bob, nameless, room] {
            for shared in [false, true] {
                let home = try calendar(isShared: shared)
                #expect(try decide(.change(event(guests: [guest]), to: content()), all, in: home) == .allowed(needsApproval: true))
                #expect(try decide(.remove(event(guests: [guest])), all, in: home) == .allowed(needsApproval: true))
            }
        }
        #expect(try decide(.add(content(guests: ["eve@example.com"])), all) == .allowed(needsApproval: true))
        #expect(try decide(.answer(event(organizer: .other(bob.person), guests: [owner])), all) == .allowed(needsApproval: true))
        #expect(try decide(.add(content()), all) == .allowed(needsApproval: false))
    }

    /// All 1024 kinds of roles: every set of actions, and every switch that the configuration has. None gets around the approval.
    @Test func noConfigurationTurnsTheApprovalOff() throws {
        let known = try KnownPeople([#require(EmailAddress("bob@example.com")), #require(EmailAddress("eve@example.com"))]), home = try CalendarName("home")
        let requests: [ChangeRequest] = try [
            .add(content(guests: ["eve@example.com"])), .change(event(), to: content(guests: ["eve@example.com"])), .change(event(guests: [bob]), to: content()),
            .change(event(guests: [bob]), to: content(), dates: content(repeats: "FREQ=DAILY;COUNT=2")), .remove(event(guests: [bob])),
            .remove(event(guests: [bob]), dates: content(repeats: "FREQ=DAILY;COUNT=2")), .answer(event(organizer: .other(bob.person), guests: [owner])),
        ]
        var allowed = 0
        for bits in 0..<1024 {
            func has(_ bit: Int) -> Bool { bits >> bit & 1 == 1 }
            let actions = Set(Action.allCases.enumerated().filter { has($0.offset) }.map(\.element))
            // Some sets can't be a role at all.
            guard let role = try? Role(
                name: "r", actions: actions, calendars: has(6) ? .any : .only([home]), daysBack: 3650, daysAhead: 3650,
                details: has(7) ? Set(Detail.allCases) : [], seesPrivateEvents: has(8), seesUnknownOrganizers: has(9), changesPerHour: Role.Limit.changesPerHour,
                guestsPerEvent: Role.Limit.guestsPerEvent, guestsPerDay: Role.Limit.guestsPerDay)
            else { continue }
            for request in requests {
                for asProposal in [false, true] {
                    switch try role.decide(request, asProposal: asProposal, in: calendar(isShared: has(6)), known: known, now: now) {
                    case .allowed(let needsApproval):
                        allowed += 1
                        #expect(needsApproval, "\(actions) \(request)")
                    case .refused: break
                    }
                }
            }
        }
        #expect(allowed > 500)
    }

    @Test func changingNeedsToSeeTheEvent() throws {
        let editor = try role([.read, .edit])
        for (found, reason) in try [(nil, Refusal.notFound), (event(in: 40), .eventOutsideWindow), (event(visibility: .onlyOwner), .privateEvent),
                                    (event(organizer: .unknown), .unknownOrganizer)] as [(EventDate?, Refusal)] {
            #expect(try decide(.remove(found), editor) == .refused(reason))
            #expect(try decide(.change(found, to: content()), editor) == .refused(reason))
            #expect(reason.answer(for: editor) == .notFound)
        }
        #expect(try decide(.remove(event()), role([.edit])) == .refused(.actionNotGranted(.read)))
        #expect(try decide(.add(content()), role([.edit])) == .allowed(needsApproval: false))
    }

    @Test func eventsOfOthers() throws {
        let all = try role(Set(Action.allCases)), invitation = try event(organizer: .other(bob.person), guests: [owner])
        #expect(try decide(.remove(invitation), all) == .refused(.notOrganizer))
        #expect(try decide(.change(invitation, to: content()), all) == .refused(.notOrganizer))
        #expect(try decide(.answer(event()), all) == .refused(.notInvited))
        #expect(try decide(.answer(event(organizer: .other(bob.person))), all) == .refused(.notInvited))
    }

    @Test func sharedAndReadOnlyCalendars() throws {
        let shared = try calendar(isShared: true), closed = try calendar(isWritable: false)
        let anywhere = try role([.edit, .propose]), named = try role([.edit], .only([CalendarName("home")])), elsewhere = try role([.edit], .only([CalendarName("work")]))
        #expect(try decide(.add(content()), anywhere, in: shared) == .refused(.sharedCalendar))
        #expect(try decide(.add(content()), anywhere, asProposal: true, in: shared) == .allowed(needsApproval: true))
        #expect(try decide(.add(content()), named, in: shared) == .allowed(needsApproval: false))
        #expect(try decide(.add(content()), named, in: closed) == .refused(.calendarNotWritable))
        #expect(try decide(.add(content()), elsewhere) == .refused(.calendarNotAllowed))
    }

    @Test func limits() throws {
        let host = try role([.edit, .invite, .propose])
        #expect(try decide(.add(content(guests: ["a@example.com", "b@example.com", "c@example.com"])), host) == .refused(.tooManyGuests(limit: 2)))
        for new in try [content(in: 40), content(in: -20), content(in: 1, length: 86_400 * 100)] {
            #expect(try decide(.add(new), host) == .refused(.timeOutsideWindow))
            #expect(try decide(.add(new), host, asProposal: true) == .refused(.timeOutsideWindow))
        }
        // Without approval, no date may be outside.
        #expect(try decide(.add(content(repeats: "FREQ=DAILY;COUNT=20")), host) == .allowed(needsApproval: false))
        for rule in ["FREQ=DAILY;COUNT=50", "FREQ=DAILY", "FREQ=YEARLY", "FREQ=YEARLY;INTERVAL=1000", "FREQ=DAILY;COUNT=999999999"] {
            #expect(try decide(.add(content(repeats: rule)), host) == .refused(.timeOutsideWindow))
            #expect(try decide(.add(content(repeats: rule)), host, asProposal: true) == .allowed(needsApproval: true))
        }
    }

    /// Whoever changes or removes more than one date touches all of them.
    @Test func manyDatesOfAnEvent() throws {
        let editor = try role([.read, .edit]), proposer = try role([.read, .propose])
        for (dates, isAllowed, isProposable) in try [
            (content(repeats: "FREQ=DAILY;COUNT=20"), true, true), (content(repeats: "FREQ=DAILY"), false, true), (content(in: -40, repeats: "FREQ=DAILY;COUNT=42"), false, false),
        ] {
            for request in try [ChangeRequest.remove(event(), dates: dates), .change(event(), to: content(), dates: dates)] {
                #expect(try decide(request, editor) == (isAllowed ? .allowed(needsApproval: false) : .refused(.timeOutsideWindow)))
                #expect(try decide(request, proposer, asProposal: true) == (isProposable ? .allowed(needsApproval: true) : .refused(.timeOutsideWindow)))
            }
        }
    }

    @Test func eventsThatWereNotReadCompletely() throws {
        let editor = try role([.read, .edit]), long = try event(title: String(repeating: "x", count: 5000)), odd = try event(repetition: .unreadable(.unsupported))
        for found in [long, odd] {
            #expect(try decide(.change(found, to: content()), editor) == .refused(.eventNotComplete))
            #expect(try decide(.remove(found), editor) == .allowed(needsApproval: false))
        }
    }
}

@Suite struct RoleTests {
    private func make(_ actions: Set<Action> = [.read], name: String = "a", back: Int = 1, details: Set<Detail> = [], changes: Int = 1, guests: Int = 1) throws -> Role {
        try Role(name: name, actions: actions, calendars: .any, daysBack: back, daysAhead: 1, details: details, changesPerHour: changes, guestsPerEvent: guests)
    }

    @Test func rolesThatCannotBeMade() throws {
        #expect(throws: RoleError.empty(.role)) { try make(name: "") }
        #expect(throws: RoleError.controlCharacter(.role)) { try make(name: "a\n") }
        #expect(throws: RoleError.outOfRange(.daysBack, limit: 36_525)) { try make(back: -1) }
        #expect(throws: RoleError.outOfRange(.changesPerHour, limit: 200)) { try make(changes: 201) }
        #expect(throws: RoleError.outOfRange(.guestsPerEvent, limit: 50)) { try make(guests: 51) }
        #expect(throws: RoleError.detailsWithoutRead) { try make([.availability], details: [.notes]) }
        #expect(throws: RoleError.respondWithoutRead) { try make([.respond]) }
        #expect(throws: RoleError.empty(.calendar)) { try CalendarName("") }
    }
}
