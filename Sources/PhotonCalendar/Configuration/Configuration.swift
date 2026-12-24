// Follows PhotonMail's Sources/PhotonMail/Configuration/MailConfiguration.swift at 6f7f440.

package import AgentInterface
package import AuditLog
package import CalDAV
package import CalendarCore
package import Changes
package import GoogleCalendar
import HTTPCore
package import Policy

/// Which agents may do what with which calendars, from the owner's file. docs/CONFIGURATION.md describes it.
///
/// It exists only if the whole file is right. It holds no secrets.
package struct Configuration: Sendable, Equatable {
    /// The only version of the file so far.
    package static let version = 1

    package struct Google: Sendable, Equatable {
        /// The address of the login, which is also the id of its main calendar.
        package let account: EmailAddress
        package let appID: String
    }

    package enum Provider: Sendable, Equatable {
        case google(Google)
        case calDAV(CalDAVAccount)
    }

    package struct Agent: Sendable, Equatable {
        package let name: String
        package let role: Role
        /// Those that work. They are hashes, so they are no secret.
        package let keys: [StoredToken]
        /// The ids of those that don't work any more.
        package let revokedKeys: [String]
    }

    /// Where other computers are answered. A certificate for the names is needed too, see ``OwnFolder/httpsFiles()``.
    package struct HTTPS: Sendable, Equatable {
        /// An IPv4 or IPv6 address of this computer, in its usual form.
        package let address: String
        /// Those that agents use for this computer, in lower case. At least one.
        package let names: [String]
    }

    package let provider: Provider
    /// Where the owner's days begin and end.
    package let zone: Zone
    /// In the order of the file, as everything else.
    package let calendars: [CalendarSetup.Entry]
    /// Those at a CalDAV server that others can write to. Google says who made an event.
    package let othersWrite: Set<CalendarID>
    package let known: KnownPeople
    package let roles: [Role]
    package let agents: [Agent]
    /// On this computer only, unless there is ``https``. 0 picks a free one.
    package let port: UInt16
    /// If there is one, at least one agent has a key that works.
    package let https: HTTPS?

    /// The owner's address.
    package var account: EmailAddress {
        switch provider {
        case .google(let google): google.account
        case .calDAV(let account): account.account
        }
    }

    /// The account's name in the file with Google's logins.
    package var loginName: String { account.text.untrustedValue }

    package var setup: CalendarSetup { CalendarSetup(calendars: calendars, zone: zone, known: known) }

    /// Whether some agent may ask for changes. Otherwise nothing that changes events is even loaded.
    package var hasChanges: Bool { agents.contains { !$0.role.actions.isDisjoint(with: [.propose, .edit, .invite, .respond]) } }

    /// What a login at Google needs so that all agents can do what their roles allow, and no more.
    package var scopes: Set<GoogleScope> {
        var scopes: Set<GoogleScope> = [.calendarList]
        for agent in agents {
            if agent.role.actions.contains(.availability) { scopes.insert(.freeBusy) }
            if agent.role.actions.contains(.read) { scopes.insert(.readEvents) }
        }
        if hasChanges { scopes.insert(.changeEvents) }
        return scopes
    }

    /// The stored login at Google, if it was made with the app in the file.
    package func login(in folder: OwnFolder) throws(LoginFileError) -> GoogleLogin? {
        guard case .google(let google) = provider, let login = try folder.logins.login(for: loginName), login.app.id == google.appID else { return nil }
        return login
    }

    package static func check(_ bytes: [UInt8]) -> ConfigurationCheck {
        ByteBuffer(bytes: bytes).withReadableSpan { span in
            var reader = ConfigurationReader()
            let configuration = reader.read(span)
            return ConfigurationCheck(configuration: configuration, problems: reader.problems(in: span))
        }
    }
}

/// Something wrong with the file, or worth a look.
package struct ConfigurationProblem: Sendable, Equatable, CustomStringConvertible {
    package enum Severity: String, Sendable {
        /// The file can't be used.
        case error
        case warning
    }

    package let severity: Severity
    /// Counted from 1.
    package let line: Int
    /// Counted from 1, in Unicode code points.
    package let column: Int
    /// The keys that lead there, such as `roles.helper.actions[0]`. Empty for the whole file.
    package let path: String
    /// Safe to show. Never has the value of a key that looks like a secret.
    package let message: String

    package var description: String {
        "\(severity.rawValue): line \(line), column \(column)\(path.isEmpty ? "" : ", \(path)"): \(message)"
    }
}

