import AuditLog
import CalendarCore
import Policy
import Synchronization
import Testing

@testable import Changes

private let calendar = CalendarID("alex@example.com")!
private let facts = CalendarFacts(name: try! CalendarName("home"), isShared: false, isWritable: true)

private func content(_ title: String, rule: String? = nil, guests: [String] = []) throws -> EventContent {
    let start = ZonedTime(Instant(secondsSince1970: 1_811_900_000), in: .utc)!, end = ZonedTime(Instant(secondsSince1970: 1_811_903_600), in: .utc)!
    return try EventContent(
        time: .timed(start: start, end: end)!, repeats: try rule.map { Repeats(rule: try RecurrenceRule($0)) }, title: title,
        guests: guests.map { .init(address: EmailAddress($0)!) })
}
private func target(_ id: String, _ version: String) -> PlannedChange.Target { .init(event: EventID(id)!, version: EventVersion(version)!, date: nil) }

private struct Writer: CalendarWriter {
    var result = WriteResult(.done, versions: [EventVersion("v9"), EventVersion("v9")])
    nonisolated(nonsending) func make(_ change: borrowing ApprovedChange) async -> WriteResult {
        change.mayChange && change.take() != nil ? result : WriteResult(.notDone, problem: .heldBack)
    }
}

@Suite(.timeLimit(.minutes(1))) struct UndoTests {
    private let folder: TestFolder
    private let clock = TestClock()
    private let ledger: ChangeLedger
    private let desk: ChangeDesk
    private final class Log: Sendable { let records = Mutex<[AuditRecord]>([]) }
    private let log = Log()

    init() async throws {
        folder = try TestFolder()
        ledger = ChangeLedger(folder: folder.path, calls: FailingCalls(), clock: clock.clock)
        try await ledger.create()
        try await ledger.open()
        // No agent may do anything, so whatever works here is the owner's.
        desk = ChangeDesk(
            ledger: ledger, settings: .init(), clock: clock.clock,
            write: { [log] (record) async throws(AuditLogError) in log.records.withLock { $0.append(record) } }, authorize: { _ in nil })
    }

    /// Writes a change of an agent into the ledger. Returns its number.
    @discardableResult
    private func made(
        _ steps: [PlannedChange.Step], _ scope: ChangeScope? = nil, _ outcome: ChangeOutcome? = .done, versions: [String?] = ["v2"], key: String = "k"
    ) async throws -> Int {
        let request = PermitRequest(
            agent: .init(name: "helper", changesPerHour: 200, guestsPerDay: 100), change: PlannedChange(testing: calendar, scope, steps),
            operation: ChangeOperation(id: SHA256.digest(Array(key.utf8)), content: SHA256.digest([])))
        let permit = try await ledger.permit(for: request)
        if let outcome { try await permit.finish(outcome, versions: versions.map { $0.flatMap { EventVersion($0) } }) }
        return try #require(try await ledger.status().changes.last?.id)
    }

    private func problem<T>(_ body: () async throws(UndoProblem) -> T) async -> UndoProblem? {
        do throws(UndoProblem) { _ = try await body(); return nil } catch { return error }
    }
    private func refusal<T>(_ body: () async throws(DeskRefusal) -> T) async -> DeskRefusal? {
        do throws(DeskRefusal) { _ = try await body(); return nil } catch { return error }
    }

    @Test func whatIsPutBack() async throws {
        let (a, b, series) = try (content("A"), content("B"), content("S", rule: "FREQ=DAILY;COUNT=9"))
        let shorter = try content("S", rule: "FREQ=DAILY;COUNT=3")
        var undo = try await desk.undo(of: try await made([.add(EventID("n")!, a)], key: "1"))
        #expect(undo.change.steps == [.remove(target("n", "v2"), old: a)] && undo.change.scope == nil && undo.change.sideEffects.isEmpty)

        undo = try await desk.undo(of: try await made([.replace(target("e", "v1"), old: a, new: b)], .thisOne, key: "2"))
        #expect(undo.change.steps == [.replace(target("e", "v2"), old: b, new: a)] && undo.change.scope == .thisOne)

        let number = try await made([.remove(target("e", "v1"), old: a)], versions: [nil], key: "3")
        undo = try await desk.undo(of: number)
        guard case .add(let id, a)? = undo.change.steps.first else { Issue.record("\(undo)"); return }
        #expect(id != EventID("e") && undo.change.sideEffects == [.comesBackAsNew])
        #expect(try await desk.undo(of: number) == undo)

        let invitation = PlannedChange.Invitation(time: a.time, repeats: nil, title: "A", place: "", organizer: nil)
        undo = try await desk.undo(of: try await made([.answer(target("i", "v1"), invitation, old: .none, new: .accepted)], key: "answer"))
        #expect(undo.change.steps == [.answer(target("i", "v2"), invitation, old: .accepted, new: .none)])
        // The organizer hears of it, also one without an address.
        #expect(undo.change.undoNeedsApproval && undo.change.people.isEmpty && undo.change.sideEffects.isEmpty)

        // The later dates come back before the new event goes.
        undo = try await desk.undo(of: try await made([.replace(target("s", "v1"), old: series, new: shorter), .add(EventID("n")!, series)], .thisAndLater, versions: ["v2", "v3"], key: "4"))
        #expect(undo.change.steps == [.replace(target("s", "v2"), old: shorter, new: series), .remove(target("n", "v3"), old: series)])
        #expect(undo.change.scope == .all && undo.change.sideEffects == [.datesChangedAlone])
        #expect(ChangeSummary(undo.change).sections.map(\.title) == ["Change all dates of this event", "Remove all dates of this event"])
    }

    @Test func whatCanNotBePutBack() async throws {
        let (a, b) = try (content("A"), content("B")), replace = PlannedChange.Step.replace(target("e", "v1"), old: a, new: b)
        #expect(await problem { () async throws(UndoProblem) in try await desk.undo(of: 77) } == .notFound)
        for (key, step, outcome, versions, expected) in [
            ("1", replace, ChangeOutcome.notDone, [nil], UndoProblem.notDone), ("2", replace, nil, [], .notDone), ("3", replace, .unknown, [nil], .notCertain),
            ("4", replace, .done, [nil], .notCertain), ("5", .remove(target("e", "v1"), old: a), .unknown, [nil], .notCertain),
        ] as [(String, PlannedChange.Step, ChangeOutcome?, [String?], UndoProblem)] {
            let number = try await made([step], nil, outcome, versions: versions, key: key)
            #expect(await problem { () async throws(UndoProblem) in try await desk.undo(of: number) } == expected, "\(key)")
        }
        // Of two steps, the certain one can be undone, and the owner is told.
        let half = try await desk.undo(of: try await made([replace, .add(EventID("n")!, a)], .thisAndLater, .unknown, versions: ["v2", nil], key: "6"))
        #expect(half.change.steps.count == 1 && half.change.sideEffects == [.datesChangedAlone, .restUnknown])
        #expect(ChangeSummary(half.change).warnings.contains { $0.contains("nobody knows") })
        // There were too many newer ones, so the ledger dropped the earlier version.
        let last = try #require(try await ledger.status().changes.last)
        let old = ChangeLedger.Record(
            id: last.id, agent: last.agent, calendar: calendar, scope: nil, hash: last.hash, operation: last.operation, wall: last.wall, outcome: .done, undoes: nil,
            steps: nil, versions: [EventVersion("v2")])
        #expect(await problem { () async throws(UndoProblem) in try PlannedUndo(old) } == .tooOld)
    }

    /// The owner needs no role, isn't limited and isn't stopped. It works once.
    @Test func withoutGuests() async throws {
        let number = try await made([.replace(target("e", "v1"), old: try content("A"), new: try content("B"))])
        try await ledger.stop()
        let submission = ChangeSubmission(undoing: try await desk.undo(of: number), calendar: facts)
        let (id, status) = try await desk.submit(submission)
        #expect(status == .ready)
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.status(of: id, for: "helper") } == .notFound)
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.cancel(id, by: "helper") } == .notFound)
        #expect(try await desk.make(id, through: Writer()).ending == .done)
        let last = try #require(try await ledger.status().changes.last)
        #expect(last.agent == nil && last.undoes == number && last.outcome == .done)
        #expect(log.records.withLock { $0.map { "\($0.who) \($0.action) \($0.result)" } } == ["owner undo allowed", "owner write allowed", "owner write done"])
        #expect(try await desk.submit(submission).status == .ended(.done))
        // The undoing can be undone in turn.
        #expect(try await desk.undo(of: last.id).change.steps == [.replace(target("e", "v9"), old: try content("A"), new: try content("B"))])
        // Only in a calendar that the owner can write in.
        let other = ChangeSubmission(undoing: try await desk.undo(of: last.id), calendar: CalendarFacts(name: facts.name, isShared: false, isWritable: false))
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.submit(other) } == .role(.calendarNotWritable))
    }

    /// Others hear of it, so it waits for the approval of exactly this.
    @Test func withGuests() async throws {
        let (a, guests, series) = try (content("A"), content("A", guests: ["kim@example.com"]), content("S", rule: "FREQ=DAILY"))
        for (key, step, scope) in [
            ("1", .add(EventID("n")!, guests), nil), ("2", .replace(target("e", "v1"), old: guests, new: a), nil), ("3", .replace(target("e", "v1"), old: a, new: guests), nil),
            ("4", .remove(target("e", "v1"), old: guests), nil),
            // Its dates may have guests that the ledger doesn't know.
            ("5", .replace(target("e", "v1"), old: series, new: series), .all), ("6", .remove(target("e", "v1"), old: series), .all),
        ] as [(String, PlannedChange.Step, ChangeScope?)] {
            let undo = try await desk.undo(of: try await made([step], scope, key: key))
            let (id, status) = try await desk.submit(ChangeSubmission(undoing: undo, calendar: facts))
            #expect(status == .waitingForApproval, "\(key)")
            #expect(await refusal { () async throws(DeskRefusal) in try await desk.make(id, through: Writer()) } == .notApproved)
            #expect(desk.items().contains { $0.id == id && $0.agent == nil && $0.change == undo.change })
            try await desk.approve(OwnerProof(id: id, hash: undo.change.hash))
            #expect(try await desk.make(id, through: Writer()).ending == .done)
        }
    }
}
