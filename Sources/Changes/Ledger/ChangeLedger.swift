package import AuditLog
package import CalendarCore
import HTTPCore
import Policy
import Synchronization

/// Tells the same command from another one. The caller makes both hashes.
package struct ChangeOperation: Sendable, Hashable {
    /// The same for the same agent and key.
    package let id: SIMD8<UInt32>
    /// The same if the command also asks for the same.
    package let content: SIMD8<UInt32>

    package init(id: SIMD8<UInt32>, content: SIMD8<UInt32>) {
        self.id = id
        self.content = content
    }
}

/// How a change ended.
package enum ChangeOutcome: String, Sendable, Hashable, CaseIterable {
    case done
    /// It is certain that nothing changed. **It still counts.**
    case notDone
    /// Some of it may have been done.
    case unknown
}

package enum StopReason: String, Sendable, Hashable, CaseIterable {
    case owner
    /// Agents ran into limits again and again.
    case limits
}

/// Why a change isn't made. It must not wait for a better moment: over a limit means refused.
package enum ChangeRefusal: Error, Sendable, Hashable {
    package enum Limit: Sendable, Hashable { case changesPerHour, guestsPerDay, allAgents }

    case stopped
    case overLimit(Limit)
    /// The same command was carried out already, or may have been. `nil` if it is still being done.
    case repeated(ChangeOutcome?, change: Int)
    /// The same key came with another change before.
    case keyReused
    case ledger(LedgerError)
}

/// Why the ledger can't be used. Nothing may be changed then.
package enum LedgerError: Error, Sendable, Hashable, CustomStringConvertible {
    /// There is no ledger. Somebody may have deleted it, so it is never made again by itself.
    case missing
    case alreadyExists
    case damaged
    /// It is older than what this process wrote.
    case olderCopy
    /// ``ChangeLedger/open()`` wasn't called, or failed.
    case notOpened
    /// The change isn't open.
    case notOpen
    case file(PrivateFileError)

    package var description: String {
        switch self {
        case .missing: "there is no ledger of changes"
        case .alreadyExists: "there is a ledger already"
        case .damaged: "the ledger of changes is damaged"
        case .olderCopy: "the ledger of changes was replaced by an older copy"
        case .notOpened: "the ledger of changes couldn't be opened"
        case .notOpen: "the ledger doesn't know this change"
        case .file(let problem): "the ledger of changes can't be used: \(problem)"
        }
    }
}

/// One exact change that somebody wants to make now.
struct PermitRequest: Sendable {
    /// From the agent's role, as it is now.
    struct Agent: Sendable {
        let name: String
        let changesPerHour: Int
        let guestsPerDay: Int
    }

    /// Nil for the owner, who isn't limited.
    let agent: Agent?
    let change: PlannedChange
    let operation: ChangeOperation
    var undoes: Int?
}

