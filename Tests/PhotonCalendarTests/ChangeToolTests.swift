import AgentInterface
import AuditLog
import CalendarCore
import CalendarTestSupport
import Foundation
import Policy
import Synchronization
import Testing

@testable import Changes
@testable import PhotonCalendar

/// Makes approved changes in the invented calendar.
private final class ScriptedWriter: CalendarWriter {
    let source: ScriptedSource
    let made = Mutex(0)
    let result = Mutex<WriteResult?>(nil)
    let isStalled = Atomic(false)

    init(_ source: ScriptedSource) { self.source = source }

    nonisolated(nonsending) func make(_ change: borrowing ApprovedChange) async -> WriteResult {
        while isStalled.load(ordering: .sequentiallyConsistent) { await Task.yield() }
        guard change.mayChange else { return WriteResult(.notDone, problem: .heldBack) }
        guard let steps = change.take() else { return WriteResult(.unknown) }
        made.withLock { $0 += 1 }
        if let result = result.withLock({ $0 }) { return result }
        let calendar = change.calendar
        source.change { events in
            for step in steps {
                switch step {
                case .add(let id, let new): events.append(Self.event(id, new, calendar))
                case .replace(let target, _, let new):
                    // One date of a series becomes an event of its own.
                    if let date = target.date {
                        events.append(Self.event(EventID(target.event.value + "_own")!, new, calendar, .changedDate(of: target.event, date)))
                    } else {
                        events.removeAll { $0.id == target.event }
                        events.append(Self.event(target.event, new, calendar))
                    }
                case .remove(let target, _): events.removeAll { $0.id == target.event }
                case .answer(let target, _, _, let answer):
                    guard let index = events.firstIndex(where: { $0.id == target.event }) else { continue }
                    let old = events[index]
                    let guests = old.guests.items.map { Guest(person: $0.person, answer: $0.isOwner ? answer : $0.answer, isOwner: $0.isOwner) }
                    events[index] = Event(
                        id: old.id, calendar: calendar, version: EventVersion("2")!, time: old.time, repetition: old.repetition, organizer: old.organizer,
                        title: old.title?.text.untrustedValue, guests: LimitedList(guests, limit: 50))
                }
            }
        }
        return WriteResult(.done, versions: steps.map { _ in EventVersion("2") })
    }

    private static func event(_ id: EventID, _ new: EventContent, _ calendar: CalendarID, _ repetition: Event.Repetition? = nil) -> Event {
        Event(
            id: id, calendar: calendar, version: EventVersion("2")!, time: new.time, repetition: repetition ?? new.repeats.map { .series($0) } ?? .none,
            visibility: new.visibility, isBusy: new.isBusy, organizer: .owner, title: new.title, place: new.place, notes: new.notes,
            guests: LimitedList(new.guests.map { Guest(person: Person(name: nil, address: $0.address.text.untrustedValue), isOptional: $0.isOptional) }, limit: 50))
    }
}

/// The tools with a desk and a ledger, in a private folder that is deleted with this.
private final class ChangeServer: Sendable {
    let path = FileManager.default.temporaryDirectory.path + "/changetools-\(UUID().uuidString)"
    let tools: ToolServer
    let writer: ScriptedWriter
    let desk: ChangeDesk
    let ledger: ChangeLedger
    let changer: CalendarChanger