/// What reading the file gave.
package struct ConfigurationCheck: Sendable, Equatable {
    /// `nil` exactly if there is an error.
    package let configuration: Configuration?
    /// In the order of the file.
    package let problems: [ConfigurationProblem]
}

/// The folder with everything that PhotonCalendar keeps: the configuration, the login and the audit log. Only its user
/// may open it. Every call blocks.
///
/// It is one folder, so that the limits on changes can't be started anew by moving only a part.
package struct OwnFolder: Sendable {
    package static let configurationName = "photoncalendar.json"

    package enum Problem: Error, Sendable, Hashable, CustomStringConvertible {
        case noConfiguration
        case alreadyThere
        /// Every zone in the file would look wrong.
        case noTimeZones
        case configuration(PrivateFileError)

        package var description: String {
            switch self {
            case .noConfiguration: "there is no \(OwnFolder.configurationName) in it"
            case .alreadyThere: "there is a \(OwnFolder.configurationName) in it already"
            case .noTimeZones: "this system has no data about time zones, or it is damaged; on Linux install the package tzdata"
            case .configuration(let problem): "\(OwnFolder.configurationName) can't be used: \(problem)"
            }
        }
    }

    package let path: String
    package init(_ path: String) { self.path = path }

    package var logins: LoginFile { LoginFile(folder: path) }
    package var password: CalDAVLoginFile { CalDAVLoginFile(folder: path) }
    package var ledger: ChangeLedger { ChangeLedger(folder: path) }

    /// A file to begin with, without agents. It never replaces one.
    package func createConfiguration() throws(Problem) {
        let text = """
            {
              "version": 1,
              "port": 8090,
              "timeZone": "\(Zone.current.name)",
              "google": {
                "account": "you@example.com",
                "appID": "the client ID of your app at Google"
              },
              "calendars": {},
              "knownPeople": [],
              "roles": {},
              "agents": {}
            }

            """
        let file = PrivateFile(folder: path, name: Self.configurationName, limit: 1024 * 1024)
        var isThere = false
        do {
            _ = try file.change { (old) throws(Never) in
                isThere = old != nil
                return isThere ? nil : Array(text.utf8)
            }
        } catch { throw .configuration(error) }
        if isThere { throw .alreadyThere }
    }

    /// **Only for the owner's own command.** An empty ledger has counted nothing, so nothing else may make one.
    package func createLedger() async throws(LedgerError) { try await ledger.create() }

    /// Stops all changes by agents. It needs no proof of who asks, because it only makes less possible. Going on needs the owner
    /// (#0028).
    package func stopChanges() async throws(LedgerError) { try await ledger.stop() }

    package func check() throws(Problem) -> ConfigurationCheck {
        guard Zone.hasData() else { throw .noTimeZones }
        let bytes: [UInt8]?
        do { bytes = try PrivateFile(folder: path, name: Self.configurationName, limit: 1024 * 1024).read() } catch { throw .configuration(error) }
        guard let bytes else { throw .noConfiguration }
        return Configuration.check(bytes)
    }

    package static let certificateName = "certificate.pem"
    package static let privateKeyName = "private-key.pem"

    /// What other computers need. The key is a secret, so never show this.
    package struct HTTPSFiles: Sendable, Equatable {
        /// In PEM form, the server's own first.
        package let certificate: [UInt8]
        package let privateKey: [UInt8]
    }

    package func httpsFiles() throws(CommandProblem) -> HTTPSFiles {
        func read(_ name: String) throws(CommandProblem) -> [UInt8] {
            let bytes: [UInt8]?
            do { bytes = try PrivateFile(folder: path, name: name, limit: 256 * 1024).read() } catch { throw CommandProblem("\(name): \(error)") }
            guard let bytes else { throw CommandProblem("there is no \(name) in the folder") }
            return bytes
        }
        return HTTPSFiles(certificate: try read(Self.certificateName), privateKey: try read(Self.privateKeyName))
    }

    /// What `photoncalendar check` prints. It changes nothing and connects to nothing.
    package func report() throws(Problem) -> CheckReport {
        let check = try check()
        guard let configuration = check.configuration else { return CheckReport(check, login: .missing) }
        switch configuration.provider {
        case .google:
            do { return CheckReport(check, login: try configuration.login(in: self).map { .stored($0.scopes) } ?? .missing) } catch {
                return CheckReport(check, login: .problem("\(error)"))
            }
        case .calDAV(let account):
            do { return CheckReport(check, login: try password.login(for: account) == nil ? .missing : .password) } catch {
                return CheckReport(check, login: .problem("\(error)"))
            }
        }
    }
}
