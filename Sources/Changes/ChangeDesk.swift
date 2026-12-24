// Follows PhotonMail's Sources/Outbox/MessageOutbox.swift at 6f7f440, for changes. Security fixes go to both.

package import AuditLog
package import CalendarCore
import HTTPCore
package import Policy
import Synchronization

/// Names a change on the desk. The same command always has the same one, so it also finds a change in the ledger. It is no
/// secret: an agent only gets what it asked for itself, and an approval needs the hash too.
package struct ChangeID: Sendable, Hashable, CustomStringConvertible {
    package let description: String

    package init(_ operation: ChangeOperation) { description = String(SHA256.hex(operation.id).prefix(32)) }
    /// From an agent or the owner. It may name nothing.
    package init(_ text: String) { description = text }
}

/// Which agent asked for a change.
package struct Submitter: Sendable, Hashable {
    package let agent: String
    /// Which key it was, never the key itself.
    package let tokenID: String

    package init(agent: String, tokenID: String) {
        self.agent = agent
        self.tokenID = tokenID
    }
}

/// What a submitter may do **now**.
package struct ChangeAuthority: Sendable {
    package let role: Role
    package let known: KnownPeople

    package init(role: Role, known: KnownPeople) {
        self.role = role
        self.known = known
    }
}

package struct ChangeSubmission: Sendable {
    /// Nil for the owner, who can only undo a change.
    package let submitter: Submitter?
    package let change: PlannedChange
    /// Of the change's calendar.
    package let calendar: CalendarFacts
    /// The agent only suggests it.
    package let asProposal: Bool
    package let operation: ChangeOperation
    /// The number of the change that it undoes, in the ledger.
    let undoes: Int?

    package init(submitter: Submitter, change: PlannedChange, calendar: CalendarFacts, asProposal: Bool, operation: ChangeOperation) {
        self.submitter = submitter
        self.change = change
        self.calendar = calendar
        self.asProposal = asProposal
        self.operation = operation
        undoes = nil
    }

    /// **Only for the owner,** and for nothing that an agent or a timer asks for. The role and the limits don't hold for it, nor
    /// does the stop switch.
    package init(undoing undo: PlannedUndo, calendar: CalendarFacts) {
        submitter = nil
        change = undo.change
        self.calendar = calendar
        asProposal = false
        operation = undo.operation
        undoes = undo.number
    }
}

package enum DeskRefusal: Error, Sendable, Equatable {
    /// The agent's key or its role is gone.
    case notAuthorized
    case role(Refusal)
    case tooManyWaiting
    /// The same key came with another change before.
    case keyReused
    /// The same command came a moment ago, and isn't decided yet.
    case beingChecked
    case ledger(ChangeRefusal)
    /// Without a record, nothing goes on.
    case notRecorded(AuditLogError)
    /// Also for a change of another agent.
    case notFound
    /// It was approved, made or ended already.
    case alreadyUsed
    /// The approval is for something else than what waits here.
    case otherChange
    case expired
    case cancelled
    case notApproved
    /// The role needed no approval before, but does now.
    case approvalNowNeeded
}