    init(_ role: Role, more: [Event] = []) async throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let ledger = ChangeLedger(folder: path)
        self.ledger = ledger
        try await ledger.create()
        try await ledger.open()
        var parts: (ScriptedWriter, ChangeDesk, CalendarChanger)?
        tools = try ToolServer(role, more: more) { setup, source, state, tokens in
            let writer = ScriptedWriter(source)
            let record: @Sendable (AuditRecord) async throws(AuditLogError) -> Void = { record async throws(AuditLogError) in
                if state.logFails.withLock({ $0 }) { throw .notAccepted }
                state.records.withLock { $0.append(record) }
            }
            let desk = ChangeDesk(
                ledger: ledger, settings: .init(),
                clock: LedgerClock { .init(boot: [1], elapsed: 1000, wall: Int64(ToolServer.now.secondsSince1970)) }, write: record
            ) { submitter in
                guard tokens.isValid(Agent(id: AgentID(submitter.agent), tokenID: submitter.tokenID)) else { return nil }
                return state.role.withLock { $0 }.map { ChangeAuthority(role: $0, known: setup.known) }
            }
            let changer = CalendarChanger(
                setup: setup, source: source, writer: writer, desk: desk, now: { ToolServer.now }, roles: { _ in state.role.withLock { $0 } }, record: record)
            parts = (writer, desk, changer)
            return changer
        }
        (writer, desk, changer) = parts!
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    var made: Int { writer.made.withLock { $0 } }
    func event(_ id: String) -> Event? { tools.source.events.first { $0.id.value == id } }
    func call(_ tool: String, _ arguments: String) async throws -> (text: String, isError: Bool) { try await tools.call(tool, arguments) }
    func json(_ tool: String, _ arguments: String) async throws -> [String: String] {
        try await tools.json(tool, arguments).compactMapValues { $0 as? String }
    }
    func run(_ body: () async throws -> Void) async throws { try await tools.run(body) }
}

