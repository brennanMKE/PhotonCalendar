import AuditLog
import CalendarCore
import Foundation
import Synchronization
import Testing

@testable import Changes

private let calendar = CalendarID("alex@example.com")!
private let zone = Zone("Europe/Berlin")!

private func content(_ title: String = "Gym", guests: Int = 0, repeats: String? = nil, notes: String = "") throws -> EventContent {
    let start = ZonedTime(CivilTime(date: CivilDate(year: 2027, month: 6, day: 1)!, hour: 9, minute: 0)!, in: zone)
    let time = EventTime.timed(start: start, end: ZonedTime(Instant(secondsSince1970: start.instant.secondsSince1970 + 3600), in: zone)!)!
    return try EventContent(
        time: time, repeats: try repeats.map { try Repeats(lines: $0.split(separator: "\n").map(String.init), for: time) }, title: title, notes: notes,
        guests: (0..<guests).map { .init(address: EmailAddress("guest\($0)@example.com")!, isOptional: $0 % 2 == 1) })
}

private func hash(_ number: Int) -> SIMD8<UInt32> { SHA256.digest(Array("\(number)".utf8)) }

private func request(_ number: Int, _ agent: String? = "helper", perHour: Int = 20, guests: Int = 0, perDay: Int = 20, same: Int? = nil, notes: String = "") throws -> PermitRequest {
    PermitRequest(
        agent: agent.map { .init(name: $0, changesPerHour: perHour, guestsPerDay: perDay) },
        change: .adding(try content("Event \(number)", guests: guests, notes: notes), as: EventID("new\(number)")!, to: calendar),
        operation: ChangeOperation(id: hash(number), content: hash(same ?? number)))
}

