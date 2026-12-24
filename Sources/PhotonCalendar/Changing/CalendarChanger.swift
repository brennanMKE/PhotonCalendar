package import AgentInterface
package import AuditLog
package import CalendarCore
package import Changes
package import Policy

/// Carries out what agents want to change: looks up the event, works out the change, and hands it to the desk, which
/// decides. A change that needs no approval is made at once.
package struct CalendarChanger: Sendable {
    private let setup: CalendarSetup
    private let source: any CalendarSource
    private let writer: any CalendarWriter
    private let desk: ChangeDesk
    private let roles: @Sendable (AgentID) -> Role?
    private let record: @Sendable (AuditRecord) async throws(AuditLogError) -> Void
    private let now: @Sendable () -> Instant

    package init(
        setup: CalendarSetup, source: any CalendarSource, writer: any CalendarWriter, desk: ChangeDesk, now: @escaping @Sendable () -> Instant,
        roles: @escaping @Sendable (AgentID) -> Role?, record: @escaping @Sendable (AuditRecord) async throws(AuditLogError) -> Void
    ) {
        self.setup = setup
        self.source = source
        self.writer = writer
        self.desk = desk
        self.roles = roles
        self.record = record
        self.now = now
    }

    /// Why there is no change for the desk. It has records of its own for what comes after.
    private enum Problem: Error {
        case refused(Refusal), source(SourceError), impossible(PlannedChange.Problem), badTime
    }

    package func perform(_ command: ChangeCommand, for agent: Agent) async -> ChangeReply {
        switch command.kind {
        case .status(let id):
            do throws(DeskRefusal) { return .status(try await desk.status(of: id, for: agent.id.name), event: nil) } catch { return .desk(error) }
        case .change(let name, let work, let asProposal, let operation):
            return await perform(work, in: name, asProposal, operation, for: agent)
        }
    }

    private func perform(
        _ work: ChangeCommand.Work, in name: CalendarName, _ asProposal: Bool, _ operation: ChangeOperation, for agent: Agent
    ) async -> ChangeReply {
        let added: EventID? = if case .add = work { operation.newEventID } else { nil }
        guard let role = roles(agent.id) else {
            return await note(work, name, asProposal, agent, .refused(AuditRecord.Reason("noRole"))) ? .refused(.notFound) : .notRecorded
        }
        do throws(DeskRefusal) {
            // Before the event is looked at, because it isn't the same any more if the change was made.
            if let status = try await desk.earlier(operation) { return .status(status, event: added) }
        } catch { return .desk(error) }

        let submission: ChangeSubmission
        do throws(Problem) {
            let (change, facts) = try await plan(work, in: name, asProposal, operation, role)
            submission = ChangeSubmission(
                submitter: Submitter(agent: agent.id.name, tokenID: agent.tokenID), change: change, calendar: facts, asProposal: asProposal,
                operation: operation)
        } catch {
            let (result, reply): (AuditRecord.Result, ChangeReply) = switch error {
            case .refused(let refusal): (.refused(AuditRecord.Reason(refusal)), .refused(refusal.answer(for: role)))
            case .source(let error): (.failed(AuditRecord.Reason(error)), .failed(error))
            case .impossible(let problem): (.refused(AuditRecord.Reason("impossibleChange")), .impossible(problem))
            case .badTime: (.refused(AuditRecord.Reason("impossibleChange")), .badTime)
            }
            return await note(work, name, asProposal, agent, result) ? reply : .notRecorded
        }

        do throws(DeskRefusal) {
            let (id, status) = try await desk.submit(submission)
            guard status == .ready else { return .status(status, event: added) }
            // Whatever goes wrong here, the desk knows how it ended.
            _ = try? await desk.make(id, through: writer)
            return .status(try await desk.status(of: id, for: agent.id.name), event: added)
        } catch {
            if case .role(let refusal) = error { return .refused(refusal.answer(for: role)) }
            return .desk(error)
        }
    }

    // MARK: Undoing, for the owner

    /// Puts back the version before a change, unless somebody changed the event since.
    ///
    /// **Only for the owner.** Without guests and for a single event it is done at once. Otherwise it waits for the approval of
    /// exactly what is put back, like a change of an agent.
    /// - Parameter number: of the change in the ledger.
    package func undo(_ number: Int) async throws(UndoProblem) -> (id: ChangeID, status: ChangeDesk.Status) {
        var undo = try await desk.undo(of: number)
        let calendar = undo.change.calendar
        guard let entry = setup.calendars.first(where: { $0.id == calendar }) else { throw .desk(.role(.calendarNotAllowed)) }
        let facts: CalendarFacts
        do throws(SourceError) {
            guard let found = try await source.calendars().first(where: { $0.id == calendar }) else { throw .refused }
            facts = CalendarFacts(name: entry.name, isShared: found.isShared, isWritable: found.isWritable)
        } catch { throw .source(error) }
        do throws(DeskRefusal) {
            if let status = try await desk.earlier(ChangeSubmission(undoing: undo, calendar: facts)) { return status }
        } catch { throw .desk(error) }
        var others: Set<EmailAddress> = []
        // All of them before the first step, so that it isn't left half done. The provider checks each again.
        for case let target? in undo.change.steps.map(\.target) {
            let list: EventList
            do throws(SourceError) { list = try await source.event(target.event, in: calendar) } catch { throw .source(error) }
            guard let event = list.events.first(where: { $0.id == target.event }), event.version == target.version, event.status != .cancelled
            else { throw .changedMeanwhile }
            guard case .series = event.repetition else { continue }
            guard !list.isCut, let guests = PlannedChange.guests(of: list.events.filter { $0.id != event.id }) else { throw .notCertain }
            others.formUnion(guests)
        }
        undo = undo.telling(others)
        let submission = ChangeSubmission(undoing: undo, calendar: facts)
        do throws(DeskRefusal) {
            let (id, status) = try await desk.submit(submission)
            guard status == .ready else { return (id, status) }
            // Whatever goes wrong here, the desk knows how it ended.
            _ = try? await desk.make(id, through: writer)
            return (id, try await desk.status(of: id, for: nil))
        } catch { throw .desk(error) }
    }

    // MARK: The change

    private func plan(
        _ work: ChangeCommand.Work, in name: CalendarName, _ asProposal: Bool, _ operation: ChangeOperation, _ role: Role
    ) async throws(Problem) -> (PlannedChange, CalendarFacts) {
        // What is refused for every event, before the provider is asked. So the time it takes tells nothing.
        let request: ChangeRequest = switch work {
        case .add(let content): .add(content)
        case .change, .remove: .remove(nil)
        case .answer: .answer(nil)
        }
        let assumed = CalendarFacts(name: name, isShared: false, isWritable: true)
        if case .refused(let refusal) = role.decide(request, asProposal: asProposal, in: assumed, known: setup.known, now: now()), refusal != .notFound {
            throw .refused(refusal)
        }
        if case .change(_, _, let edits, _, _) = work {
            var replaced: Set<Detail> = []
            if edits.notes != nil { replaced.insert(.notes) }
            if edits.guests != nil { replaced.insert(.guests) }
            do { try role.decideReplacing(replaced) } catch { throw .refused(error) }
        }
        guard let entry = setup.calendars.first(where: { $0.name == name }) else { throw .refused(.calendarNotAllowed) }
        let calendars = try await ask { () async throws(SourceError) in try await source.calendars() }
        guard let found = calendars.first(where: { $0.id == entry.id }) else { throw .source(.refused) }
        let facts = CalendarFacts(name: name, isShared: found.isShared, isWritable: found.isWritable)

        switch work {
        case .add(let content): return (.adding(content, as: operation.newEventID, to: entry.id), facts)
        case .change(let id, let key, var edits, let time, let scope):
            let event = try await event(id, key, in: entry, forMore: scope == .all || scope == .thisAndLater, role)
            let replaced = [event.date.event, event.series].compactMap(\.self).flatMap { old in
                [edits.title.flatMap { _ in old.title }, edits.place.flatMap { _ in old.place }, edits.notes.flatMap { _ in old.notes }].compactMap(\.self)
            }
            do { try role.decideReplacing(replaced) } catch { throw .refused(error) }
            if time.isGiven {
                guard let new = time.time(from: event.date.time, in: setup.zone) else { throw .badTime }
                edits.time = new
            }
            do throws(PlannedChange.Problem) {
                return (try .changing(event, edits, scope: scope, newID: operation.newEventID), facts)
            } catch { throw .impossible(error) }
        case .remove(let id, let key, let scope):
            // If a date that was changed by itself goes, the series changes too, and with it maybe what its guests hear.
            let event = try await event(id, key, in: entry, forMore: scope == .all || scope == .thisAndLater, orForChangedDate: true, role)
            do throws(PlannedChange.Problem) { return (try .removing(event, scope: scope), facts) } catch { throw .impossible(error) }
        case .answer(let id, let key, let answer, let scope):
            let event = try await event(id, key, in: entry, forMore: scope == .all, role)
            do throws(PlannedChange.Problem) { return (try .answering(event, answer, scope: scope), facts) } catch { throw .impossible(error) }
        }
    }

    /// The event, if the role can see it.
    /// - Parameters:
    ///   - forMore: whether the change is for more than one date, so that the series is needed too.
    ///   - orForChangedDate: whether it is needed too if the date was changed by itself.
    private func event(
        _ id: EventID, _ key: OccurrenceKey?, in entry: CalendarSetup.Entry, forMore: Bool, orForChangedDate: Bool = false, _ role: Role
    ) async throws(Problem) -> ChangedEvent {
        var list = try await ask { () async throws(SourceError) in try await source.event(id, in: entry.id) }
        let date: EventDate?
        do throws(RepeatError) {
            date = try list.date(of: id, key: key)
        } catch {
            // Only an agent that can see the event may know that there is something wrong with it.
            guard let event = list.events.first(where: { $0.id == id }), setup.canSee(event, in: entry.name, role, now()) else { throw .refused(.notFound) }
            throw .refused(.eventNotComplete)
        }
        switch setup.view(of: date, in: entry.name, role, now()) {
        case .success(.event): break
        case .success(.busy): throw .refused(.privateEvent)
        case .failure(let refusal): throw .refused(refusal)
        }
        guard let date else { throw .refused(.notFound) }
        let isChangedDate = if case .changedDate = date.event.repetition { true } else { false }
        guard forMore || (orForChangedDate && isChangedDate) else { return ChangedEvent(date: date) }

        let seriesID: EventID
        switch date.event.repetition {
        case .changedDate(let series, _):
            seriesID = series
            if !list.events.contains(where: { $0.id == series }) {
                list = try await ask { () async throws(SourceError) in try await source.event(series, in: entry.id) }
            }
        case .series: seriesID = date.event.id
        case .none, .unreadable: return ChangedEvent(date: date)
        }
        let changed = list.events.filter { if case .changedDate(seriesID, _) = $0.repetition { true } else { false } }
        return ChangedEvent(date: date, series: list.events.first { $0.id == seriesID }, changedDates: list.isCut ? nil : changed)
    }

    // MARK: The provider and the record

    private func ask<Value>(_ body: () async throws(SourceError) -> Value) async throws(Problem) -> Value {
        do { return try await body() } catch { throw .source(error) }
    }

    /// Returns whether it was written.
    private func note(
        _ work: ChangeCommand.Work, _ name: CalendarName, _ asProposal: Bool, _ agent: Agent, _ result: AuditRecord.Result
    ) async -> Bool {
        let (action, event): (AuditRecord.Action, EventID?) = switch work {
        case .add: (.add, nil)
        case .change(let id, _, _, _, _): (.change, id)
        case .remove(let id, _, _): (.remove, id)
        case .answer(let id, _, _, _): (.answer, id)
        }
        // A name that isn't in the configuration is only text of the agent.
        let isKnown = setup.calendars.contains { $0.name == name }
        do throws(AuditLogError) {
            try await record(AuditRecord(
                time: now(), who: .agent(try AuditRecord.Name(agent.id.name)), action: asProposal ? .propose : action,
                calendar: isKnown ? try AuditRecord.Name(name.description) : nil, event: event, result: result))
            return true
        } catch {
            return false
        }
    }
}
