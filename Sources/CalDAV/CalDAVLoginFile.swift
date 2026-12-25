package import AuditLog
package import CalendarCore
import HTTPCore
import JSON

/// Whose password belongs to which server.
package struct CalDAVAccount: Sendable, Equatable {
    package let server: CalDAVServer
    /// The owner's address.
    package let account: EmailAddress
    /// The name for signing in. Often it is the address.
    package let user: String

    /// Nil if the name can't be one.
    package init?(server: CalDAVServer, account: EmailAddress, user: String) {
        guard 1...256 ~= user.utf8.count, !user.utf8.contains(UInt8(ascii: ":")), user.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
        self.server = server
        self.account = account
        self.user = user
    }

    /// Written with the password, so that it is never sent to another server after a change of the configuration.
    fileprivate var binding: JSONOutput {
        ["host": .string(server.host.name), "port": .integer(Int64(server.host.port)), "account": .string(account.text.untrustedValue), "user": .string(user)]
    }
}

package enum CalDAVLoginError: PrivateFileUserError, Sendable, Hashable, CustomStringConvertible {
    case file(PrivateFileError)
    /// Nobody hears where, because the text there may be a secret.
    case damaged

    package var isInUse: Bool { self == .file(.inUse) }

    package var description: String {
        switch self {
        case .file(let problem): "the file with the password can't be used: \(problem)"
        case .damaged: "the file with the password is damaged. Remove it, and sign in again"
        }
    }
}

/// The password for a CalDAV server, in the file `caldav-login`. Every call blocks.
package struct CalDAVLoginFile: Sendable {
    package static let name = "caldav-login"
    private let file: PrivateFile

    package init(folder: String, calls: any FileCalls = SystemFileCalls()) {
        file = PrivateFile(folder: folder, name: Self.name, limit: 64 * 1024, calls: calls)
    }

    /// Nil if there is none for exactly this account at this server.
    package func login(for account: CalDAVAccount) throws(CalDAVLoginError) -> CalDAVLogin? {
        let bytes: [UInt8]?
        do { bytes = try file.read() } catch { throw .file(error) }
        guard let bytes else { return nil }
        guard let value = ByteBuffer(bytes: bytes).withReadableSpan({ try? JSONReader.read($0).value }), value["version"] == .integer(1) else { throw .damaged }
        guard let entry = value.member("login") else { return nil }
        guard let host = entry.text("host"), case .integer(let port)? = entry["port"], let address = entry.text("account"), let user = entry.text("user"),
              let password = entry.text("password")
        else { throw .damaged }
        guard host == account.server.host.name, port == account.server.host.port, address == account.account.text.untrustedValue, user == account.user else { return nil }
        guard let login = CalDAVLogin(account, password: password) else { throw .damaged }
        return login
    }

    /// Stores it in place of any other.
    package func store(password: String, for account: CalDAVAccount) throws(CalDAVLoginError) {
        guard case .object(let members) = account.binding else { return }
        try write(["version": .integer(1), "login": .object(members + [.init("password", .string(password))])])
    }

    /// Whether there was one, for whatever account.
    package func remove() throws(CalDAVLoginError) -> Bool {
        let bytes: [UInt8]?
        do { bytes = try file.read() } catch { throw .file(error) }
        guard let bytes else { return false }
        try write(["version": .integer(1)])
        return ByteBuffer(bytes: bytes).withReadableSpan({ try? JSONReader.read($0).value })?.member("login") != nil
    }

    private func write(_ value: JSONOutput) throws(CalDAVLoginError) {
        do { try file.replace(with: value.bytes.withReadableSpan { span in span.indices.map { span[$0] } } + [0x0A]) } catch { throw .file(error) }
    }
}
