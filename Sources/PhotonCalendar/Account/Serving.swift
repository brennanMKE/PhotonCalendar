import AgentInterface
import AuditLog
import CalDAV
import CalendarCore
import Changes
import GoogleCalendar
import HTTPCore

/// `photoncalendar serve <folder>`: the calendar at the provider, with the roles and keys of the configuration.
package struct Serving: Sendable {
    package let calendar: PhotonCalendar
    let folder: OwnFolder
    private let audit: AuditLog
    /// Nil if no agent may ask for changes.
    private let ledger: ChangeLedger?
    /// For the owner. Nil too if no agent may ask for changes.
    let desk: ChangeDesk?
    let changer: CalendarChanger?
    private let writer: any CalendarWriter

    /// - Parameter report: gets a line when the audit log stops working, and when it works again.
    package init(_ account: Account, report: @escaping @Sendable (String) -> Void) async throws {
        let (folder, configuration) = (account.folder, account.configuration)
        self.folder = folder
        let (source, writer) = try await Self.provider(account)
        let audit = AuditLog(folder: folder.path) { problem in
            report(problem.map { "The audit log can't be written, so agents get nothing: \($0)" } ?? "The audit log works again.")
        }
        self.audit = audit
        let roles = Dictionary(uniqueKeysWithValues: configuration.agents.map { (AgentID($0.name), $0.role) })
        let tokens = TokenRegistry()
        for key in configuration.agents.flatMap(\.keys) { try tokens.add(key) }
        let setup = configuration.setup
        let record: @Sendable (AuditRecord) async throws(AuditLogError) -> Void = { record async throws(AuditLogError) in try await audit.record(record) }
        let reader = CalendarReader(setup: setup, source: source, now: account.now, roles: { roles[$0] }, record: record)
        let ledger = configuration.hasChanges ? folder.ledger : nil
        self.ledger = ledger
        self.writer = writer
        let desk = ledger.map { ledger in
            ChangeDesk(ledger: ledger, log: audit, now: account.now) { submitter in
                let agent = Agent(id: AgentID(submitter.agent), tokenID: submitter.tokenID)
                guard tokens.isValid(agent) else { return nil }
                return roles[agent.id].map { ChangeAuthority(role: $0, known: setup.known) }
            }
        }
        let changer = desk.map { desk in
            CalendarChanger(
                setup: setup, source: source, writer: writer, desk: desk, now: account.now, roles: { roles[$0] }, record: record)
        }
        (self.desk, self.changer) = (desk, changer)
        var settings = PhotonCalendar.Configuration()
        if let https = configuration.https {
            settings.access.allowsRemoteConnections = true
            settings.access.hostNames = https.names
        }
        calendar = try PhotonCalendar(configuration: settings, service: CalendarService(tokens: tokens, reader: reader, changer: changer))
    }

    private static func provider(_ account: Account) async throws -> (any CalendarSource, any CalendarWriter) {
        let (folder, configuration) = (account.folder, account.configuration)
        let missing = CommandProblem("Nobody has signed in yet. Run: photoncalendar sign-in <folder>")
        switch configuration.provider {
        case .google:
            let login: GoogleLogin?
            do { login = try await blocking { try configuration.login(in: folder) } } catch { throw CommandProblem("\(error)") }
            guard let login else { throw missing }
            guard login.scopes.isSuperset(of: configuration.scopes) else {
                throw CommandProblem("The login may do less than the roles need. Sign in again. photoncalendar check says what is needed.")
            }
            let source = GoogleSource(login: login, client: account.client, now: account.now, clock: account.clock)
            return (source, GoogleWriter(source, clock: account.clock))
        case .calDAV(let owner):
            let login: CalDAVLogin?
            do { login = try await blocking { try folder.password.login(for: owner) } } catch { throw CommandProblem("\(error)") }
            guard let login else { throw missing }
            let source = account.source(login)
            return (source, CalDAVWriter(source, clock: account.clock, now: account.now))
        }
    }

    /// Makes a change that the owner approved.
    func make(_ id: ChangeID) async throws -> ChangeDesk.Report? { try await desk?.make(id, through: writer) }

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
