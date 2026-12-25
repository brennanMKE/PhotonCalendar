package import AuditLog
import CalendarCore
import HTTPCore
import JSON
package import ProviderHTTP

/// What a login may do at Google. Each allows only what its name says.
package enum GoogleScope: String, Sendable, Hashable, CaseIterable, Comparable {
    case calendarList = "https://www.googleapis.com/auth/calendar.calendarlist.readonly"
    case freeBusy = "https://www.googleapis.com/auth/calendar.freebusy"
    case readEvents = "https://www.googleapis.com/auth/calendar.events.readonly"
    case changeEvents = "https://www.googleapis.com/auth/calendar.events"

    package static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// The app that the owner registered at Google. Its secret isn't really one, because it is part of an app, but it is
/// kept like one.
package struct GoogleApp: Sendable, Equatable {
    package let id: String
    package let secret: Secret

    /// Nil if one of them can't be right.
    package init?(id: String, secret: String) {
        guard Secret(id) != nil, let secret = Secret(secret) else { return nil }
        self.id = id
        self.secret = secret
    }
}

/// The login of one account: lets whoever has it use the calendar until the owner takes it away at Google.
package struct GoogleLogin: Sendable, Equatable {
    package let account: String
    package let app: GoogleApp
    package let scopes: Set<GoogleScope>
    let refreshToken: Secret

    init(account: String, app: GoogleApp, scopes: Set<GoogleScope>, refreshToken: Secret) {
        self.account = account
        self.app = app
        self.scopes = scopes
        self.refreshToken = refreshToken
    }
}

package enum LoginFileError: PrivateFileUserError, Sendable, Hashable, CustomStringConvertible {
    case file(PrivateFileError)
    /// Nobody hears where, because the text there may be a secret.
    case damaged

    package var isInUse: Bool { self == .file(.inUse) }

    package var description: String {
        switch self {
        case .file(let problem): "the file with the logins can't be used: \(problem)"
        case .damaged: "the file with the logins is damaged. Remove it, and sign in again"
        }
    }
}

/// The logins of all accounts, in the file `logins`. Every call blocks.
package struct LoginFile: Sendable {
    package static let name = "logins"
    private let file: PrivateFile

    package init(folder: String, calls: any FileCalls = SystemFileCalls()) {
        file = PrivateFile(folder: folder, name: Self.name, limit: 256 * 1024, calls: calls)
    }

    /// Nil if there is none for this account.
    package func login(for account: String) throws(LoginFileError) -> GoogleLogin? { try read().first { $0.account == account } }

    /// Stores a login in place of an older one of the same account.
    package func store(_ login: GoogleLogin) throws(LoginFileError) {
        try change { $0.removeAll { $0.account == login.account }; $0.append(login) }
    }

    package func remove(_ account: String) throws(LoginFileError) { try change { $0.removeAll { $0.account == account } } }

    private func read() throws(LoginFileError) -> [GoogleLogin] {
        let bytes: [UInt8]?
        do { bytes = try file.read() } catch { throw .file(error) }
        return try Self.logins(in: bytes)
    }

    private func change(_ edit: (inout [GoogleLogin]) -> Void) throws(LoginFileError) {
        let result: Result<Void, LoginFileError>
        do throws(PrivateFileError) {
            result = try file.change { bytes throws(LoginFileError) in
                var logins = try Self.logins(in: bytes)
                edit(&logins)
                return Self.text(logins)
            }
        } catch {
            throw .file(error)
        }
        try result.get()
    }

    private static func text(_ logins: [GoogleLogin]) -> [UInt8] {
        let list = logins.map { login in
            [
                "account": .string(login.account), "appID": .string(login.app.id), "appSecret": .string(login.app.secret.reveal()),
                "refreshToken": .string(login.refreshToken.reveal()), "scopes": .array(login.scopes.sorted().map { .string($0.rawValue) }),
            ] as JSONOutput
        }
        let bytes = (["version": .integer(1), "logins": .array(list)] as JSONOutput).bytes
        return bytes.withReadableSpan { span in span.indices.map { span[$0] } } + [0x0A]
    }

    private static func logins(in bytes: [UInt8]?) throws(LoginFileError) -> [GoogleLogin] {
        guard let bytes else { return [] }
        guard let value = try? GoogleJSON.read(ByteBuffer(bytes: bytes)), value["version"] == .integer(1), let list = value.list("logins") else {
            throw .damaged
        }
        var logins: [GoogleLogin] = []
        for entry in list {
            guard let account = entry.text("account"), !logins.contains(where: { $0.account == account }),
                  let app = GoogleApp(id: entry.text("appID") ?? "", secret: entry.text("appSecret") ?? ""),
                  let token = entry.text("refreshToken").flatMap(Secret.init), let names = entry.list("scopes")
            else { throw .damaged }
            let scopes = names.compactMap { name -> GoogleScope? in
                if case .string(let bytes) = name.content { GoogleScope(rawValue: String(decoding: bytes, as: UTF8.self)) } else { nil }
            }
            guard scopes.count == names.count else { throw .damaged }
            logins.append(GoogleLogin(account: account, app: app, scopes: Set(scopes), refreshToken: token))
        }
        return logins
    }
}