/// Holds changes until they may be made, and makes each at most once.
///
/// - **In memory only.** A restart drops every change, and none is made then.
/// - **One attempt.** After ``make(_:through:)`` a change has ended, whatever happened. One that was refused doesn't wait for a
///   better moment, and one that isn't certain is never tried again.
/// - **An approval is for one hash.** That covers the new event, the old one and its version, and nothing here can alter a
///   change. If the event itself was changed meanwhile, the provider refuses the old version.
/// - **No record, no step.** What makes a change less likely (cancelling, rejecting, expiring) holds even if the record fails.
///
/// All calls but the ones that only look wait for the disk, so an HTTP handler must never make one.
package final class ChangeDesk: Sendable {
    package struct Settings: Sendable {
        /// Changes of all agents together, and of one agent.
        package var changes = 50
        package var changesPerAgent = 10
        /// How many that ended are remembered, for each agent.
        package var endedPerAgent = 20
        /// How long a change waits for its approval.
        package var waitingTime = Duration.seconds(24 * 60 * 60)
        /// How long an approval is good for. Also how soon a change that needs none must be made.
        package var approvalTime = Duration.seconds(15 * 60)

        package init() {}
    }

    package enum Ending: Sendable, Equatable {
        case done
        /// It is certain that nothing changed.
        case notDone(WriteResult.Problem?)
        /// Some of it may have been done.
        case unknown
        case expired, cancelled, rejected
        case refused(DeskRefusal)
    }

    package enum Status: Sendable, Equatable {
        case waitingForApproval
        /// Approved, or needs no approval. ``ChangeDesk/make(_:through:)`` may be called.
        case ready
        case beingMade
        case ended(Ending)
    }

    /// A change as the owner sees it.
    package struct Item: Sendable {
        package let id: ChangeID
        /// Nil if it is the owner's.
        package let agent: String?
        package let calendar: CalendarName
        package let status: Status
        package let change: PlannedChange
        /// How long until it expires. Zero while it is being made.
        package let timeLeft: Duration
    }

    package enum Withdrawal: Sendable, Equatable {
        case removed
        /// It is held back if it isn't out yet. The result tells.
        case beingMade
    }

    package struct Report: Sendable, Equatable {
        package let ending: Ending
        /// Both the ledger and the audit log have the result.
        package let isRecorded: Bool
    }

    private enum Phase: Sendable { case arriving, waiting, ready, beingMade }

    private struct Entry: Sendable {
        let submission: ChangeSubmission
        var phase = Phase.arriving
        /// When the phase began, in milliseconds of the clock that nobody can set.
        var since: Int64
        var isApproved = false
        /// Taken back or turned down while it was being made.
        var withdrawal: Ending?
    }

    private struct Ended: Sendable {
        let id: ChangeID
        let agent: String?
        let operation: ChangeOperation
        let ending: Ending
    }

    private struct State: Sendable {
        var entries: [ChangeID: Entry] = [:]
        /// Oldest first.
        var ended: [Ended] = []

        mutating func end(_ id: ChangeID, _ ending: Ending, keep: Int) {
            guard let entry = entries.removeValue(forKey: id) else { return }
            let agent = entry.submission.submitter?.agent
            ended.append(Ended(id: id, agent: agent, operation: entry.submission.operation, ending: ending))
            if ended.count(where: { $0.agent == agent }) > keep, let oldest = ended.firstIndex(where: { $0.agent == agent }) { ended.remove(at: oldest) }
        }
    }

    private let ledger: ChangeLedger
    private let settings: Settings
    private let clock: LedgerClock
    private let write: @Sendable (AuditRecord) async throws(AuditLogError) -> Void
    private let authorize: @Sendable (Submitter) -> ChangeAuthority?
    /// Never held while waiting, or together with another lock.
    private let state = Mutex(State())

    /// - Parameters:
    ///   - now: only for how far a role reaches and for the audit log. How long something waits goes by a clock that nobody can set.
    ///   - authorize: the role that the submitter has **now**, or `nil` if there is none or if its key was revoked. It is asked
    ///     at each step and must answer at once.
    package convenience init(
        ledger: ChangeLedger, log: AuditLog, now: @escaping @Sendable () -> Instant, settings: Settings = Settings(),
        authorize: @escaping @Sendable (Submitter) -> ChangeAuthority?
    ) {
        let clock = LedgerClock {
            var reading = LedgerClock.system.read()
            reading.wall = Int64(now().secondsSince1970)
            return reading
        }
        self.init(
            ledger: ledger, settings: settings, clock: clock, write: { (record) async throws(AuditLogError) in try await log.record(record) },
            authorize: authorize)
    }

    init(
        ledger: ChangeLedger, settings: Settings, clock: LedgerClock, write: @escaping @Sendable (AuditRecord) async throws(AuditLogError) -> Void,
        authorize: @escaping @Sendable (Submitter) -> ChangeAuthority?
    ) {
        self.ledger = ledger
        self.settings = settings
        self.clock = clock
        self.write = write
        self.authorize = authorize
    }

    // MARK: For agents

    /// Checks the change and keeps it. The same command again gives the change that is here already.
    package func submit(_ submission: ChangeSubmission) async throws(DeskRefusal) -> (id: ChangeID, status: Status) {
        await removeExpired()
        let id = ChangeID(submission.operation)
        var hasPlace = false
        do throws(DeskRefusal) {
            let (authority, needsApproval) = try decide(submission)
            if let earlier = try takePlace(id, submission) { return (id, earlier) }
            hasPlace = true
            if let refusal = await ledger.refusal(of: permitRequest(submission, authority)) { throw .ledger(refusal) }
            try await record(submission.action, .allowed, submission)
            let now = self.now
            return try change { (state) throws(DeskRefusal) in
                // It can be taken back while it arrives.
                guard var entry = state.entries[id] else { throw .cancelled }
                (entry.phase, entry.since) = (needsApproval ? .waiting : .ready, now)
                state.entries[id] = entry
                return (id, needsApproval ? .waitingForApproval : .ready)
            }
        } catch {
            if hasPlace { state.withLock { $0.entries[id] = nil } }
            await noteRefusal(error, submission.action, submission)
            throw error
        }
    }

    /// What became of the same command before. Nil if it is a new one, or if nothing came of it, so that it may be tried again.
    package func earlier(_ operation: ChangeOperation) async throws(DeskRefusal) -> Status? {
        let now = self.now
        if let status = try change({ (state) throws(DeskRefusal) in try earlier(operation, in: state, at: now) }) { return status }
        guard let record = try await record(of: ChangeID(operation)) else { return nil }
        guard record.operation.content == operation.content else { throw .keyReused }
        return record.outcome == .notDone ? nil : record.status
    }

    /// The same for a submission, with its id.
    package func earlier(_ submission: ChangeSubmission) async throws(DeskRefusal) -> (id: ChangeID, status: Status)? {
        try await earlier(submission.operation).map { (ChangeID(submission.operation), $0) }
    }

    private func earlier(_ operation: ChangeOperation, in state: State, at now: Int64) throws(DeskRefusal) -> Status? {
        let id = ChangeID(operation)
        if let entry = state.entries[id] {
            guard entry.submission.operation == operation else { throw .keyReused }
            guard entry.phase != .arriving else { throw .beingChecked }
            return status(entry, at: now)
        }
        guard let ended = state.ended.last(where: { $0.id == id }) else { return nil }
        guard ended.operation == operation else { throw .keyReused }
        return switch ended.ending {
        // What the owner turned down isn't asked again under the same key.
        case .done, .unknown, .rejected: .ended(ended.ending)
        case .notDone, .expired, .cancelled, .refused: nil
        }
    }

    private func record(of id: ChangeID) async throws(DeskRefusal) -> ChangeLedger.Record? {
        do throws(LedgerError) { return try await ledger.status().changes.last { ChangeID($0.operation) == id } } catch { throw .ledger(.ledger(error)) }
    }

    private func takePlace(_ id: ChangeID, _ submission: ChangeSubmission) throws(DeskRefusal) -> Status? {
        let now = self.now
        return try change { (state) throws(DeskRefusal) in
            if let earlier = try earlier(submission.operation, in: state, at: now) { return earlier }
            let agents = state.entries.values.count { $0.submission.submitter?.agent == submission.submitter?.agent }
            // Agents can't keep the owner from undoing something.
            guard submission.submitter == nil || state.entries.count < settings.changes, agents < settings.changesPerAgent else { throw .tooManyWaiting }
            state.entries[id] = Entry(submission: submission, since: now)
            return nil
        }
    }

    /// What became of a change. Throws ``DeskRefusal/notFound`` for a change of another agent too.
    ///
    /// After a restart, only changes that began to be made are still known.
    /// - Parameter agent: nil for a change of the owner.
    package func status(of id: ChangeID, for agent: String?) async throws(DeskRefusal) -> Status {
        let now = self.now
        let known = state.withLock { state -> Status? in
            if let entry = state.entries[id], entry.submission.submitter?.agent == agent, entry.phase != .arriving { return status(entry, at: now) }
            return state.ended.last { $0.id == id && $0.agent == agent }.map { .ended($0.ending) }
        }
        if let known { return known }
        guard let record = try await record(of: id), record.agent == agent else { throw .notFound }
        return record.status
    }

    /// Takes a change back. Throws ``DeskRefusal/notFound`` for a change of another agent too.
    package func cancel(_ id: ChangeID, by agent: String) async throws(DeskRefusal) -> Withdrawal {
        try await withdraw(id, of: agent, .cancelled, .cancel)
    }

    // MARK: For the owner

    /// What would put back the version before a change in the ledger. Changes nothing.
    package func undo(of number: Int) async throws(UndoProblem) -> PlannedUndo {
        let changes: [ChangeLedger.Record]
        do throws(LedgerError) { changes = try await ledger.status().changes } catch { throw .ledger(error) }
        guard let record = changes.last(where: { $0.id == number }) else { throw .notFound }
        return try PlannedUndo(record)
    }

    /// All changes that haven't ended. Only for the owner: they show what an agent wrote and what is in the calendar.
    package func items() -> [Item] {
        let now = self.now
        return state.withLock { $0.entries }.compactMap { (id, entry) -> Item? in
            let left = timeLeft(entry, at: now)
            guard entry.phase == .beingMade || (entry.phase != .arriving && left > 0) else { return nil }
            return Item(
                id: id, agent: entry.submission.submitter?.agent, calendar: entry.submission.calendar.name, status: status(entry, at: now),
                change: entry.submission.change, timeLeft: .milliseconds(entry.phase == .beingMade ? 0 : left))
        }
    }

    /// Lets one exact change be made once, soon. See ``OwnerProof`` for who may call it.
    ///
    /// The role, the limits, the ledger and the stop switch still decide when it is made.
    package func approve(_ proof: consuming OwnerProof) async throws(DeskRefusal) {
        let (id, hash) = (proof.id, proof.hash)
        let submission = try waitingEntry(id, hash).submission
        try await record(.approve, .allowed, submission, by: .owner)
        // It may have expired or been cancelled while the record was written, or approved by another call.
        let now = self.now
        try change { (state) throws(DeskRefusal) in
            var entry = try waitingEntry(id, hash, in: state, at: now)
            (entry.phase, entry.isApproved, entry.since) = (.ready, true, now)
            state.entries[id] = entry
        }
    }

    private func waitingEntry(_ id: ChangeID, _ hash: SIMD8<UInt32>) throws(DeskRefusal) -> Entry {
        let now = self.now
        return try change { (state) throws(DeskRefusal) in try waitingEntry(id, hash, in: state, at: now) }
    }

    private func waitingEntry(_ id: ChangeID, _ hash: SIMD8<UInt32>, in state: State, at now: Int64) throws(DeskRefusal) -> Entry {
        guard let entry = state.entries[id], entry.phase != .arriving else { throw state.ended.contains { $0.id == id } ? .alreadyUsed : .notFound }
        guard entry.phase == .waiting else { throw .alreadyUsed }
        guard timeLeft(entry, at: now) > 0 else { throw .expired }
        guard entry.submission.change.hash == hash else { throw .otherChange }
        return entry
    }

    /// Turns a change down. It needs no proof, because it only stops something. Don't offer it to agents.
    package func reject(_ id: ChangeID) async throws(DeskRefusal) -> Withdrawal { try await withdraw(id, of: nil, .rejected, .reject) }

    // MARK: Leaving without being made

    private func withdraw(_ id: ChangeID, of agent: String?, _ ending: Ending, _ action: AuditRecord.Action) async throws(DeskRefusal) -> Withdrawal {
        let entry = try change { (state) throws(DeskRefusal) in
            guard let entry = state.entries[id], entry.phase != .arriving, agent == nil || entry.submission.submitter?.agent == agent else { throw .notFound }
            // The first one says how it ends.
            if entry.phase == .beingMade {
                state.entries[id]?.withdrawal = entry.withdrawal ?? ending
            } else {
                state.end(id, ending, keep: settings.endedPerAgent)
            }
            return entry
        }
        let isBeingMade = entry.phase == .beingMade
        // It holds already, so a failed record changes nothing.
        try? await record(action, isBeingMade ? .allowed : .done, entry.submission, by: agent == nil ? .owner : nil)
        return isBeingMade ? .beingMade : .removed
    }

    /// Drops the changes that waited too long. Nothing depends on when it is called: an expired change is never made.
    package func removeExpired() async {
        let now = self.now
        let expired = state.withLock { state in
            let expired = state.entries.filter { ($0.value.phase == .waiting || $0.value.phase == .ready) && timeLeft($0.value, at: now) <= 0 }
            for id in expired.keys { state.end(id, .expired, keep: settings.endedPerAgent) }
            return expired.values.map(\.submission)
        }
        for submission in expired { try? await record(.expire, .done, submission) }
    }

    // MARK: Making it

    /// Makes a change that is ``Status/ready``, once.
    ///
    /// Throws if nothing was handed to `writer`. Unless it is ``DeskRefusal/notApproved``, ``DeskRefusal/notFound`` or
    /// ``DeskRefusal/alreadyUsed``, the change has ended in every case.
    package nonisolated(nonsending) func make(_ id: ChangeID, through writer: some CalendarWriter) async throws(DeskRefusal) -> Report {
        let entry = try begin(id)
        do throws(DeskRefusal) {
            let report = try await make(entry, id, through: writer)
            end(id, report.ending)
            return report
        } catch {
            switch error {
            case .expired: end(id, .expired)
            case .cancelled: end(id, .cancelled)
            default: end(id, .refused(error))
            }
            throw error
        }
    }

    private func end(_ id: ChangeID, _ ending: Ending) {
        state.withLock { state in
            // Whoever took it back is told so, unless it was too late.
            let isUndone = switch ending { case .done, .unknown: false; default: true }
            state.end(id, isUndone ? state.entries[id]?.withdrawal ?? ending : ending, keep: settings.endedPerAgent)
        }
    }

    /// Uses up the approval, so no second call gets past here.
    private func begin(_ id: ChangeID) throws(DeskRefusal) -> (Entry, isExpired: Bool) {
        let now = self.now
        return try change { (state) throws(DeskRefusal) in
            guard var entry = state.entries[id] else { throw state.ended.contains { $0.id == id } ? .alreadyUsed : .notFound }
            switch entry.phase {
            case .arriving, .waiting: throw .notApproved
            case .beingMade: throw .alreadyUsed
            case .ready: break
            }
            // An expired one is refused in the next step, which also records it.
            let isExpired = timeLeft(entry, at: now) <= 0
            entry.phase = .beingMade
            state.entries[id] = entry
            return (entry, isExpired)
        }
    }

    private nonisolated(nonsending) func make(
        _ begun: (entry: Entry, isExpired: Bool), _ id: ChangeID, through writer: some CalendarWriter
    ) async throws(DeskRefusal) -> Report {
        let submission = begun.entry.submission, change = submission.change
        let permit: ChangePermit
        do throws(DeskRefusal) {
            if begun.isExpired { throw .expired }
            permit = try await checkedPermit(for: begun.entry, id)
        } catch {
            await noteRefusal(error, .write, submission)
            throw error
        }
        let approved = ApprovedChange(change, permit: permit) { [self] in reasonToHold(id, begun.entry) == nil }
        let result = await writer.make(approved)
        let versions = change.steps.indices.map { $0 < result.versions.count ? result.versions[$0] : nil }

        // The ledger first: it decides whether this change can ever get another permit.
        var isRecorded = true
        do throws(LedgerError) { try await approved.finish(result.outcome, versions: versions) } catch { isRecorded = false }
        let (ending, audit): (Ending, AuditRecord.Result) = switch result.outcome {
        case .done: (.done, .done)
        case .unknown: (.unknown, .unknown)
        case .notDone: (.notDone(result.problem), .failed(.init(result.problem)))
        }
        do throws(DeskRefusal) { try await record(.write, audit, submission) } catch { isRecorded = false }
        return Report(ending: ending, isRecorded: isRecorded)
    }

    /// The last checks, the audit record and the permit, in this order.
    private func checkedPermit(for entry: Entry, _ id: ChangeID) async throws(DeskRefusal) -> ChangePermit {
        if let reason = reasonToHold(id, entry) { throw reason }
        let (authority, _) = try decide(entry.submission)
        try await record(.write, .allowed, entry.submission)
        let permit: ChangePermit
        do throws(ChangeRefusal) { permit = try await ledger.permit(for: permitRequest(entry.submission, authority)) } catch { throw .ledger(error) }
        // Both calls waited for the disk. What changed since then counts too.
        if let reason = reasonToHold(id, entry) {
            try? await permit.finish(.notDone, versions: entry.submission.change.steps.map { _ in nil })
            throw reason
        }
        return permit
    }

    /// Why this change may not be made now, apart from what the ledger knows. Doesn't wait.
    private func reasonToHold(_ id: ChangeID, _ entry: Entry) -> DeskRefusal? {
        if state.withLock({ $0.entries[id].map { $0.withdrawal != nil } ?? true }) { return .cancelled }
        do throws(DeskRefusal) {
            return try decide(entry.submission).needsApproval && !entry.isApproved ? .approvalNowNeeded : nil
        } catch { return error }
    }

    // MARK: Parts

    private var now: Int64 { clock.read().elapsed }

    /// The role now, and whether the change needs an approval.
    private func decide(_ submission: ChangeSubmission) throws(DeskRefusal) -> (authority: ChangeAuthority?, needsApproval: Bool) {
        guard let submitter = submission.submitter else {
            guard submission.calendar.isWritable else { throw .role(.calendarNotWritable) }
            return (nil, submission.change.undoNeedsApproval)
        }
        guard let authority = authorize(submitter) else { throw .notAuthorized }
        let requests = submission.change.requests, time = Instant(secondsSince1970: Int(clock.read().wall))
        guard !requests.isEmpty else { throw .role(.notFound) }
        let work = WorkLimit()
        var needsApproval = false, isAnswer = false
        for request in requests {
            if case .answer = request { isAnswer = true }
            switch authority.role.decide(request, asProposal: submission.asProposal, in: submission.calendar, known: authority.known, now: time, work: work) {
            case .allowed(let approval): needsApproval = needsApproval || approval
            case .refused(let refusal): throw .role(refusal)
            }
        }
        // Whoever else is told, such as a guest of a date that was cancelled by itself.
        if !isAnswer, !submission.change.people.isEmpty {
            guard authority.role.actions.contains(.invite) else { throw .role(.hasGuests) }
            needsApproval = true
        }
        return (authority, needsApproval)
    }

    private func permitRequest(_ submission: ChangeSubmission, _ authority: ChangeAuthority?) -> PermitRequest {
        let agent = submission.submitter.flatMap { submitter in
            authority.map { PermitRequest.Agent(name: submitter.agent, changesPerHour: $0.role.changesPerHour, guestsPerDay: $0.role.guestsPerDay) }
        }
        return PermitRequest(agent: agent, change: submission.change, operation: submission.operation, undoes: submission.undoes)
    }

    /// Only for one that has arrived.
    private func status(_ entry: Entry, at now: Int64) -> Status {
        if entry.phase == .beingMade { return .beingMade }
        if timeLeft(entry, at: now) <= 0 { return .ended(.expired) }
        return entry.phase == .ready ? .ready : .waitingForApproval
    }

    /// Milliseconds, 0 or less if it has expired. If the clock went back, nothing is certain, so it has.
    private func timeLeft(_ entry: Entry, at now: Int64) -> Int64 {
        let (seconds, _) = (entry.phase == .waiting ? settings.waitingTime : settings.approvalTime).components
        let passed = now - entry.since
        return passed < 0 ? 0 : seconds * 1000 - passed
    }

    private func change<T: Sendable>(_ body: (inout State) throws(DeskRefusal) -> T) throws(DeskRefusal) -> T {
        try state.withLock { (state) throws(DeskRefusal) in try body(&state) }
    }

    /// - Parameter who: whoever asked for the change, if `nil`.
    private func record(
        _ action: AuditRecord.Action, _ result: AuditRecord.Result, _ submission: ChangeSubmission, by who: AuditRecord.Who? = nil
    ) async throws(DeskRefusal) {
        let change = submission.change
        do throws(AuditLogError) {
            let submitter = try submission.submitter.map { submitter throws(AuditLogError) in AuditRecord.Who.agent(try AuditRecord.Name(submitter.agent)) }
            let calendar = try AuditRecord.Name(submission.calendar.name.description)
            try await write(AuditRecord(
                time: Instant(secondsSince1970: Int(clock.read().wall)), who: who ?? submitter ?? .owner, action: action, calendar: calendar,
                event: change.steps.first?.event, change: change.hash, guests: change.people.count, result: result))
        } catch { throw .notRecorded(error) }
    }

    /// Nothing happens in any case, so a failed record changes nothing.
    private func noteRefusal(_ refusal: DeskRefusal, _ action: AuditRecord.Action, _ submission: ChangeSubmission) async {
        guard let reason = AuditRecord.Reason(refusal) else { return }
        try? await record(action, .refused(reason), submission)
    }
}

extension ChangeLedger.Record {
    fileprivate var status: ChangeDesk.Status {
        switch outcome {
        case nil: .beingMade
        case .done: .ended(.done)
        case .notDone: .ended(.notDone(nil))
        case .unknown: .ended(.unknown)
        }
    }
}

extension ChangeSubmission {
    fileprivate var action: AuditRecord.Action {
        if undoes != nil { return .undo }
        if asProposal { return .propose }
        return switch change.requests.first {
        case .add, nil: .add
        case .change: .change
        case .remove: .remove
        case .answer: .answer
        }
    }
}

extension PlannedChange.Step {
    /// The event that has to be there. Nil for a new one.
    package var target: PlannedChange.Target? {
        switch self {
        case .add: nil
        case .replace(let target, _, _), .remove(let target, _), .answer(let target, _, _, _): target
        }
    }

    fileprivate var event: EventID {
        switch self {
        case .add(let id, _): id
        case .replace(let target, _, _), .remove(let target, _), .answer(let target, _, _, _): target.event
        }
    }
}