/// Writes down each change with the earlier version before it is made, counts, and can stop all changes.
///
/// Every step reads the file and replaces it as a whole, so there is nothing in memory that could differ from it. All
/// calls wait for the disk. docs/CHANGE-LEDGER.md has the reasons.
package final class ChangeLedger: Sendable {
    package static let name = "changes"
    /// Most bytes. If it gets too long, the oldest earlier versions go first.
    static let sizeLimit = 8 * 1024 * 1024

    private let sizeLimit: Int
    private let file: PrivateFile
    private let clock: LedgerClock
    private struct Signals {
        /// What the file said last.
        var isStopped = false
        /// Calls to stop, and how many of them are on the disk. They hold at once.
        var stopRequests = 0, stopsWritten = 0
        /// Nothing may be changed before ``open()`` worked.
        var isReady = false
        var revision = 0

        var isStopRequested: Bool { stopRequests > stopsWritten }
    }
    private let signals = Mutex(Signals())
    /// Held only on threads for blocking work.
    private let turn = Mutex(())

    /// - Parameter folder: must exist, belong to this user and be closed to all others.
    package convenience init(folder: String) { self.init(folder: folder, calls: SystemFileCalls(), clock: .system) }

    init(folder: String, calls: any FileCalls, clock: LedgerClock, sizeLimit: Int = sizeLimit) {
        self.sizeLimit = sizeLimit
        file = PrivateFile(folder: folder, name: Self.name, limit: sizeLimit, calls: calls)
        self.clock = clock
    }

    /// Makes an empty ledger. **Only for a command of the owner,** because an empty ledger has counted nothing. It throws if
    /// there is one, even a damaged one.
    package func create() async throws(LedgerError) {
        try await blocking { [file, clock] () throws(LedgerError) in
            let result: Result<Void, LedgerError>
            do throws(PrivateFileError) {
                result = try file.change { old throws(LedgerError) in
                    guard old == nil else { throw .alreadyExists }
                    return LedgerBook(clock.read()).bytes
                }
            } catch { throw .file(error) }
            try result.get()
        }
    }

    /// Before the first change, once in each run. Changes that were open when the last run ended are unknown from now on.
    package func open() async throws(LedgerError) {
        try await update { $0.endOpen() }
        signals.withLock { $0.isReady = true }
    }

    // MARK: Changes

    /// Counts the change and writes it down with the earlier version. Only then may it be made.
    ///
    /// A request over a limit counts towards the stop switch.
    func permit(for request: PermitRequest) async throws(ChangeRefusal) -> ChangePermit {
        guard isReady else { throw .ledger(.notOpened) }
        let clock = clock
        let result: Result<Int, ChangeRefusal>
        do throws(LedgerError) {
            result = try await update { book in
                if let refusal = book.refusal(of: request) {
                    if case .overLimit = refusal { book.hit() }
                    return .failure(refusal)
                }
                return .success(book.open(request, wall: Int(clock.read().wall)))
            }
        } catch { throw .ledger(error) }
        return ChangePermit(id: try result.get(), isAgents: request.agent != nil, ledger: self)
    }

    /// Whether ``permit(for:)`` would refuse it now, so that the owner isn't asked about a change that can't be made. A
    /// request over a limit counts towards the stop switch here too.
    func refusal(of request: PermitRequest) async -> ChangeRefusal? {
        guard isReady else { return .ledger(.notOpened) }
        do throws(LedgerError) {
            return try await update { book in
                let refusal = book.refusal(of: request)
                if case .overLimit = refusal { book.hit() }
                return refusal
            }
        } catch { return .ledger(error) }
    }

    /// Whether agents may change something now. Doesn't wait.
    package var allowsChanges: Bool { signals.withLock { $0.isReady && !$0.isStopped && !$0.isStopRequested } }
    fileprivate var isReady: Bool { signals.withLock { $0.isReady } }

    fileprivate func end(_ id: Int, _ outcome: ChangeOutcome, _ versions: [EventVersion?]) async throws(LedgerError) {
        guard try await update({ $0.end(id, outcome, versions) }) else { throw .notOpen }
    }

    // MARK: The stop switch

    /// Stops all changes of agents at once, also of those that have a permit but weren't sent yet.
    ///
    /// It holds from the call on. If it throws, it isn't on the disk, and a restart would lose it. Each later step tries
    /// again. Another process notices it with its next change.
    package func stop() async throws(LedgerError) {
        signals.withLock { $0.stopRequests += 1 }
        try await update { _ in }
    }

    /// **Only for the owner.** No agent, and nothing automatic, may cause it.
    package func resume() async throws(LedgerError) { try await update { $0.setStop(nil) } }

    // MARK: For the owner

    /// A change that was made, or may have been.
    package struct Record: Sendable, Equatable {
        package let id: Int
        /// Nil if it was the owner's.
        package let agent: String?
        package let calendar: CalendarID
        package let scope: ChangeScope?
        package let hash: SIMD8<UInt32>
        package let operation: ChangeOperation
        /// Seconds since 1970.
        package let wall: Int
        /// Nil while it is being made.
        package let outcome: ChangeOutcome?
        package let undoes: Int?
        /// With the earlier versions. Nil if it is too old.
        package let steps: [PlannedChange.Step]?
        /// What each step made of its event. Nil for a removal, or if it isn't known.
        package let versions: [EventVersion?]
    }

    package struct Status: Sendable, Equatable {
        package let stop: StopReason?
        /// Oldest first.
        package let changes: [Record]
    }

    /// Reads the ledger. Changes nothing.
    package func status() async throws(LedgerError) -> Status {
        try await blocking { [self] () throws(LedgerError) in
            let bytes: [UInt8]?
            do throws(PrivateFileError) { bytes = try file.read() } catch { throw .file(error) }
            let book = try book(bytes)
            return Status(stop: book.stop, changes: book.entries.map { entry in
                Record(
                    id: entry.id, agent: entry.agent, calendar: entry.calendar, scope: entry.scope, hash: entry.hash, operation: entry.operation, wall: entry.wall,
                    outcome: entry.outcome, undoes: entry.undoes, steps: entry.steps, versions: entry.versions)
            })
        }
    }

    // MARK: The file

    private func book(_ bytes: [UInt8]?) throws(LedgerError) -> LedgerBook {
        guard let bytes else { throw .missing }
        let book: LedgerBook
        do { book = try LedgerBook(bytes: bytes) } catch { throw .damaged }
        guard book.revision >= signals.withLock({ $0.revision }) else { throw .olderCopy }
        return book
    }

    @discardableResult
    private func update<Value: Sendable>(_ body: @escaping @Sendable (inout LedgerBook) -> Value) async throws(LedgerError) -> Value {
        var attempts = 0
        while true {
            do throws(LedgerError) {
                return try await blocking { [self] () throws(LedgerError) in
                    // Only one at a time here. The lock on the folder is for other processes.
                    try turn.withLock { _ throws(LedgerError) in try updateNow(body) }
                }
            } catch {
                // Another process holds the folder for a moment. Nothing was read or written yet.
                attempts += 1
                guard error == .file(.inUse), attempts < 20 else { throw error }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
    }

    private func updateNow<Value: Sendable>(_ body: (inout LedgerBook) -> Value) throws(LedgerError) -> Value {
        let stops = signals.withLock { $0.isStopRequested ? $0.stopRequests : 0 }
        var value: Value?, new: (revision: Int, isStopped: Bool)?
        let result: Result<Void, LedgerError>
        do throws(PrivateFileError) {
            result = try file.change { old throws(LedgerError) in
                var book = try book(old)
                book.advance(clock.read())
                if stops > 0 { book.setStop(.owner) }
                value = body(&book)
                new = (book.revision, book.stop != nil)
                var bytes = book.bytes
                while bytes.count > sizeLimit, book.forgetOldest(downTo: book.undoCount / 2) { bytes = book.bytes }
                return bytes
            }
        } catch {
            // The new one may be in place. What it says is stricter than the old one.
            throw .file(error)
        }
        try result.get()
        signals.withLock { signals in
            guard let new else { return }
            signals.revision = max(signals.revision, new.revision)
            signals.isStopped = new.isStopped
            signals.stopsWritten = max(signals.stopsWritten, stops)
        }
        return value!
    }
}

/// The right to make one change once. It is on the disk already, with the earlier version.
///
/// Only the ledger makes one, and it can't be copied. If it goes out of use without ``finish(_:versions:)``, the change stays
/// open in the ledger, and counts as unknown after the next start.
struct ChangePermit: ~Copyable, Sendable {
    let id: Int
    private let isAgents: Bool
    private let ledger: ChangeLedger

    fileprivate init(id: Int, isAgents: Bool, ledger: ChangeLedger) {
        self.id = id
        self.isAgents = isAgents
        self.ledger = ledger
    }

    /// Check it right before each request that changes something, and don't send that if it is `false`. Doesn't wait.
    var mayChange: Bool { isAgents ? ledger.allowsChanges : ledger.isReady }

    /// - Parameter versions: what each step made of its event, as far as it is known.
    consuming func finish(_ outcome: ChangeOutcome, versions: [EventVersion?]) async throws(LedgerError) { try await ledger.end(id, outcome, versions) }
}
