import AuditLog
import CalendarCore
import Policy
import Synchronization
import Testing

@testable import Changes

private let calendar = CalendarID("alex@example.com")!
private let start = 1_811_900_000

private func time(_ day: Int = 1) -> EventTime {
    let from = ZonedTime(Instant(secondsSince1970: start + day * 86_400), in: .utc)!, to = ZonedTime(Instant(secondsSince1970: start + day * 86_400 + 3600), in: .utc)!
    return .timed(start: from, end: to)!
}

private func event(_ id: String = "e", version: String = "v1", title: String = "Gym", rule: String? = nil, repetition: Event.Repetition? = nil, guests: [String] = [],
                   status: Event.Status = .confirmed) throws -> Event {
    Event(
        id: EventID(id)!, calendar: calendar, version: EventVersion(version)!, time: time(),
        repetition: try repetition ?? rule.map { .series(try Repeats(lines: ["RRULE:" + $0], for: time())) } ?? .none, status: status, organizer: .owner, title: title,
        guests: LimitedList(guests.map { Guest(person: Person(name: nil, address: $0)) }, limit: 10))
}

private func adding(_ title: String = "New", guests: [String] = []) throws -> PlannedChange {
    .adding(try EventContent(time: time(), title: title, guests: guests.map { .init(address: EmailAddress($0)!) }), as: EventID("new")!, to: calendar)
}

private func removing(_ event: Event) throws -> PlannedChange {
    try .removing(ChangedEvent(date: EventDate(event: event, time: event.time, key: nil)), scope: nil)
}

private func words(_ text: String) -> SIMD8<UInt32> { SHA256.digest(Array(text.utf8)) }

/// Does what it is told instead of asking a provider.
private final class Writer: CalendarWriter {
    let made = Mutex<[[PlannedChange.Step]]>([])
    let result: WriteResult
    let before: @Sendable () async -> Void

    init(_ result: WriteResult = WriteResult(.done, versions: [EventVersion("v2")]), before: @escaping @Sendable () async -> Void = {}) {
        self.result = result
        self.before = before
    }

    nonisolated(nonsending) func make(_ change: borrowing ApprovedChange) async -> WriteResult {
        await before()
        guard change.mayChange else { return WriteResult(.notDone, problem: .heldBack) }
        guard let steps = change.take(), change.take() == nil else { return WriteResult(.unknown) }
        made.withLock { $0.append(steps) }
        return result
    }
    var count: Int { made.withLock { $0.count } }
}

