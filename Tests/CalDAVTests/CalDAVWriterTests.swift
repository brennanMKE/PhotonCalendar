import AuditLog
import CalendarCore
import CalendarTestSupport
import Foundation
import Policy
import Testing

@testable import CalDAV
@testable import Changes

private let kim = EmailAddress("kim@example.com")!, robin = EmailAddress("robin@example.com")!

private func edits(_ change: (inout EventEdits) -> Void) -> EventEdits {
    var edits = EventEdits()
    change(&edits)
    return edits
}
private let title = edits { $0.title = "New" }

@Suite(.timeLimit(.minutes(1))) struct CalDAVWriterTests {
    private let setup = CalDAVSetup()
    private var server: ScriptedCalDAV { setup.server }

    init() {
        server.add(calendar: "home")
        server.add(calendar: "work", isReadOnly: true)
        server.put("lunch.ics", in: "home", lines(5, "Lunch", "X-UNKNOWN:1\nBEGIN:VALARM\nTRIGGER:-PT5M\nEND:VALARM"))
        server.put("gym.ics", in: "home", lines(2, "Gym", "RRULE:FREQ=DAILY;COUNT=5"), lines(27, "Run", line("RECURRENCE-ID", 26)))
        server.put("meeting.ics", in: "home", lines(10, "Meeting", "ORGANIZER:mailto:alex@example.com\nATTENDEE;PARTSTAT=ACCEPTED:mailto:alex@example.com\nATTENDEE;PARTSTAT=ACCEPTED:mailto:kim@example.com"))
        server.put("invitation.ics", in: "home", lines(12, "Party", "RRULE:FREQ=DAILY;COUNT=3\nORGANIZER:mailto:kim@example.com\nATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:alex@example.org\nATTENDEE:mailto:robin@example.com"))
    }

    /// Makes changes as the desk does, with a ledger of its own.
    private final class Maker: Sendable {
        let path = FileManager.default.temporaryDirectory.path + "/dav-writer-\(UUID().uuidString)"
        let ledger: ChangeLedger
        let source: CalDAVSource
        let writer: CalDAVWriter

        init(_ source: CalDAVSource, _ clock: ManualClock) async throws {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            ledger = ChangeLedger(folder: path)
            self.source = source
            writer = CalDAVWriter(source, clock: clock, now: { now })
            try await ledger.create()
            try await ledger.open()
        }
        deinit { try? FileManager.default.removeItem(atPath: path) }

        func make(_ change: PlannedChange, isAllowed: @escaping @Sendable () -> Bool = { true }) async throws -> WriteResult {
            let operation = ChangeOperation(id: SHA256.digest(Array(UUID().uuidString.utf8)), content: change.hash)
            let permit = try await ledger.permit(for: PermitRequest(agent: nil, change: change, operation: operation))
            let approved = ApprovedChange(change, permit: permit, isAllowed: isAllowed), result = await writer.make(approved)
            try await approved.finish(result.outcome, versions: change.steps.indices.map { $0 < result.versions.count ? result.versions[$0] : nil })
            return result
        }

        func undo() async throws -> WriteResult { try await make(try PlannedUndo(try #require(try await ledger.status().changes.last)).change) }
        func change(_ file: String, date hours: Int? = nil, _ edits: EventEdits, scope: ChangeScope?) async throws -> WriteResult {
            try await make(try .changing(try await event(file, date: hours), edits, scope: scope, newID: EventID("pc" + String(repeating: "0a", count: 20))!))
        }
        func remove(_ file: String, date hours: Int? = nil, scope: ChangeScope?) async throws -> WriteResult {
            try await make(try .removing(try await event(file, date: hours), scope: scope))
        }
        func answer(_ file: String, date hours: Int? = nil, _ answer: Guest.Answer, scope: ChangeScope?) async throws -> WriteResult {
            try await make(try .answering(try await event(file, date: hours), answer, scope: scope))
        }

        /// - Parameter hours: which date, if it repeats.
        func event(_ file: String, date hours: Int? = nil) async throws -> ChangedEvent {
            let id = CalDAVNames.id(of: file + ".ics"), list = try await source.event(id, in: home), series = try #require(list.events.first)
            let key: OccurrenceKey? = if case .series = series.repetition { hours.map { .instant(at($0)) } ?? OccurrenceKey(series.time) } else { nil }
            return ChangedEvent(date: try #require(try list.date(of: id, key: key)), series: series, changedDates: Array(list.events.dropFirst()))
        }
        func titles(_ file: String) async throws -> [String] {
            try await source.event(CalDAVNames.id(of: file + ".ics"), in: home).events.map { $0.title?.text.untrustedValue ?? "" }
        }
    }

    private func run(_ body: @escaping @Sendable (Maker) async throws -> Void) async throws {
        try await setup.run { source in try await body(try await Maker(source, setup.clock)) }
    }

    private let newID = "pc" + String(repeating: "0a", count: 20)
    private func new(guests: [EmailAddress] = []) throws -> PlannedChange {
        .adding(try EventContent(time: time(8), repeats: Repeats(rule: try RecurrenceRule("FREQ=WEEKLY;COUNT=3")), title: "New, one", place: "Here", notes: "a\r\nb",
                                 guests: guests.map { .init(address: $0) }, visibility: .onlyOwner, isBusy: false), as: EventID(newID)!, to: home)
    }
    private var changes: [ScriptedCalDAV.Seen] { server.seen.filter { !$0.isReading } }

    // MARK: Making them

    @Test func adding() async throws {
        try await run { maker in
            let result = try await maker.make(try new(guests: [kim]))
            #expect(result.outcome == .done && result.versions.first != .some(nil))
            #expect(changes.map(\.method) == ["PUT"] && changes[0].headers["if-none-match"] == "*" && changes[0].path == "/dav/calendars/alex/home/\(newID).ics")
            let event = try #require(try await maker.source.event(EventID(newID)!, in: home).events.first)
            #expect(event.organizer == .owner && event.version == result.versions[0])
            #expect(server.told == [.init(file: newID + ".ics", people: ["kim@example.com"])])
            // The same again isn't a second event, and another one with this name isn't taken for it.
            #expect(try await maker.make(try new(guests: [kim])).outcome == .done)
            let other = PlannedChange.adding(try EventContent(time: time(9), title: "Other"), as: EventID(newID)!, to: home)
            #expect(try await maker.make(other) == WriteResult(.notDone, problem: .source(.refused)))
            #expect(server.told.count == 1)
        }
    }

    /// What isn't changed stays, also what PhotonCalendar doesn't know.
    @Test func changing() async throws {
        try await run { maker in
            let event = try await maker.event("lunch")
            #expect(try await maker.make(.changing(event, title, scope: nil, newID: EventID(newID)!)).outcome == .done)
            let text = try #require(server.text("lunch.ics", in: "home"))
            #expect(text.contains("SUMMARY:New\n") && text.contains("X-UNKNOWN:1\n") && text.contains("TRIGGER:-PT5M\n") && changes[0].headers["if-match"] == event.date.event.version.value)
            #expect(try await maker.undo().outcome == .done)
            #expect(try await maker.titles("lunch") == ["Lunch"] && server.told.isEmpty)
            #expect(try await maker.remove("lunch", scope: nil).outcome == .done && !server.files(in: "home").contains("lunch.ics"))
        }
    }

    @Test func datesOfASeries() async throws {
        try await run { maker in
            // One that is only in the rule, one that was changed before, and a removed one.
            #expect(try await maker.change("gym", date: 50, title, scope: .thisOne).outcome == .done)
            #expect(try await maker.titles("gym") == ["Gym", "Run", "New"])
            #expect(try await maker.undo().outcome == .done)
            #expect(try await maker.titles("gym") == ["Gym", "Run", "Gym"])
            #expect(try await maker.change("gym", date: 26, title, scope: .thisOne).outcome == .done)
            #expect(try await maker.titles("gym") == ["Gym", "New", "Gym"])
            #expect(try await maker.remove("gym", date: 26, scope: .thisOne).outcome == .done)
            #expect(try await maker.remove("gym", date: 74, scope: .thisOne).outcome == .done)
            #expect(try await maker.titles("gym") == ["Gym", "Gym"] && server.text("gym.ics", in: "home")?.contains("EXDATE:\(OccurrenceKey.instant(at(26)))\n") == true)

            // All later dates become an event of their own.
            let split = try PlannedChange.changing(await maker.event("gym", date: 50), title, scope: .thisAndLater, newID: EventID(newID)!)
            #expect(try await maker.make(split).outcome == .done && server.files(in: "home").contains(newID + ".ics"))
            #expect(try await maker.change("gym", edits { $0.place = "There" }, scope: .all).outcome == .done)
            #expect(try await maker.remove("gym", scope: .all).outcome == .done && !server.files(in: "home").contains("gym.ics"))
        }
    }

    @Test func answering() async throws {
        try await run { maker in
            #expect(try await maker.answer("invitation", date: 36, .declined, scope: .thisOne).outcome == .done)
            #expect(try await maker.answer("invitation", .accepted, scope: .all).outcome == .done)
            let events = try await maker.source.event(CalDAVNames.id(of: "invitation.ics"), in: home).events
            #expect(events.map { $0.guests.items.map(\.answer) } == [[.accepted, .none], [.declined, .none]])
            #expect(server.told == Array(repeating: .init(file: "invitation.ics", people: ["kim@example.com"]), count: 2))
        }
    }

    // MARK: Not making them

    @Test func somebodyElseWasFaster() async throws {
        try await run { maker in
            let event = try await maker.event("lunch"), gym = try await maker.event("gym", date: 50), wanted = WriteResult(.notDone, problem: .changedMeanwhile)
            server.put("lunch.ics", in: "home", lines(5, "Lunch"))
            server.put("gym.ics", in: "home", lines(2, "Gym", "RRULE:FREQ=DAILY;COUNT=5"))
            #expect(try await maker.make(.changing(event, title, scope: nil, newID: EventID(newID)!)) == wanted)
            #expect(try await maker.make(.removing(event, scope: nil)) == wanted)
            #expect(try await maker.make(.removing(gym, scope: .thisOne)) == wanted)
            #expect(try await maker.make(.removing(gym, scope: .all)) == wanted)
            #expect(changes.isEmpty)
            // Between the last look and the change.
            let again = try await maker.event("lunch")
            server.failChanges(.status(412))
            #expect(try await maker.make(.changing(again, title, scope: nil, newID: EventID(newID)!)) == wanted)
            server.remove("lunch.ics", in: "home")
            #expect(try await maker.make(.removing(again, scope: nil)) == wanted)
        }
    }

    @Test func missingAnswers() async throws {
        try await run { maker in
            server.failChanges(.hangUpAfterwards)
            let change = try PlannedChange.changing(await maker.event("lunch"), title, scope: nil, newID: EventID(newID)!), result = try await maker.make(change)
            #expect(result.outcome == .done && result.versions.first != .some(nil) && changes.count == 1)
            server.failChanges(.hangUp)
            #expect(try await maker.undo() == WriteResult(.unknown, problem: .source(.unavailable)) && changes.count == 2)
            server.failChanges(.status(500))
            #expect(try await maker.remove("lunch", scope: nil).outcome == .unknown && changes.count == 3)
            server.failChanges(.hangUpAfterwards, .hangUpAfterwards, .hangUpAfterwards)
            #expect(try await maker.remove("lunch", scope: nil).outcome == .done)
            #expect(try await maker.make(new()).outcome == .done)
            #expect(try await maker.remove("gym", date: 50, scope: .thisOne).outcome == .done && changes.count == 6)
        }
    }

    /// An event that the server can't give isn't gone.
    @Test func aServerThatBreaksDown() async throws {
        try await run { maker in
            server.failChanges(.breakDown)
            let result = try await maker.remove("lunch", scope: nil)
            #expect(result.outcome == .unknown && server.files(in: "home").contains("lunch.ics"))
        }
    }

    @Test func refusals() async throws {
        try await run { maker in
            let change = try PlannedChange.changing(await maker.event("lunch"), title, scope: nil, newID: EventID(newID)!)
            for (status, problem) in [(400, SourceError.refused), (301, .refused), (403, .refused), (401, .loginRefused), (429, .tooManyRequests)] {
                server.failChanges(.status(status))
                #expect(try await maker.make(change) == WriteResult(.notDone, problem: .source(problem)), "\(status)")
            }
            let sent = changes.count
            #expect(try await maker.make(change, isAllowed: { false }) == WriteResult(.notDone, problem: .heldBack) && changes.count == sent)
        }
    }

    /// A server that doesn't say which version it stored. It is looked up, because undoing needs it.
    @Test func serversWithoutVersions() async throws {
        server.giveNoVersions()
        try await run { maker in
            let result = try await maker.change("lunch", title, scope: nil)
            #expect(result.outcome == .done && result.versions.first != .some(nil))
            #expect(try await maker.undo().outcome == .done)
        }
    }

    /// The server tells everybody who is a guest of something that is different.
    @Test func guestsWhomTheChangeDoesNotName() async throws {
        let guest = "ORGANIZER:mailto:alex@example.com\nATTENDEE:mailto:alex@example.com\nATTENDEE:mailto:"
        server.put("team.ics", in: "home", lines(2, "Team", "RRULE:FREQ=DAILY;COUNT=5\n\(guest)robin@example.com"), lines(27, "Two", "\(line("RECURRENCE-ID", 26))\n\(guest)kim@example.com"))
        try await run { maker in
            // Without this date the series is different too, and the guests of the series would hear of it.
            let event = try await maker.event("team", date: 26), change = try PlannedChange.removing(event, scope: .thisOne)
            #expect(change.otherPeople == [robin] && change.requests.count == 2)
            // If the series wasn't known, or got its guest later, nobody hears of it.
            let unknown = try await maker.make(.removing(ChangedEvent(date: event.date), scope: .thisOne))
            #expect(unknown == WriteResult(.notDone, problem: .source(.refused)))
            #expect(changes.isEmpty && server.told.isEmpty)
            #expect(try await maker.change("team", date: 26, title, scope: .thisOne).outcome == .done)
            #expect(server.told == [.init(file: "team.ics", people: ["kim@example.com"])])
            #expect(try await maker.remove("team", scope: .all).outcome == .done)
            #expect(server.told.last?.people == ["kim@example.com", "robin@example.com"])
            #expect(server.told.count == 2)
        }
        server.put("team.ics", in: "home", lines(2, "Team", "RRULE:FREQ=DAILY;COUNT=5\n\(guest)robin@example.com"), lines(27, "Two", "\(line("RECURRENCE-ID", 26))\n\(guest)kim@example.com"))
        try await run { maker in
            let removed = try await maker.remove("team", date: 26, scope: .thisOne)
            #expect(removed.outcome == .done && server.told.last?.people == ["kim@example.com", "robin@example.com"])
        }
    }

    /// Guests would never hear of it there, but the owner approved that they do.
    @Test func serversThatTellNobody() async throws {
        server.tellNobody()
        try await run { maker in
            let refused = WriteResult(.notDone, problem: .source(.refused)), added = try await maker.make(new(guests: [kim]))
            #expect(added == refused)
            #expect(try await maker.change("meeting", title, scope: nil) == refused)
            #expect(try await maker.answer("invitation", .accepted, scope: .all) == refused && changes.isEmpty)
            #expect(try await maker.make(new()).outcome == .done)
        }
    }
}