@Suite(.timeLimit(.minutes(1))) struct ChangeLedgerTests {
    private let folder: TestFolder
    private let clock = TestClock()
    private let calls = FailingCalls()

    init() throws { folder = try TestFolder() }

    private func ledger() -> ChangeLedger { ChangeLedger(folder: folder.path, calls: calls, clock: clock.clock) }

    private func opened() async throws -> ChangeLedger {
        let ledger = ledger()
        try await ledger.create()
        try await ledger.open()
        return ledger
    }

    private func refusal(_ ledger: ChangeLedger, _ request: PermitRequest) async -> ChangeRefusal? {
        do throws(ChangeRefusal) { _ = try await ledger.permit(for: request); return nil } catch { return error }
    }

    /// Makes a change that works.
    private func change(_ ledger: ChangeLedger, _ request: PermitRequest, _ outcome: ChangeOutcome = .done) async throws {
        let permit = try await ledger.permit(for: request)
        try await permit.finish(outcome, versions: [EventVersion("v2")])
    }

    // MARK: Limits

    @Test func limitsHoldAcrossRestartsAndAnotherDate() async throws {
        var ledger = try await opened()
        for number in 1...3 { try await change(ledger, try request(number, perHour: 3)) }
        #expect(await refusal(ledger, try request(4, perHour: 3)) == .overLimit(.changesPerHour))
        // Neither setting the date nor a restart gives anything back.
        clock.setDate(byHours: 48)
        #expect(await refusal(ledger, try request(4, perHour: 3)) == .overLimit(.changesPerHour))
        clock.setDate(byHours: -96)
        clock.restart(offFor: 600)
        ledger = self.ledger()
        try await ledger.open()
        #expect(await refusal(ledger, try request(4, perHour: 3)) == .overLimit(.changesPerHour))
        // Another agent has limits of its own.
        #expect(await refusal(ledger, try request(5, "other", perHour: 3)) == nil)
        clock.pass(minutes: 61)
        #expect(await refusal(ledger, try request(4, perHour: 3)) == nil)
    }

    @Test func guestsInADay() async throws {
        let ledger = try await opened()
        try await change(ledger, try request(1, guests: 12))
        #expect(await refusal(ledger, try request(2, guests: 9)) == .overLimit(.guestsPerDay))
        // An event without guests is no matter of this limit.
        #expect(await refusal(ledger, try request(3)) == nil)
        try await change(ledger, try request(4, guests: 8), .notDone)
        clock.pass(minutes: 23 * 60)
        // Also what wasn't done counts.
        #expect(await refusal(ledger, try request(5, guests: 1)) == .overLimit(.guestsPerDay))
        clock.pass(minutes: 61)
        #expect(await refusal(ledger, try request(5, guests: 20)) == nil)
        // All agents together.
        for number in 10..<12 { try await change(ledger, try request(number, "agent\(number)", guests: 40, perDay: 100)) }
        #expect(await refusal(ledger, try request(12, "agent12", guests: 1, perDay: 100)) == .overLimit(.allAgents))
    }

    @Test func theOwnerIsNotLimited() async throws {
        let ledger = try await opened()
        try await ledger.stop()
        #expect(await refusal(ledger, try request(1)) == .stopped)
        try await change(ledger, try request(2, nil))
        // What the owner undoes doesn't use up what agents may do.
        try await ledger.resume()
        #expect(await refusal(ledger, try request(3, perHour: 1)) == nil)
    }

    // MARK: The stop switch

    @Test func stopping() async throws {
        let ledger = try await opened(), other = self.ledger()
        try await other.open()
        let open = try await ledger.permit(for: try request(1))
        let may = open.mayChange
        #expect(may)
        // Also if it can't be written.
        calls.setFull(true)
        await #expect(throws: LedgerError.self) { try await ledger.stop() }
        let mayStill = open.mayChange
        #expect(!mayStill && !ledger.allowsChanges)
        #expect(await refusal(ledger, try request(2)) != nil)
        calls.setFull(false)
        #expect(await refusal(ledger, try request(2)) == .stopped)
        #expect(try await ledger.status().stop == .owner)
        // Another process sees it with its next change, and so after a restart.
        #expect(await refusal(other, try request(3)) == .stopped)
        #expect(!other.allowsChanges)
        try await other.resume()
        #expect(await refusal(ledger, try request(4)) == nil)
        let mayAgain = open.mayChange
        #expect(ledger.allowsChanges && mayAgain)
    }

    @Test func tooManyRequestsOverALimitStopEverything() async throws {
        let ledger = try await opened()
        for number in 0..<9 { #expect(await refusal(ledger, try request(number, perHour: 0)) == .overLimit(.changesPerHour)) }
        #expect(ledger.allowsChanges)
        #expect(await refusal(ledger, try request(9, perHour: 0)) == .overLimit(.changesPerHour))
        #expect(await refusal(ledger, try request(10, "other")) == .stopped)
        #expect(try await ledger.status().stop == .limits)
        try await ledger.resume()
        #expect(await refusal(ledger, try request(11, perHour: 0)) == .overLimit(.changesPerHour))
        #expect(ledger.allowsChanges)
    }

    // MARK: The same command again

    @Test func theSameCommand() async throws {
        let ledger = try await opened()
        try await change(ledger, try request(1))
        #expect(await refusal(ledger, try request(1)) == .repeated(.done, change: 1))
        #expect(await refusal(ledger, try request(1, same: 9)) == .keyReused)
        try await change(ledger, try request(2), .notDone)
        #expect(await refusal(ledger, try request(2, same: 9)) == .keyReused)
        let open = try await ledger.permit(for: try request(2)), id = open.id
        #expect(await refusal(ledger, try request(2)) == .repeated(nil, change: id))
        // The program ends without a result.
        let next = self.ledger()
        try await next.open()
        #expect(await refusal(next, try request(2)) == .repeated(.unknown, change: id))
        // If it was only another process, the result is still written down.
        try await open.finish(.done, versions: [nil])
        #expect(await refusal(next, try request(2)) == .repeated(.done, change: id))
        clock.pass(minutes: 7 * 24 * 60 + 1)
        #expect(await refusal(next, try request(2)) == nil)
    }

    // MARK: The file

    /// The earlier version is on the disk before there is a permit.
    @Test func theEarlierVersionIsWrittenFirst() async throws {
        let ledger = try await opened()
        let old = try content("Old", guests: 2, repeats: "RRULE:FREQ=WEEKLY;COUNT=5\nEXDATE:20270608T070000Z", notes: "\u{202E}\"\\\n")
        let target = PlannedChange.Target(event: EventID("e")!, version: EventVersion("\"v1\"")!, date: .instant(Instant(secondsSince1970: 1_811_900_000)))
        let day = CivilDate(year: 2027, month: 6, day: 1)!
        let whole = try EventContent(time: .allDay(start: day, end: day.adding(days: 2)!)!, title: "", visibility: .onlyOwner, isBusy: false)
        let base = Event(id: target.event, calendar: calendar, version: target.version, time: old.time, organizer: .owner, title: "x")
        var change = try PlannedChange.removing(ChangedEvent(date: EventDate(event: base, time: base.time, key: nil)), scope: nil)
        let steps: [PlannedChange.Step] = [.replace(target, old: old, new: whole), .remove(target, old: whole), .add(EventID("n")!, old)]
            + [Guest.Answer.none, .accepted, .tentative, .declined].flatMap { answer in
                [old.repeats, nil].map { repeats in
                    .answer(target, .init(time: old.time, repeats: repeats, title: "T\"\n", place: "", organizer: repeats.flatMap { _ in EmailAddress("kim@example.com") }), old: answer, new: .none)
                }
            }
        change = PlannedChange(testing: calendar, .thisAndLater, steps)
        let permit = try await ledger.permit(for: PermitRequest(agent: nil, change: change, operation: ChangeOperation(id: hash(1), content: hash(2)), undoes: 7)), id = permit.id
        let reader = self.ledger()
        let record = try #require(try await reader.status().changes.first)
        #expect(record.steps == steps && record.outcome == nil && record.undoes == 7 && record.agent == nil && record.hash == change.hash && record.id == id)
        let versions = [EventVersion("v2"), nil, EventVersion("v3")] + steps.dropFirst(3).map { _ in nil }
        try await permit.finish(.done, versions: versions)
        #expect(try await reader.status().changes.first?.versions == versions)
    }

    @Test func aFullDiskStopsChanges() async throws {
        let ledger = try await opened(), before = try folder.read()
        calls.setFull(true)
        #expect(await refusal(ledger, try request(1)) == .ledger(.file(.system(.write, code: 28))))
        #expect(try folder.read() == before)
        calls.setFull(false)
        #expect(await refusal(ledger, try request(1)) == nil)
    }

    @Test func aMissingOrDamagedFileStopsChanges() async throws {
        let ledger = ledger()
        await #expect(throws: LedgerError.missing) { try await ledger.open() }
        #expect(await refusal(ledger, try request(1)) == .ledger(.notOpened))
        try await ledger.create()
        await #expect(throws: LedgerError.alreadyExists) { try await ledger.create() }
        #expect(await refusal(ledger, try request(1)) == .ledger(.notOpened))
        try await ledger.open()
        let empty = try folder.read()
        try await change(ledger, try request(1))
        let good = try folder.read()

        // Any changed byte, and any missing end.
        for index in stride(from: 0, to: good.count, by: 7) {
            var bad = good
            bad[index] ^= 1
            #expect(throws: LedgerDamage.self) { try LedgerBook(bytes: bad) }
            #expect(throws: LedgerDamage.self) { try LedgerBook(bytes: Array(good[..<index])) }
        }
        for bad in [[], Array(good.dropLast(2)), good + [0x0A]] {
            try folder.write(bad)
            #expect(await refusal(ledger, try request(2)) == .ledger(.damaged))
            #expect(try folder.read() == bad)
            await #expect(throws: LedgerError.alreadyExists) { try await ledger.create() }
        }
        // An older copy has counted less.
        try folder.write(empty)
        #expect(await refusal(ledger, try request(2)) == .ledger(.olderCopy))
        try FileManager.default.removeItem(atPath: folder.file)
        #expect(await refusal(ledger, try request(2)) == .ledger(.missing))
        try folder.write(good)
        #expect(await refusal(ledger, try request(2)) == nil)
    }

    /// Large events push out the earlier versions of old ones, never the counts.
    @Test func theFileStaysSmall() async throws {
        try await ledger().create()
        let ledger = ChangeLedger(folder: folder.path, calls: calls, clock: clock.clock, sizeLimit: 60_000)
        try await ledger.open()
        for number in 0..<12 { try await change(ledger, try request(number, notes: String(repeating: "x", count: 10_000))) }
        let changes = try await ledger.status().changes
        #expect(changes.count == 12 && 1...6 ~= changes.count { $0.steps != nil } && changes.last?.steps != nil)
        #expect(try folder.read().count <= 60_000)
        // One that doesn't fit at all isn't made.
        #expect(await refusal(ledger, try request(20, notes: String(repeating: "\u{202E}", count: 5400))) == nil)
        let small = ChangeLedger(folder: folder.path, calls: calls, clock: clock.clock, sizeLimit: 40_000)
        #expect(await refusal(small, try request(21)) == .ledger(.notOpened))
        await #expect(throws: LedgerError.file(.tooLarge(limit: 40_000))) { try await small.open() }
    }

    @Test func onlySoManyCanBeUndone() throws {
        var book = LedgerBook(clock.clock.read())
        for number in 0..<130 {
            let id = book.open(try request(number), wall: 0)
            let isEnded = book.end(id, .done, [nil])
            #expect(isEnded)
        }
        #expect(book.entries.count == 130 && book.undoCount == LedgerBook.undoLimit && book.entries.last?.steps != nil && book.entries[29].steps == nil)
        #expect(try LedgerBook(bytes: book.bytes) == book)
        // One that is still being made keeps its earlier version.
        let id = book.open(try request(200), wall: 0)
        while book.forgetOldest(downTo: 0) {}
        #expect(book.entries.filter { $0.steps != nil }.map(\.id) == [id])
    }

    // MARK: Many at once

    @Test func callsAtTheSameTime() async throws {
        let ledger = try await opened(), other = self.ledger()
        try await other.open()
        let requests = try (0..<40).map { try request($0, perHour: 10) }
        let allowed = await withTaskGroup(of: Bool.self) { group in
            for (index, request) in requests.enumerated() {
                group.addTask { await refusal(index % 2 == 0 ? ledger : other, request) == nil }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(allowed == 10)
    }

    /// Whatever happens in whatever order, no hour of real time has more changes than allowed.
    @Test func randomCourses() async throws {
        var random = SeededGenerator(seed: 23)
        for _ in 0..<6 {
            let folder = try TestFolder(), clock = TestClock()
            func start() async throws -> ChangeLedger {
                let ledger = ChangeLedger(folder: folder.path, calls: FailingCalls(), clock: clock.clock)
                try await ledger.open()
                return ledger
            }
            try await ChangeLedger(folder: folder.path, calls: FailingCalls(), clock: clock.clock).create()
            var ledger = try await start(), minute = 0, made: [Int] = [], number = 0
            for _ in 0..<60 {
                switch Int.random(in: 0..<10, using: &random) {
                case 0..<6:
                    number += 1
                    if let permit = try? await ledger.permit(for: try request(number, perHour: 4)) {
                        made.append(minute)
                        if Bool.random(using: &random) { try await permit.finish(ChangeOutcome.allCases.randomElement(using: &random)!, versions: [nil]) }
                    }
                case 6, 7:
                    let minutes = Int.random(in: 1...40, using: &random)
                    minute += minutes
                    clock.pass(minutes: minutes)
                case 8:
                    let minutes = Int.random(in: 1...90, using: &random)
                    minute += minutes
                    clock.restart(offFor: minutes)
                    ledger = try await start()
                default:
                    clock.setDate(byHours: Int.random(in: -50...50, using: &random))
                    if (try await ledger.status()).stop != nil { try await ledger.resume() }
                }
            }
            #expect(!made.isEmpty)
            for first in made { #expect(made.count { first..<first + 60 ~= $0 } <= 4) }
        }
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    // SplitMix64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
