import AgentInterface
import AuditLog
import CalendarCore
import Changes
import GoogleCalendar
import HTTPCore

/// `photoncalendar serve <folder>`: the calendar at Google, with the roles and keys of the configuration.
package struct Serving: Sendable {
    package let calendar: PhotonCalendar
    private let audit: AuditLog
    /// Nil if no agent may ask for changes.
    private let ledger: ChangeLedger?

    /// - Parameter report: gets a line when the audit log stops working, and when it works again.
    package init(_ account: Account, report: @escaping @Sendable (String) -> Void) async throws {
        let (folder, configuration) = (account.folder, account.configuration)
        let login: GoogleLogin?
        do { login = try await blocking { try configuration.login(in: folder) } } catch { throw CommandProblem("\(error)") }
        guard let login else { throw CommandProblem("Nobody has signed in yet. Run: photoncalendar sign-in <folder>") }
        guard login.scopes.isSuperset(of: configuration.scopes) else {
            throw CommandProblem("The login may do less than the roles need. Sign in again. photoncalendar check says what is needed.")
        }
        let audit = AuditLog(folder: folder.path) { problem in
            report(problem.map { "The audit log can't be written, so agents get nothing: \($0)" } ?? "The audit log works again.")
        }
        self.audit = audit
        let roles = Dictionary(uniqueKeysWithValues: configuration.agents.map { (AgentID($0.name), $0.role) })
        let tokens = TokenRegistry()
        for key in configuration.agents.flatMap(\.keys) { try tokens.add(key) }
        let setup = configuration.setup, source = GoogleSource(login: login, client: account.client, now: account.now)
        let record: @Sendable (AuditRecord) async throws(AuditLogError) -> Void = { record async throws(AuditLogError) in try await audit.record(record) }
        let reader = CalendarReader(setup: setup, source: source, now: account.now, roles: { roles[$0] }, record: record)
        let ledger = configuration.hasChanges ? folder.ledger : nil
        self.ledger = ledger
        let changer = ledger.map { ledger in
            let desk = ChangeDesk(ledger: ledger, log: audit, now: account.now) { submitter in
                let agent = Agent(id: AgentID(submitter.agent), tokenID: submitter.tokenID)
                guard tokens.isValid(agent) else { return nil }
                return roles[agent.id].map { ChangeAuthority(role: $0, known: setup.known) }
            }
            return CalendarChanger(
                setup: setup, source: source, writer: GoogleWriter(source), desk: desk, now: account.now, roles: { roles[$0] }, record: record)
        }
        calendar = try PhotonCalendar(service: CalendarService(tokens: tokens, reader: reader, changer: changer))
    }

    /// Runs `body` while the audit log is written. It isn't called if the log can't be, or if the ledger of changes can't be used.
    package func whileRecording(_ body: () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await audit.run() }
            // Ends the log only after everything that records.
            defer { group.cancelAll() }
            do { try await audit.check() } catch { throw CommandProblem("The audit log can't be written: \(error)") }
            do throws(LedgerError) { try await ledger?.open() } catch {
                throw CommandProblem("Changes can't be made: \(error)." + (error == .missing ? " If there never was one, run: photoncalendar create-ledger <folder>" : ""))
            }
            try await body()
        }
    }
}
