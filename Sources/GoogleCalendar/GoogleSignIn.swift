import CalendarCore
import HTTPCore
import JSON
package import ProviderHTTP

package enum SignInError: Error, Sendable, Hashable {
    /// The answer doesn't belong to this sign-in, or came a second time.
    case notThisSignIn
    /// The owner said no, or Google did.
    case denied
    /// The owner didn't allow everything that was asked for, or Google allowed something else.
    case otherScopes
    /// Google refused the exchange.
    case refused
    case unavailable
    case unreadable
}

/// One attempt to sign in, as RFC 8252 describes it for programs on the owner's own computer: the browser shows
/// Google's page, and Google sends it back to an address on this computer.
///
/// `state` ties the answer to this attempt, and PKCE (RFC 7636) makes a code useless to whoever else sees it. Both are
/// new for each attempt.
package struct GoogleSignIn: Sendable {
    static let issuer = "https://accounts.google.com"

    package let app: GoogleApp
    package let scopes: Set<GoogleScope>
    /// Such as `http://127.0.0.1:50123/signed-in`.
    package let returnAddress: String
    let state: String
    let verifier: String
    private var isAnswered = false

    package init(app: GoogleApp, scopes: Set<GoogleScope>, returnAddress: String) {
        self.app = app
        self.scopes = scopes
        self.returnAddress = returnAddress
        state = Self.random()
        verifier = Self.random()
    }

    private static func random() -> String {
        var system = SystemRandomNumberGenerator()
        return Base64.encodeForURL(SHA256.bytes(.random(in: 0 ... .max, using: &system)))
    }

    /// The page to open in the browser.
    package var page: String {
        let challenge = Base64.encodeForURL(SHA256.bytes(SHA256.digest(Array(verifier.utf8))))
        return "\(Self.issuer)/o/oauth2/v2/auth?" + Self.form([
            ("client_id", app.id), ("redirect_uri", returnAddress), ("response_type", "code"), ("scope", scopes.sorted().map(\.rawValue).joined(separator: " ")),
            ("state", state), ("code_challenge", challenge), ("code_challenge_method", "S256"),
            // For a login that lasts, also if the owner signed in before.
            ("access_type", "offline"), ("prompt", "consent"),
        ])
    }

    static func form(_ fields: [(String, String)]) -> String {
        fields.map { "\($0.0)=\(ProviderRequest.encoded($0.1))" }.joined(separator: "&")
    }

    /// Takes the code out of the address that the browser was sent back to. Only the first answer that belongs to this
    /// attempt counts. Others don't end it, because any page can open that address.
    package mutating func code(from query: String) throws(SignInError) -> Secret {
        guard !isAnswered, let fields = Self.fields(of: query), fields["state"] == state else { throw .notThisSignIn }
        // Google names itself, so that the answer of another service can't be passed off as its own (RFC 9207).
        guard fields["iss"] == nil || fields["iss"] == Self.issuer else { throw .notThisSignIn }
        isAnswered = true
        guard fields["error"] == nil else { throw .denied }
        guard let code = fields["code"].flatMap(Secret.init) else { throw .unreadable }
        return code
    }

    /// Nil if a name comes twice or something isn't encoded properly.
    static func fields(of query: String) -> [String: String]? {
        guard query.utf8.count <= 16 * 1024 else { return nil }
        var fields: [String: String] = [:]
        for part in query.utf8.split(separator: UInt8(ascii: "&")) {
            let sides = part.split(separator: UInt8(ascii: "="), maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = decoded(sides[0]), let value = decoded(sides.count == 2 ? sides[1] : sides[0].prefix(0)) else { return nil }
            guard fields.updateValue(value, forKey: name) == nil else { return nil }
        }
        return fields
    }

    private static func decoded(_ part: Substring.UTF8View) -> String? {
        var bytes: [UInt8] = [], rest = part[...]
        func digit(_ byte: UInt8?) -> UInt8? { byte.flatMap { Character(UnicodeScalar($0)).hexDigitValue }.map(UInt8.init) }
        while let byte = rest.popFirst() {
            switch byte {
            case UInt8(ascii: "+"): bytes.append(0x20)
            case UInt8(ascii: "%"):
                guard let high = digit(rest.popFirst()), let low = digit(rest.popFirst()) else { return nil }
                bytes.append(high << 4 | low)
            default: bytes.append(byte)
            }
        }
        return String(validating: bytes, as: UTF8.self)
    }
}

/// A token that Google's API accepts for about an hour.
struct AccessToken: Sendable, Equatable {
    let secret: Secret
    /// Seconds from when it was asked for.
    let lifetime: Int
}

/// Google's host for logins.
package struct GoogleSignInHost: Sendable {
    private let connection: any ProviderConnection

    init(connection: any ProviderConnection) { self.connection = connection }
    package init(client: ProviderClient) { connection = client }

    /// Turns the code into a login. Google accepts a code once.
    package func login(for account: String, code: Secret, of signIn: GoogleSignIn) async throws(SignInError) -> GoogleLogin {
        let answer = try await post("/token", [
            ("grant_type", "authorization_code"), ("code", code.reveal()), ("client_id", signIn.app.id), ("client_secret", signIn.app.secret.reveal()),
            ("redirect_uri", signIn.returnAddress), ("code_verifier", signIn.verifier),
        ])
        guard answer.text("token_type")?.lowercased() == "bearer", let token = answer.text("refresh_token").flatMap(Secret.init),
              let granted = answer.text("scope")
        else { throw .unreadable }
        // The owner can untick some on Google's page. More than asked for must not happen either: what can only read
        // must not get a login that can do more.
        guard Set(granted.split(separator: " ").map(String.init)) == Set(signIn.scopes.map(\.rawValue)) else { throw .otherScopes }
        return GoogleLogin(account: account, app: signIn.app, scopes: signIn.scopes, refreshToken: token)
    }

    func accessToken(for login: GoogleLogin) async throws(SignInError) -> AccessToken {
        let answer = try await post("/token", [
            ("grant_type", "refresh_token"), ("refresh_token", login.refreshToken.reveal()), ("client_id", login.app.id),
            ("client_secret", login.app.secret.reveal()),
        ])
        guard answer.text("token_type")?.lowercased() == "bearer", let token = answer.text("access_token").flatMap(Secret.init),
              case .integer(let lifetime) = answer["expires_in"], lifetime > 0
        else { throw .unreadable }
        return AccessToken(secret: token, lifetime: min(lifetime, 86_400))
    }

    /// Ends the login at Google. It is fine if it had ended before.
    package func revoke(_ login: GoogleLogin) async throws(SignInError) {
        do { _ = try await send("/revoke", [("token", login.refreshToken.reveal())]) } catch {
            guard error == .refused else { throw error }
        }
    }

    private func post(_ path: String, _ fields: [(String, String)]) async throws(SignInError) -> JSONValue {
        let body = try await send(path, fields)
        do { return try GoogleJSON.read(body) } catch { throw .unreadable }
    }

    private func send(_ path: String, _ fields: [(String, String)]) async throws(SignInError) -> ByteBuffer {
        var request = ProviderRequest(.post, path)
        request.contentType = "application/x-www-form-urlencoded"
        request.body = ByteBuffer(bytes: GoogleSignIn.form(fields).utf8)
        let answer: ProviderAnswer
        do { answer = try await connection.send(request, to: .signIn) } catch { throw error == .unreadable ? .unreadable : .unavailable }
        switch answer.status {
        case 200: return answer.body
        // `invalid_grant` and the like: the login or the code isn't accepted.
        case 400, 401, 403: throw .refused
        default: throw .unavailable
        }
    }
}

/// Gets an access token when one is needed, and keeps it until shortly before it ends. It is never written down.
actor AccessTokens {
    private let login: GoogleLogin
    private let host: GoogleSignInHost
    private let now: @Sendable () -> Instant
    private var current: (token: AccessToken, ends: Instant)?

    init(login: GoogleLogin, host: GoogleSignInHost, now: @escaping @Sendable () -> Instant) {
        self.login = login
        self.host = host
        self.now = now
    }

    /// - Parameter refused: a token that the API didn't accept.
    func token(insteadOf refused: Secret? = nil) async throws(SourceError) -> Secret {
        let time = now()
        if let current, time < current.ends, current.token.secret != refused { return current.token.secret }
        do {
            let token = try await host.accessToken(for: login)
            current = (token, Instant(secondsSince1970: time.secondsSince1970 + max(0, token.lifetime - 60)))
            return token.secret
        } catch {
            current = nil
            switch error {
            case .refused, .denied, .otherScopes, .notThisSignIn: throw .loginRefused
            case .unavailable: throw .unavailable
            case .unreadable: throw .unreadable
            }
        }
    }
}