@Suite(.timeLimit(.minutes(1))) struct ChangeToolTests {
    private static let full: Set<Policy.Action> = [.availability, .read, .propose, .edit, .invite]
    private func add(_ key: String = "k1", calendar: String = "personal", _ more: String = "") -> String {
        #"{"calendar":"\#(calendar)","title":"Lunch","start":"2027-06-04T12:00","end":"2027-06-04T13:00","key":"\#(key)"\#(more)}"#
    }
    private func dentist(_ more: String) -> String { #"{"calendar":"personal","event":"dentist","key":"k1"\#(more)}"# }
    private func gym(_ more: String) -> String { #"{"calendar":"personal","event":"gym","date":"20270603T053000Z","key":"k1"\#(more)}"# }

    @Test func adding() async throws {
        let server = try await ChangeServer(ToolServer.role(Self.full))
        try await server.run {
            let reply = try await server.json("add_event", add("k1", #","place":"Example Street 1","notes":"Bring Kim's book","visibility":"private","busy":false"#))
            #expect(reply["status"] == "done")
            let event = try #require(server.event(reply["event"] ?? ""))
            #expect(event.title?.text.untrustedValue == "Lunch" && event.place?.text.untrustedValue == "Example Street 1" && !event.isBusy && event.visibility == .onlyOwner)
            #expect(TimeText.text(event.time.span(daysIn: .utc).start, in: ToolServer.berlin) == "2027-06-04T12:00:00+02:00")
            let status = try await server.json("get_change", #"{"change":"\#(reply["change"] ?? "")"}"#)
            #expect(status["status"] == "done" && status["change"] == reply["change"])
            // Whole days, with the last one, and one that repeats in another zone.
            let days = try await server.json("add_event", #"{"calendar":"personal","title":"Trip","start":"2027-06-08","end":"2027-06-09","key":"k2"}"#)
            guard case .allDay(let start, let end)? = server.event(days["event"] ?? "")?.time.kind else { Issue.record("Not whole days"); return }
            #expect(start.description == "2027-06-08" && end.description == "2027-06-10")
            let call = try await server.json("add_event", #"{"calendar":"personal","title":"Call","start":"2027-06-08T09:00","end":"2027-06-08T10:00","time_zone":"America/New_York","repeats":"FREQ=WEEKLY;COUNT=3","key":"k3"}"#)
            let series = try #require(server.event(call["event"] ?? ""))
            guard case .timed(let from, _) = series.time.kind, case .series(let repeats) = series.repetition else { Issue.record("Not a series"); return }
            #expect(from.zone.name == "America/New_York" && from.civil.hour == 9 && repeats.rule?.end == .count(3))
        }
        #expect(server.tools.records().prefix(3) == ["add allowed", "write allowed", "write done"])
    }

    /// Each tool, with and without what it needs.
    @Test func everyActionGrantedAndRefused() async throws {
        let guests = #","guests":["kim@example.com"]"#, propose = #","propose":true"#
        let cases: [(tool: String, arguments: String, needed: Policy.Action, status: String)] = [
            ("add_event", add(), .edit, "done"), ("propose_event", add(), .propose, "waiting_for_approval"), ("add_event", add("k1", guests), .invite, "waiting_for_approval"),
            ("propose_event", add("k1", guests), .invite, "waiting_for_approval"),
            ("change_event", dentist(#","title":"x""#), .edit, "done"), ("change_event", dentist(#","title":"x""# + propose), .propose, "waiting_for_approval"),
            ("change_event", dentist(guests), .invite, "waiting_for_approval"),
            ("remove_event", dentist(""), .edit, "done"), ("remove_event", dentist(propose), .propose, "waiting_for_approval"),
        ]
        for (tool, arguments, needed, status) in cases {
            for isGranted in [true, false] {
                let others = Self.full.subtracting([needed])
                let server = try await ChangeServer(ToolServer.role(isGranted ? [.read, needed] : others, details: [.guests])), before = server.tools.source.events
                try await server.run {
                    if isGranted {
                        #expect(try await server.json(tool, arguments)["status"] == status, "\(tool) \(needed)")
                        #expect(server.made == (status == "done" ? 1 : 0))
                    } else {
                        let (text, isError) = try await server.call(tool, arguments)
                        #expect(isError && text.contains("\"\(needed.rawValue)\""), "\(tool) \(needed): \(text)")
                        #expect(server.made == 0 && server.tools.records().allSatisfy { $0.contains("refused:actionNotGranted:\(needed.rawValue)") })
                    }
                    if server.made == 0 { #expect(server.tools.source.events == before) }
                }
            }
        }
    }

    @Test func theDatesMustBeNamed() async throws {
        let server = try await ChangeServer(ToolServer.role(Self.full)), before = server.tools.source.events
        try await server.run {
            for (tool, more) in [("change_event", #","title":"x""#), ("remove_event", "")] {
                let (text, isError) = try await server.call(tool, gym(more))
                #expect(isError && text.contains("this_one, this_and_later or all"))
            }
            #expect(try await server.call("remove_event", dentist(#","dates":"all""#)).text.contains("doesn't repeat"))
            #expect(server.tools.source.events == before && server.made == 0)

            #expect(try await server.json("change_event", gym(#","start":"2027-06-03T08:00","dates":"this_one""#))["status"] == "done")
            let own = try #require(server.event("gym_own"))
            // As long as before.
            #expect(own.time.span(daysIn: .utc).end.secondsSince1970 - own.time.span(daysIn: .utc).start.secondsSince1970 == 3600)
        }
    }

    /// The gym goes on forever, so ending it reaches further than the role does.
    @Test func moreThanOneDate() async throws {
        let server = try await ChangeServer(ToolServer.role(Self.full))
        try await server.run {
            #expect(try await server.call("remove_event", gym(#","dates":"this_and_later""#)).text.contains("days ahead"))
            let reply = try await server.json("remove_event", #"{"calendar":"personal","event":"gym","date":"20270603T053000Z","key":"k2","dates":"this_and_later","propose":true}"#)
            #expect(reply["status"] == "waiting_for_approval" && server.made == 0)
            // The stand-up has guests, and a date that was moved.
            let standup = #"{"calendar":"work","event":"standup","date":"20270604T073000Z","key":"k3","dates":"this_and_later","title":"x"}"#
            #expect(try await server.json("change_event", standup)["status"] == "waiting_for_approval")
        }
    }

    // MARK: Invitations

    @Test func answering() async throws {
        let server = try await ChangeServer(ToolServer.role([.read, .respond])), none = try await ChangeServer(ToolServer.role(Self.full))
        func answer(_ event: String, _ answer: String = "yes", key: String = "a", more: String = "") -> String {
            #"{"calendar":"work","event":"\#(event)","answer":"\#(answer)","key":"\#(key)"\#(more)}"#
        }
        try await none.run {
            let refused = try await none.call("answer_invitation", answer("review"))
            #expect(refused.isError)
        }
        try await server.run {
            // No role can do it without the owner.
            let reply = try await server.json("answer_invitation", answer("review"))
            #expect(reply["status"] == "waiting_for_approval" && server.made == 0)
            let item = try #require(server.desk.items().first)
            try await server.desk.approve(OwnerProof(id: item.id, hash: item.change.hash))
            _ = try await server.desk.make(item.id, through: server.writer)
            #expect(server.event("review")?.guests.items.first(where: \.isOwner)?.answer == .accepted)
            #expect(try await server.json("answer_invitation", answer("review"))["status"] == "done")
            #expect(try await server.call("answer_invitation", answer("review", key: "b")).text.contains("like that already"))
            // An invitation that the agent can't see, one's own event, and an answer that isn't one.
            let hidden = try await server.call("answer_invitation", answer("offer", key: "c")), missing = try await server.call("answer_invitation", answer("nothing", key: "d"))
            #expect(hidden.isError && hidden.text == missing.text)
            let own = try await server.call("answer_invitation", answer("standup-1", key: "e", more: #","dates":"this_one""#))
            #expect(own.isError)
            #expect(try await server.call("answer_invitation", answer("review", "perhaps", key: "f")).text.contains("yes, maybe or no"))
            #expect(server.made == 1)
        }
    }

    // MARK: Undoing

    @Test func undoing() async throws {
        let server = try await ChangeServer(ToolServer.role(Self.full)), changer = server.changer
        func undo(_ number: Int) async -> (ChangeDesk.Status?, UndoProblem?) {
            do throws(UndoProblem) { return (try await changer.undo(number).status, nil) } catch { return (nil, error) }
        }
        try await server.run {
            let title = server.event("dentist")?.title
            _ = try await server.json("change_event", dentist(#","title":"x""#))
            #expect(server.event("dentist")?.title != title)
            let first = await undo(1), again = await undo(1)
            #expect(first.0 == .ended(.done) && again.0 == .ended(.done) && server.event("dentist")?.title == title && server.made == 2)
            // The owner changed it since, or removed it.
            for remove in [false, true] {
                _ = try await server.json("change_event", #"{"calendar":"personal","event":"dentist","title":"y","key":"\#(remove)"}"#)
                let made = server.made, number = try #require(try await server.ledger.status().changes.last?.id)
                server.tools.source.change { events in
                    let old = events.first { $0.id.value == "dentist" }!
                    events.removeAll { $0.id.value == "dentist" }
                    guard !remove else { return }
                    events.append(Event(id: old.id, calendar: old.calendar, version: EventVersion("9")!, time: old.time, repetition: .none, organizer: .owner, title: "Mine"))
                }
                let late = await undo(number)
                #expect(late.1 == .changedMeanwhile && server.made == made)
            }
            #expect(await undo(99).1 == .notFound)
            // With guests, it waits for the owner's approval.
            let standup = #"{"calendar":"work","event":"standup","date":"20270604T073000Z","key":"k3","dates":"this_one","title":"x"}"#
            #expect(try await server.json("change_event", standup)["status"] == "waiting_for_approval")
            let item = try #require(server.desk.items().first)
            try await server.desk.approve(OwnerProof(id: item.id, hash: item.change.hash))
            _ = try await server.desk.make(item.id, through: server.writer)
        }
    }

    // MARK: The key

    @Test func theSameKeyNeverMakesASecondEvent() async throws {
        let server = try await ChangeServer(ToolServer.role(Self.full)), count = server.tools.source.events.count
        try await server.run {
            let first = try await server.json("add_event", add()), again = try await server.json("add_event", add())
            #expect(first == again && first["status"] == "done")
            // In another order it is the same command.
            let other = #"{"key":"k1","end":"2027-06-04T13:00","start":"2027-06-04T12:00","title":"Lunch","calendar":"personal"}"#
            #expect(try await server.json("add_event", other) == first)
            #expect(try await server.call("add_event", add("k1", #","place":"x""#)).text.contains("another change"))
            #expect(try await server.call("propose_event", add()).text.contains("another change"))
            #expect(server.made == 1 && server.tools.source.events.count == count + 1)
            // Removing works once too, though the event is gone.
            let removal = #"{"calendar":"personal","event":"dentist","key":"k2"}"#
            #expect(try await server.json("remove_event", removal)["status"] == "done")
            #expect(try await server.json("remove_event", removal)["status"] == "done")
            #expect(server.made == 2)
            // Many at once.
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<3 { group.addTask { _ = try? await server.call("add_event", self.add("k3")) } }
            }
            #expect(server.made == 3)
        }
    }

    // MARK: What the owner decides

    @Test func afterTheApproval() async throws {
        let server = try await ChangeServer(ToolServer.role(Self.full))
        try await server.run {
            let reply = try await server.json("add_event", add("k1", #","guests":["kim@example.com","sam@example.com"],"optional_guests":["sam@example.com"]"#))
            let look = #"{"change":"\#(reply["change"] ?? "")"}"#
            #expect(try await server.json("get_change", look)["status"] == "waiting_for_approval")
            let item = try #require(server.desk.items().first)
            guard case .add(_, let content)? = item.change.steps.first else { Issue.record("No new event"); return }
            #expect(content.guests.map(\.isOptional) == [false, true] && item.agent == "tester")
            try await server.desk.approve(OwnerProof(id: item.id, hash: item.change.hash))
            _ = try await server.desk.make(item.id, through: server.writer)
            #expect(try await server.json("get_change", look)["status"] == "done")

            let second = try await server.json("propose_event", add("k2"))
            _ = try await server.desk.reject(ChangeID(second["change"] ?? ""))
            #expect(try await server.json("propose_event", add("k2"))["status"] == "rejected")
            #expect(try await server.call("get_change", #"{"change":"0123456789abcdef0123456789abcdef"}"#).isError)
        }
    }

    // MARK: What an agent may know

    @Test func whatCannotBeSeenDoesNotExist() async throws {
        let server = try await ChangeServer(ToolServer.role(Self.full))
        try await server.run {
            func remove(_ calendar: String, _ event: String, _ key: String) async throws -> String {
                try await server.call("remove_event", #"{"calendar":"\#(calendar)","event":"\#(event)","key":"\#(key)"}"#).text
            }
            let missing = try await remove("personal", "nothing", "a")
            #expect(try await remove("personal", "diary", "b") == missing)
            #expect(try await remove("work", "offer", "c") == missing)
            #expect(try await remove("nowhere", "diary", "d") == missing)
            #expect(try await remove("work", "review", "e").contains("Your role can't change this event"))
            #expect(try await server.call("add_event", add("f", calendar: "family")).text.contains("can't change this calendar"))
            // Others can see it, and the role doesn't name it.
            #expect(try await server.call("add_event", add("g", calendar: "work")).text.contains("can't change this calendar"))
            #expect(server.made == 0)
        }
    }

    /// Otherwise an agent could guess, and "like that already" would tell it that the guess is right.
    @Test func hiddenDetailsCannotBeReplaced() async throws {
        for (detail, value) in [(Detail.notes, #""x""#), (.guests, #"["kim@example.com"]"#)] {
            let server = try await ChangeServer(ToolServer.role(Self.full)), other = try await ChangeServer(ToolServer.role(Self.full, details: [detail]))
            let edit = #","\#(detail.rawValue)":\#(value)"#
            try await server.run {
                let refused = try await server.call("change_event", dentist(edit))
                #expect(refused.isError && refused.text.contains("doesn't show you the \(detail.rawValue)") && server.made == 0)
                #expect(try await server.call("change_event", dentist(edit).replacing("dentist", with: "nothing")).text == refused.text)
                #expect(server.tools.records() == ["change refused:hiddenDetail", "change refused:hiddenDetail"])
                let added = try await server.call("add_event", add("new", edit))
                #expect(!added.isError)
            }
            try await other.run {
                let changed = try await other.call("change_event", dentist(edit))
                #expect(!changed.isError)
            }
        }
        let server = try await ChangeServer(ToolServer.role(Self.full, details: [.guests]))
        try await server.run {
            let text = try await server.call("remove_event", #"{"calendar":"work","event":"review","key":"e"}"#).text
            #expect(text.contains("Somebody else made this event"))
        }
    }

    /// The agent sees "[link left out]", and would write that back in place of the link.
    @Test func textsWithHiddenLinks() async throws {
        let text = #","place":"Hall, https://meet.example.com/a","notes":"Bring https://example.com/b.pdf""#
        for (details, isAllowed) in [(Set<Detail>([.notes]), false), ([.notes, .meetingLinks], true)] {
            let server = try await ChangeServer(ToolServer.role(Self.full, details: details))
            try await server.run {
                let id = try await server.json("add_event", add("new", text))["event"] ?? ""
                func change(_ more: String, _ key: String) async throws -> (text: String, isError: Bool) {
                    try await server.call("change_event", #"{"calendar":"personal","event":"\#(id)","key":"\#(key)"\#(more)}"#)
                }
                for (key, more) in [("a", #","place":"Hall""#), ("b", #","notes":"Nothing""#)] {
                    let reply = try await change(more, key)
                    #expect(reply.isError != isAllowed && reply.text.contains("has a link in it") != isAllowed, "\(reply.text)")
                }
                let title = try await change(#","title":"Dinner""#, "c")
                #expect(!title.isError && server.made == (isAllowed ? 4 : 2))
            }
        }
    }

    @Test func whatGoesWrong() async throws {
        let server = try await ChangeServer(ToolServer.role(Self.full))
        try await server.run {
            server.writer.result.withLock { $0 = WriteResult(.notDone, problem: .changedMeanwhile) }
            let changed = try await server.json("change_event", dentist(#","title":"x""#))
            #expect(changed["status"] == "not_done" && changed["about"]?.contains("somebody else changed") == true)
            // Nothing came of it, so it may be tried again.
            server.writer.result.withLock { $0 = nil }
            #expect(try await server.json("change_event", dentist(#","title":"x""#))["status"] == "done")
            server.writer.result.withLock { $0 = WriteResult(.unknown) }
            #expect(try await server.json("add_event", add("u"))["status"] == "unknown")
            #expect(try await server.json("add_event", add("u"))["status"] == "unknown" && server.made == 3)
            server.tools.source.fail(with: .unavailable)
            #expect(try await server.call("add_event", add("v")).text.contains("can't be reached"))
            server.tools.source.fail(with: nil)
            try await server.ledger.stop()
            #expect(try await server.call("add_event", add("w")).text.contains("stopped all changes"))
            try await server.ledger.resume()
            server.tools.state.logFails.withLock { $0 = true }
            #expect(try await server.call("add_event", add("x")).text.contains("audit log"))
            #expect(try await server.call("remove_event", #"{"calendar":"personal","event":"nothing","key":"y"}"#).text.contains("audit log"))
            #expect(server.made == 3)
        }
    }

    /// A change that began is finished, though nobody waits for it any more.
    @Test func leavingDoesNotStopAChange() async throws {
        let server = try await ChangeServer(ToolServer.role(Self.full))
        try await server.run {
            server.writer.isStalled.store(true, ordering: .sequentiallyConsistent)
            let client = await server.tools.server.connect()
            try await client.send("POST", "/calendar/mcp", headers: ToolServer.headers + [server.tools.server.authorization], body: ToolServer.body("add_event", add()))
            while server.desk.items().isEmpty { await Task.yield() }
            await client.transport.close(.abort)
            #expect(try await server.json("get_change", #"{"change":"\#(server.desk.items()[0].id)"}"#)["status"] == "being_made")
            server.writer.isStalled.store(false, ordering: .sequentiallyConsistent)
            while server.made == 0 { await Task.yield() }
        }
        #expect(server.tools.records().last == "write done")
    }

    // MARK: Arguments

    @Test(arguments: [
        ("add_event", #"{"calendar":"personal","title":"x","start":"2027-06-04","end":"2027-06-04T13:00","key":"k"}"#, "both be days"),
        ("add_event", #"{"calendar":"personal","title":"x","start":"2027-06-04T13:00","end":"2027-06-04T12:00","key":"k"}"#, "before the start"),
        ("add_event", #"{"calendar":"personal","title":"x","start":"2027-06-04","end":"2027-06-04"}"#, "\"key\" is missing"),
        ("add_event", #"{"calendar":"personal","title":"x","start":"tomorrow","end":"2027-06-04","key":"k"}"#, "\"start\" must be"),
        ("add_event", #"{"calendar":"personal","title":"x","start":"2027-06-04","end":"2027-06-04","key":""}"#, "1 to 200"),
        ("add_event", #"{"calendar":"personal","title":"x","start":"2027-06-04","end":"2027-06-04","key":"k","guests":["Kim <kim@example.com>"]}"#, "email addresses"),
        ("add_event", #"{"calendar":"personal","title":"x","start":"2027-06-04","end":"2027-06-04","key":"k","guests":["kim@example.com","kim@example.com"]}"#, "twice"),
        ("add_event", #"{"calendar":"personal","title":"x","start":"2027-06-04","end":"2027-06-04","key":"k","optional_guests":["kim@example.com"]}"#, "needs \"guests\""),
        ("add_event", #"{"calendar":"personal","title":"x","start":"2027-06-04","end":"2027-06-04","key":"k","repeats":"every day"}"#, "FREQ=WEEKLY"),
        ("add_event", #"{"calendar":"personal","title":"x","start":"2027-06-04","end":"2027-06-04","key":"k","time_zone":"Mars/Base"}"#, "Europe/Berlin"),
        ("add_event", #"{"calendar":"personal","title":"x","start":"2027-06-04","end":"2027-06-04","key":"k","notify":false}"#, "unknown argument"),
        ("change_event", #"{"calendar":"personal","event":"dentist","key":"k"}"#, "like that already"),
        ("change_event", #"{"calendar":"personal","event":"dentist","key":"k","start":"2027-06-04"}"#, "don't fit"),
        ("change_event", #"{"calendar":"personal","event":"dentist","key":"k","dates":"some"}"#, "this_one, this_and_later or all"),
        ("get_change", #"{"change":"x"}"#, "another tool returned"),
    ])
    func wrongArguments(tool: String, arguments: String, expected: String) async throws {
        let server = try await ChangeServer(ToolServer.role(Self.full))
        try await server.run {
            let (text, isError) = try await server.call(tool, arguments)
            #expect(isError && text.contains(expected), "\(text)")
        }
        #expect(server.made == 0)
    }

    @Test func theListOfTools() async throws {
        let server = try await ChangeServer(ToolServer.role())
        try await server.run {
            let response = try await server.tools.server.request("POST", "/calendar/mcp", headers: ToolServer.headers, body: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            for name in ["list_calendars", "propose_event", "add_event", "change_event", "remove_event", "answer_invitation", "get_change"] { #expect(response.contains(#""name":"\#(name)""#)) }
        }
    }
}