@Suite(.timeLimit(.minutes(1))) struct ChangeDeskTests {
    private final class World: Sendable {
        let role: Mutex<Role?>
        let records = Mutex<[AuditRecord]>([])
        let logFails = Atomic(false)
        init(_ role: Role) { self.role = Mutex(role) }

        func setRole(_ role: Role?) { self.role.withLock { $0 = role } }
        var results: [String] { records.withLock { $0.map { "\($0.action.rawValue) \($0.result)" } } }
    }

    private let folder: TestFolder
    private let clock = TestClock()
    private let ledger: ChangeLedger
    private let world: World
    private let desk: ChangeDesk

    init() async throws {
        folder = try TestFolder()
        ledger = ChangeLedger(folder: folder.path, calls: FailingCalls(), clock: clock.clock)
        try await ledger.create()
        try await ledger.open()
        let world = World(try Self.role([.read, .propose, .edit, .invite]))
        self.world = world
        desk = ChangeDesk(
            ledger: ledger, settings: .init(), clock: clock.clock,
            write: { (record) async throws(AuditLogError) in
                if world.logFails.load(ordering: .sequentiallyConsistent) { throw .tooLong(limit: 0) }
                world.records.withLock { $0.append(record) }
            },
            authorize: { submitter in
                guard submitter.tokenID == "key" else { return nil }
                return world.role.withLock { $0 }.map { ChangeAuthority(role: $0, known: KnownPeople()) }
            })
    }

    private static func role(_ actions: Set<Action>, perHour: Int = 20) throws -> Role {
        try Role(name: "r", actions: actions, calendars: .any, daysBack: 10, daysAhead: 30, changesPerHour: perHour)
    }

    private func submission(_ change: PlannedChange, _ key: String, proposal: Bool = false, agent: String = "helper", same: String? = nil, token: String = "key") -> ChangeSubmission {
        ChangeSubmission(
            submitter: Submitter(agent: agent, tokenID: token), change: change, calendar: CalendarFacts(name: try! CalendarName("home"), isShared: false, isWritable: true),
            asProposal: proposal, operation: ChangeOperation(id: words(agent + key), content: words(same ?? key)))
    }

    private func refusal<T>(_ body: () async throws(DeskRefusal) -> T) async -> DeskRefusal? {
        do throws(DeskRefusal) { _ = try await body(); return nil } catch { return error }
    }

    private func status(_ id: ChangeID) async -> ChangeDesk.Status? { try? await desk.status(of: id, for: "helper") }

    // MARK: Approval

    @Test func withoutApproval() async throws {
        let writer = Writer(), change = try adding()
        let (id, status) = try await desk.submit(submission(change, "1"))
        #expect(status == .ready)
        let report = try await desk.make(id, through: writer)
        #expect(report == .init(ending: .done, isRecorded: true))
        #expect(await self.status(id) == .ended(.done))
        #expect(writer.made.withLock { $0 } == [change.steps])
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.make(id, through: writer) } == .alreadyUsed)
        #expect(world.results == ["add allowed", "write allowed", "write done"])
        #expect(try await ledger.status().changes.map(\.outcome) == [.done])
        #expect(try await ledger.status().changes.first?.versions == [EventVersion("v2")])
    }

    @Test func withApproval() async throws {
        let writer = Writer()
        // Guests, a proposal, and a role that may only propose.
        for (key, change, proposal) in try [("1", adding(guests: ["kim@example.com"]), false), ("2", removing(event(guests: ["kim@example.com"])), false), ("3", adding(), true)] {
            let (id, status) = try await desk.submit(submission(change, key, proposal: proposal))
            #expect(status == .waitingForApproval)
            #expect(await refusal { () async throws(DeskRefusal) in try await desk.make(id, through: writer) } == .notApproved)
            #expect(desk.items().map(\.id) == [id] && desk.items().first?.change == change)
            try await desk.approve(OwnerProof(id: id, hash: change.hash))
            #expect(await self.status(id) == .ready)
            // It works once.
            #expect(await refusal { () async throws(DeskRefusal) in try await desk.approve(OwnerProof(id: id, hash: change.hash)) } == .alreadyUsed)
            #expect(try await desk.make(id, through: writer).ending == .done)
            #expect(await refusal { () async throws(DeskRefusal) in try await desk.make(id, through: writer) } == .alreadyUsed)
            #expect(await refusal { () async throws(DeskRefusal) in try await desk.approve(OwnerProof(id: id, hash: change.hash)) } == .alreadyUsed)
        }
        #expect(writer.count == 3)
        #expect(world.records.withLock { $0.filter { $0.action == .approve }.map(\.who) } == [.owner, .owner, .owner])
    }

    /// Anything else than what the owner saw isn't approved.
    @Test func anyDifferenceEndsTheApproval() async throws {
        let change = try removing(event(guests: ["kim@example.com"]))
        let (id, _) = try await desk.submit(submission(change, "1"))
        for other in try [
            removing(event(version: "v2", guests: ["kim@example.com"])), removing(event(title: "Gyn", guests: ["kim@example.com"])),
            removing(event("f", guests: ["kim@example.com"])), removing(event(guests: ["kin@example.com"])),
        ] {
            #expect(await refusal { () async throws(DeskRefusal) in try await desk.approve(OwnerProof(id: id, hash: other.hash)) } == .otherChange)
        }
        #expect(await status(id) == .waitingForApproval)
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.approve(OwnerProof(id: ChangeID("x"), hash: change.hash)) } == .notFound)
        // The event was changed after the approval: the provider says so, and that was the only attempt.
        try await desk.approve(OwnerProof(id: id, hash: change.hash))
        let result = try await desk.make(id, through: Writer(WriteResult(.notDone, problem: .changedMeanwhile)))
        #expect(result.ending == .notDone(.changedMeanwhile))
        #expect(await status(id) == .ended(.notDone(.changedMeanwhile)))
        #expect(world.results.last == "write failed(changedMeanwhile)")
    }

    @Test func approvalsExpire() async throws {
        let writer = Writer(), change = try adding(guests: ["kim@example.com"])
        let (late, _) = try await desk.submit(submission(change, "1"))
        clock.pass(minutes: 24 * 60)
        #expect(await status(late) == .ended(.expired) && desk.items().isEmpty)
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.approve(OwnerProof(id: late, hash: change.hash)) } == .expired)
        // Another date on the computer's clock helps nothing.
        clock.setDate(byHours: -48)
        #expect(await status(late) == .ended(.expired))
        clock.setDate(byHours: 48)
        let (id, _) = try await desk.submit(submission(change, "2"))
        try await desk.approve(OwnerProof(id: id, hash: change.hash))
        clock.pass(minutes: 15)
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.make(id, through: writer) } == .expired)
        #expect(writer.count == 0 && world.results.contains("expire done"))
        #expect(await status(id) == .ended(.expired))
    }

    // MARK: Checked again at the end

    @Test func theRoleIsCheckedAgain() async throws {
        let writer = Writer()
        for (role, expected) in try [
            (nil, .notAuthorized), (Self.role([.read]), .role(.actionNotGranted(.edit))), (Self.role([.edit], perHour: 0), .ledger(.overLimit(.changesPerHour))),
        ] as [(Role?, DeskRefusal)] {
            world.setRole(try Self.role([.read, .edit]))
            let (id, _) = try await desk.submit(submission(try adding(), "\(expected)"))
            world.setRole(role)
            #expect(await refusal { () async throws(DeskRefusal) in try await desk.make(id, through: writer) } == expected)
            #expect(await status(id) == .ended(.refused(expected)))
        }
        // The key is revoked in the last moment, after the permit.
        world.setRole(try Self.role([.read, .edit]))
        let (id, _) = try await desk.submit(submission(try adding(), "last")), world = world
        let held = try await desk.make(id, through: Writer { world.setRole(nil) })
        #expect(held.ending == .notDone(.heldBack) && writer.count == 0)
    }

    @Test func theStopSwitch() async throws {
        let ledger = ledger, writer = Writer { try? await ledger.stop() }
        let (id, _) = try await desk.submit(submission(try adding(), "1")), (second, _) = try await desk.submit(submission(try adding(), "2"))
        #expect(try await desk.make(id, through: writer).ending == .notDone(.heldBack))
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.make(second, through: writer) } == .ledger(.stopped))
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.submit(submission(try! adding(), "3")) } == .ledger(.stopped))
        #expect(writer.count == 0)
    }

    @Test func withoutARecordNothingGoesOn() async throws {
        let change = try adding(guests: ["kim@example.com"]), writer = Writer()
        let (id, _) = try await desk.submit(submission(change, "1"))
        world.logFails.store(true, ordering: .sequentiallyConsistent)
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.submit(submission(change, "2")) } == .notRecorded(.tooLong(limit: 0)))
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.approve(OwnerProof(id: id, hash: change.hash)) } == .notRecorded(.tooLong(limit: 0)))
        #expect(await status(id) == .waitingForApproval && desk.items().count == 1)
        world.logFails.store(false, ordering: .sequentiallyConsistent)
        try await desk.approve(OwnerProof(id: id, hash: change.hash))
        world.logFails.store(true, ordering: .sequentiallyConsistent)
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.make(id, through: writer) } == .notRecorded(.tooLong(limit: 0)))
        #expect(writer.count == 0)
        #expect(try await ledger.status().changes.isEmpty)
    }

    // MARK: Taking back

    @Test func takingBack() async throws {
        let desk = desk, writer = Writer(), change = try adding(guests: ["kim@example.com"])
        let (id, _) = try await desk.submit(submission(change, "1"))
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.cancel(id, by: "other") } == .notFound)
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.status(of: id, for: "other") } == .notFound)
        #expect(try await desk.cancel(id, by: "helper") == .removed)
        #expect(await status(id) == .ended(.cancelled))
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.approve(OwnerProof(id: id, hash: change.hash)) } == .alreadyUsed)
        // While it is being made.
        let (second, _) = try await desk.submit(submission(try adding(), "2"))
        let report = try await desk.make(second, through: Writer { _ = try? await desk.reject(second) })
        #expect(report.ending == .notDone(.heldBack))
        #expect(await status(second) == .ended(.rejected))
        #expect(writer.count == 0)
    }

    // MARK: The same command, and limits

    @Test func theSameCommand() async throws {
        let change = try adding(guests: ["kim@example.com"])
        let first = try await desk.submit(submission(change, "1")), again = try await desk.submit(submission(change, "1"))
        #expect(first.id == again.id && desk.items().count == 1)
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.submit(submission(change, "1", same: "x")) } == .keyReused)
        // What the owner turned down isn't asked again.
        _ = try await desk.reject(first.id)
        let third = try await desk.submit(submission(change, "1"))
        #expect(third.id == first.id && third.status == .ended(.rejected))

        let (done, _) = try await desk.submit(submission(try adding(), "2"))
        _ = try await desk.make(done, through: Writer(WriteResult(.unknown)))
        let repeated = try await desk.submit(submission(try adding(), "2"))
        #expect(repeated.id == done && repeated.status == .ended(.unknown))
        // Certainly not done, so it may be tried again.
        let (failed, _) = try await desk.submit(submission(try adding(), "3"))
        _ = try await desk.make(failed, through: Writer(WriteResult(.notDone, problem: .source(.unavailable))))
        let retried = try await desk.submit(submission(try adding(), "3"))
        #expect(retried.id == failed && retried.status == .ready)
        // After a restart the ledger still knows.
        let other = ChangeDesk(ledger: ledger, settings: .init(), clock: clock.clock, write: { _ in }, authorize: { [world] _ in
            world.role.withLock { $0 }.map { ChangeAuthority(role: $0, known: KnownPeople()) }
        })
        #expect(await refusal { () async throws(DeskRefusal) in try await other.submit(submission(try! adding(), "2")) } == .ledger(.repeated(.unknown, change: 1)))
        #expect(try await other.status(of: done, for: "helper") == .ended(.unknown))
        #expect(await refusal { () async throws(DeskRefusal) in try await other.status(of: done, for: "other") } == .notFound)
        #expect(try await other.earlier(ChangeOperation(id: words("helper2"), content: words("2"))) == .ended(.unknown))
        #expect(await refusal { () async throws(DeskRefusal) in try await other.earlier(ChangeOperation(id: words("helper2"), content: words("x"))) } == .keyReused)
        #expect(try await other.earlier(ChangeOperation(id: words("helper3"), content: words("3"))) == nil)
    }

    @Test func manyAtOnce() async throws {
        let desk = desk, change = try adding(guests: ["kim@example.com"])
        let submissions = (0..<30).map { submission(change, "\($0 % 15)") }
        await withTaskGroup(of: Void.self) { group in
            for submission in submissions { group.addTask { _ = try? await desk.submit(submission) } }
        }
        #expect(desk.items().count == 10 && Set(desk.items().map(\.id)).count == 10)
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.submit(submission(change, "x")) } == .tooManyWaiting)
        // Another agent has places of its own.
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.submit(submission(change, "x", agent: "other")) } == nil)
    }

    // MARK: More than one date

    /// Dates that were changed by themselves can have guests that the series doesn't.
    @Test func guestsOfSingleDates() async throws {
        let series = try event(rule: "FREQ=WEEKLY;COUNT=3"), key = OccurrenceKey(time(8))
        let own = try event("e_2", repetition: .changedDate(of: series.id, key), guests: ["kim@example.com"])
        // A server may tell the guests of a cancelled one too.
        let cancelled = try event("e_3", repetition: .changedDate(of: series.id, key), guests: ["robin@example.com"], status: .cancelled)
        for (dates, expected) in [([], .ready), ([own], .waitingForApproval), ([own, cancelled], .waitingForApproval), ([cancelled], .waitingForApproval)] as [([Event], ChangeDesk.Status)] {
            let changed = ChangedEvent(date: EventDate(event: series, time: series.time, key: OccurrenceKey(series.time)), changedDates: dates)
            var edits = EventEdits()
            edits.title = "Run"
            for (index, change) in try [PlannedChange.removing(changed, scope: .all), .changing(changed, edits, scope: .all, newID: EventID("n")!)].enumerated() {
                #expect(try await desk.submit(submission(change, "\(dates.map(\.id.value)) \(index)")).status == expected)
                #expect(change.people.count == dates.count)
            }
        }
    }

    /// Also if it is only proposed.
    @Test func guestsOfCancelledDatesNeedInvite() async throws {
        let series = try event(rule: "FREQ=WEEKLY;COUNT=3")
        let cancelled = try event("e_3", repetition: .changedDate(of: series.id, OccurrenceKey(time(8))), guests: ["robin@example.com"], status: .cancelled)
        let change = try PlannedChange.removing(
            ChangedEvent(date: EventDate(event: series, time: series.time, key: OccurrenceKey(series.time)), changedDates: [cancelled]), scope: .all)
        world.setRole(try Self.role([.read, .propose, .edit]))
        for asProposal in [true, false] {
            #expect(await refusal { () async throws(DeskRefusal) in try await desk.submit(submission(change, "c", proposal: asProposal)) } == .role(.hasGuests))
        }
    }

    @Test func whatNoRoleAllows() async throws {
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.submit(submission(PlannedChange(testing: calendar, nil, []), "1")) } == .role(.notFound))
        #expect(await refusal { () async throws(DeskRefusal) in try await desk.submit(submission(try! adding(), "2", token: "old")) } == .notAuthorized)
        #expect(world.results == ["add refused(notFound)", "add refused(noRole)"] && desk.items().isEmpty)
    }
}
