import AuditLog
import CalDAV
import CalendarCore
import HTTPCore

extension Account {
    func source(_ login: CalDAVLogin) -> CalDAVSource {
        CalDAVSource(login: login, connection: client, zone: configuration.zone, othersWrite: configuration.othersWrite, clock: clock, now: now)
    }

    /// Tries the password at the CalDAV server of the configuration, and stores it if it works.
    ///
    /// Returns the calendars there, as lines for the owner, who needs their ids for the configuration.
    package func signIn(password: String) async throws -> [String] {
        guard case .calDAV(let account) = configuration.provider else { throw CommandProblem("The configuration doesn't name a CalDAV server.") }
        guard let login = CalDAVLogin(account, password: password) else { throw CommandProblem("That can't be the password.") }
        let names: [(id: CalendarID, name: String?)]
        do { names = try await source(login).calendarNames() } catch {
            let words = switch error {
            case .loginRefused: "The server refused the user name or the password. It may want a password that is only for this program. Nothing was stored."
            case .refused: "The server says that the account in \(OwnFolder.configurationName) isn't yours, or it doesn't let you see your calendars. Nothing was stored."
            case .unavailable, .tooManyRequests, .cancelled: "The server can't be reached. Nothing was stored."
            case .unreadable: "That isn't the address of a CalDAV server, or its answer wasn't understood. Nothing was stored."
            }
            throw CommandProblem(words)
        }
        do { try await whenFree { [folder] () throws(CalDAVLoginError) in try folder.password.store(password: password, for: account) } } catch { throw CommandProblem("The password wasn't stored: \(error).") }
        return names.map { "\(ShownText.quoted($0.id.value))\($0.name.map { " is \(ShownText.quoted($0))" } ?? "")" }
    }
}
