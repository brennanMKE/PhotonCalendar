import AgentInterface
import AuditLog
import GoogleCalendar
import HTTPCore

/// `photoncalendar serve <folder>`: the calendar at Google, with the roles and keys of the configuration.
package struct Serving: Sendable {
    package let calendar: PhotonCalendar
    private let audit: AuditLog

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
        let reader = CalendarReader(
            setup: configuration.setup, source: GoogleSource(login: login, client: account.client, now: account.now), now: account.now, roles: { roles[$0] },
            record: { record async throws(AuditLogError) in try await audit.record(record) })
        calendar = try PhotonCalendar(service: CalendarService(tokens: tokens, reader: reader))
    }

    /// Runs `body` while the audit log is written. It isn't called if the log can't be.
    package func whileRecording(_ body: () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await audit.run() }
            // Ends the log only after everything that records.
            defer { group.cancelAll() }
            do { try await audit.check() } catch { throw CommandProblem("The audit log can't be written: \(error)") }
            try await body()
        }
    }
}
