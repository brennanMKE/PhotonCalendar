import AuditLog
import CalDAV
package import CalendarCore
import GoogleCalendar
package import HTTPCore
import Synchronization
import ProviderHTTP

/// The owner's account at the provider, as the folder describes it.
package struct Account: Sendable {
    package let folder: OwnFolder
    package let configuration: Configuration
    let client: ProviderClient
    let now: @Sendable () -> Instant
    /// For pauses before the provider is asked again.
    let clock: any Clock<Duration>

    init(
        folder: OwnFolder, configuration: Configuration, client: ProviderClient, now: @escaping @Sendable () -> Instant,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.clock = clock
        self.folder = folder
        self.configuration = configuration
        self.client = client
        self.now = now
    }

    /// Reads the configuration. Nothing is sent to the provider yet.
    package init(folder path: String, now: @escaping @Sendable () -> Instant) async throws {
        let folder = OwnFolder(path), check: ConfigurationCheck
        do { check = try await blocking { try folder.check() } } catch { throw CommandProblem("The folder can't be used: \(error)") }
        guard let configuration = check.configuration else {
            throw CommandProblem("\(OwnFolder.configurationName) has mistakes. Run: photoncalendar check <folder>")
        }
        guard let client = ProviderClient.overHTTPS() else { throw CommandProblem("This system can't make HTTPS connections yet. See issue #0055.") }
        self.init(folder: folder, configuration: configuration, client: client, now: now)
    }

    /// Closes the connections.
    package func close() async { await client.close() }

    package func signOut() async throws {
        if case .calDAV = configuration.provider {
            let wasThere: Bool
            do { wasThere = try await whenFree { [folder] () throws(CalDAVLoginError) in try folder.password.remove() } } catch { throw CommandProblem("\(error)") }
            guard wasThere else { throw CommandProblem("Nobody is signed in.") }
            return
        }
        let login: GoogleLogin?
        do { login = try await blocking { [folder, configuration] in try folder.logins.login(for: configuration.loginName) } } catch { throw CommandProblem("\(error)") }
        guard let login else { throw CommandProblem("Nobody is signed in.") }
        do { try await GoogleSignInHost(client: client).revoke(login) } catch {
            throw CommandProblem("Google can't be reached, so the login is still valid and was kept. Try again.")
        }
        do { try await whenFree { [folder] () throws(LoginFileError) in try folder.logins.remove(login.account) } } catch {
            throw CommandProblem("The login has ended at Google, but is still in the file: \(error)")
        }
    }
}

/// One attempt to sign in. It is also what the browser is sent back to, so it has to be served on 127.0.0.1.
///
/// It takes the first answer that belongs to it, and tells others nothing.
package final class SignInAttempt: HTTPHandler {
    static let path = "/signed-in"

    private let account: Account
    private let app: GoogleApp
    private let attempt = Mutex<GoogleSignIn?>(nil)
    private let results = BoundedAsyncQueue<Result<Secret, SignInError>>(capacity: 1)

    package init(_ account: Account, secret: String) throws(CommandProblem) {
        guard case .google(let google) = account.configuration.provider, let app = GoogleApp(id: google.appID, secret: secret) else { throw CommandProblem("The client secret can't be right.") }
        self.account = account
        self.app = app
    }

    /// Begins, and returns the address of Google's page.
    /// - Parameter port: where this is served.
    package func start(port: UInt16) -> String {
        let signIn = GoogleSignIn(app: app, scopes: account.configuration.scopes, returnAddress: "http://127.0.0.1:\(port)\(Self.path)")
        attempt.withLock { $0 = signIn }
        return signIn.page
    }

    /// Ends the wait for an answer.
    package func giveUp() { results.finish() }

    /// Waits until the browser comes back. After that it needn't be served any more.
    package func answer() async throws -> Answer {
        guard let result = await results.next(), let attempt = attempt.withLock({ $0 }) else {
            throw CommandProblem("Nobody answered on Google's page in time. Try again.")
        }
        do throws(SignInError) { return Answer(code: try result.get(), attempt: attempt, account: account) } catch { throw CommandProblem(Self.words(error)) }
    }

    package struct Answer: Sendable {
        fileprivate let code: Secret
        fileprivate let attempt: GoogleSignIn
        fileprivate let account: Account

        /// Gets the login from Google, and stores it if it is the right one.
        package func store() async throws {
            let host = GoogleSignInHost(client: account.client), login: GoogleLogin
            do {
                login = try await host.login(for: account.configuration.loginName, code: code, of: attempt)
            } catch {
                throw CommandProblem(SignInAttempt.words(error))
            }
            do {
                try await store(login)
            } catch {
                // Nobody would know of it otherwise.
                let problem = error
                do { try await host.revoke(login) } catch {
                    throw CommandProblem("\(problem) It is still valid at Google: remove your app at https://myaccount.google.com/connections")
                }
                throw problem
            }
        }

        private func store(_ login: GoogleLogin) async throws(CommandProblem) {
            let owner: EmailAddress
            do {
                owner = try await GoogleSource(login: login, client: account.client, now: account.now).account()
            } catch {
                throw CommandProblem("Google accepted the login, but didn't say whose it is (\(error)). It wasn't stored.")
            }
            guard owner == account.configuration.account else {
                throw CommandProblem("You signed in with another account than the one in \(OwnFolder.configurationName). That login wasn't stored.")
            }
            do { try await whenFree { [folder = account.folder] () throws(LoginFileError) in try folder.logins.store(login) } } catch {
                throw CommandProblem("The login wasn't stored: \(error).")
            }
        }
    }

    package func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        guard request.method == .get, request.string(of: request.path) == Self.path else { return Self.page(404, "There is nothing here.") }
        let query = request.string(of: request.query)
        let result = attempt.withLock { attempt -> Result<Secret, SignInError>? in
            guard attempt != nil else { return nil }
            do throws(SignInError) { return .success(try attempt!.code(from: query)) } catch { return error == .notThisSignIn ? nil : .failure(error) }
        }
        guard let result else { return Self.page(400, "This isn't the answer to the current sign-in.") }
        _ = results.trySend(result)
        results.finish()
        return Self.page(200, "Go back to the terminal. It says whether it worked. You can close this page.")
    }

    fileprivate static func words(_ error: SignInError) -> String {
        switch error {
        case .notThisSignIn, .refused: "Google refused the login. Check the client ID and the client secret, and try again."
        case .denied: "The login was refused on Google's page."
        case .otherScopes: "Google allowed something else than was asked for. Try again, and tick everything on Google's page."
        case .unavailable: "Google can't be reached. Try again."
        case .unreadable: "Google's answer wasn't understood."
        }
    }

    private static func page(_ status: Int, _ words: String) -> HTTPResponse {
        var response = HTTPResponse(status: HTTPStatus(code: status))
        // The address has the code in it.
        for (name, value) in [("Content-Type", "text/plain; charset=utf-8"), ("Cache-Control", "no-store"), ("Referrer-Policy", "no-referrer"),
                              ("X-Content-Type-Options", "nosniff")] {
            response.headers.append(name: name, value: value)
        }
        response.body = .bytes(ByteBuffer(bytes: "PhotonCalendar: \(words)\n".utf8))
        return response
    }
}
