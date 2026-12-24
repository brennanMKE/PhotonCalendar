import AgentInterface
import AuditLog
import CalendarCore
import CalendarTestSupport
import Foundation
import HTTP1
import HTTPClient
import HTTPCore
import HTTPServer
import NetworkTransport
import Synchronization
import Testing

@testable import GoogleCalendar
@testable import PhotonCalendar
@testable import PhotonCalendarCommand

private let now = Instant(secondsSince1970: 1_811_900_000)
private let agentKey = AgentToken.random()

private let text = """
    {"version": 1, "port": 0, "timeZone": "Europe/Berlin", "google": {"account": "alex@example.com", "appID": "app-1"},
     "calendars": {"personal": "alex@example.com"}, "knownPeople": [],
     "roles": {"reader": {"actions": ["availability", "read"], "calendars": ["personal"], "daysBack": 7, "daysAhead": 60}},
     "agents": {"helper": {"role": "reader", "keys": [{"id": "helper-1", "sha256": "\(agentKey.hash)"}]}}}
    """

/// One request to a server on this computer. Returns the status and the body.
private func request(_ method: HTTPMethod, port: UInt16, _ target: String, headers: [(String, String)] = [], body: String? = nil) async throws -> (Int, String) {
    let client = HTTPClient(endpoint: .tcp(host: "127.0.0.1", port: port))
    var fields = HTTPFields()
    fields.append(name: "Host", value: "127.0.0.1:\(port)")
    for (name, value) in headers { fields.append(name: name, value: value) }
    let message = if let body {
        HTTPClientRequest(method: method, path: target, headers: fields, body: .bytes(ByteBuffer(bytes: body.utf8)))
    } else {
        HTTPClientRequest(method: method, path: target, headers: fields)
    }
    let response = try await client.send(message), bytes = response.body
    await client.close()
    return (Int(response.status.code), bytes.readableView.string(in: bytes))
}

@Suite(.timeLimit(.minutes(1))) struct CommandTests {
    private let google = ScriptedGoogle()
    private let configuration: Configuration

    init() throws {
        configuration = try #require(Configuration.check(Array(text.utf8)).configuration)
        let owner = #"{"email":"alex@example.com","self":true}"#
        google.add(calendar: "alex@example.com", isMain: true, [
            .init(id: "lunch", start: Instant(secondsSince1970: 1_811_910_000), end: Instant(secondsSince1970: 1_811_913_600), json: """
                {"id":"lunch","etag":"1","status":"confirmed","summary":"Lunch","creator":\(owner),"organizer":\(owner),\
                "start":{"dateTime":"\(InternetTime.text(Instant(secondsSince1970: 1_811_910_000), in: .utc)!)"},\
                "end":{"dateTime":"\(InternetTime.text(Instant(secondsSince1970: 1_811_913_600), in: .utc)!)"}}
                """),
        ])
    }

    /// A folder of its own, and a client that takes the scripted Google for the real one.
    private func run(_ body: (OwnFolder, ProviderClient) async throws -> Void) async throws {
        let path = FileManager.default.temporaryDirectory.path + "/command-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: path) }
        let server = Server(listeners: [try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))], protocols: [HTTP1()], handler: google)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            let port = try #require(try await server.waitUntilRunning().first).port
            let client = ProviderClient { _ in .tcp(host: "127.0.0.1", port: port) }
            try await body(OwnFolder(path), client)
            await client.close()
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    private func account(_ folder: OwnFolder, _ client: ProviderClient, _ other: Configuration? = nil) -> Account {
        Account(folder: folder, configuration: other ?? configuration, client: client, now: { now })
    }

    /// Signs in with a browser that does what `visit` says once Google's page is shown.
    private func signIn(
        _ account: Account, patience: Duration = .seconds(50), visit: @escaping @Sendable (_ page: String, _ port: UInt16) async throws -> Void
    ) async throws {
        let pages = AsyncStream<String>.makeStream()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await page in pages.stream {
                    let encoded = try #require(page.split(separator: "redirect_uri=http%3A%2F%2F127.0.0.1%3A").last?.prefix { $0.isNumber })
                    try await visit(page, try #require(UInt16(encoded)))
                }
            }
            defer { pages.continuation.finish() }
            try await PhotonCalendarCommand.signIn(to: account, secret: "app-secret", patience: patience) { pages.continuation.yield($0) }
        }
    }

    private func problem(_ body: () async throws -> Void) async -> String {
        do { try await body() } catch { return "\(error)" }
        return ""
    }

    // MARK: Signing in

    @Test func signingInAndOut() async throws {
        try await run { folder, client in
            try await signIn(account(folder, client)) { [google] page, port in
                // What doesn't belong to it changes nothing.
                let strange = try await request(.get, port: port, "/signed-in?state=x&code=c")
                let other = try await request(.get, port: port, "/")
                #expect(strange.0 == 400 && other.0 == 404)
                let answer = try await request(.get, port: port, "/signed-in?" + (try #require(google.allow(page: page))))
                #expect(answer.0 == 200 && !answer.1.contains("code-1"))
            }
            let login = try #require(try configuration.login(in: folder))
            #expect(login.scopes == configuration.scopes)
            #expect(try folder.logins.login(for: "alex@example.com") == login)

            try await account(folder, client).signOut()
            let stored = try configuration.login(in: folder)
            #expect(stored == nil && google.seen.last?.path == "/revoke")
            let again = await problem { try await account(folder, client).signOut() }
            #expect(again == "Nobody is signed in.")
        }
    }

    @Test func anotherAccountIsRefused() async throws {
        let other = try #require(Configuration.check(Array(text.replacing("alex@", with: "sam@").utf8)).configuration)
        try await run { folder, client in
            let words = await problem {
                try await signIn(account(folder, client, other)) { [google] page, port in
                    _ = try await request(.get, port: port, "/signed-in?" + (try #require(google.allow(page: page))))
                }
            }
            #expect(words.contains("another account"))
            let stored = try other.login(in: folder)
            #expect(stored == nil && google.seen.last?.path == "/revoke")
        }
    }

    /// If the login can't be stored, it mustn't live on at Google.
    @Test func aLoginThatIsNotStoredIsEnded() async throws {
        try await run { folder, client in
            let words = await problem {
                try await signIn(account(folder, client)) { [google] page, port in
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
                    _ = try await request(.get, port: port, "/signed-in?" + (try #require(google.allow(page: page))))
                }
            }
            #expect(words.contains("wasn't stored") && google.seen.last?.path == "/revoke")
        }
    }

    @Test func sayingNoAndNotAnswering() async throws {
        try await run { folder, client in
            let no = await problem {
                try await signIn(account(folder, client)) { page, port in
                    let state = try #require(page.split(separator: "&state=").last?.prefix { $0 != "&" })
                    _ = try await request(.get, port: port, "/signed-in?error=access_denied&state=\(state)")
                }
            }
            #expect(no.contains("refused on Google's page"))
            let late = await problem { try await signIn(account(folder, client), patience: .milliseconds(20)) { _, _ in } }
            #expect(late.contains("in time") && google.seen.isEmpty)
        }
    }

    // MARK: Serving

    private func login(_ scopes: Set<GoogleScope>) -> GoogleLogin {
        GoogleLogin(account: "alex@example.com", app: GoogleApp(id: "app-1", secret: "s")!, scopes: scopes, refreshToken: Secret("refresh-1")!)
    }

    @Test func serving() async throws {
        try await run { folder, client in
            try folder.logins.store(login(configuration.scopes))
            let serving = try await Serving(account(folder, client)) { _ in }
            let server = Server(listeners: [try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))], protocols: [HTTP1()]) {
                serving.calendar
                NotFoundHandler()
            }
            try await serving.whileRecording {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await server.run() }
                    defer { group.cancelAll() }
                    let port = try #require(try await server.waitUntilRunning().first).port
                    let call = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_events","arguments":{"calendars":["personal"],"from":"2027-06-01","to":"2027-06-05"}}}"#
                    func ask(_ key: String) async throws -> (Int, String) {
                        try await request(.post, port: port, "/calendar/mcp", headers: [
                            ("Authorization", "Bearer \(key)"), ("Content-Type", "application/json"), ("Accept", "application/json, text/event-stream"),
                            ("MCP-Protocol-Version", "2025-11-25"),
                        ], body: call)
                    }
                    let good = try await ask(agentKey.reveal()), bad = try await ask(AgentToken.random().reveal())
                    #expect(good.0 == 200 && good.1.contains("Lunch") && !good.1.contains("alex@"), "\(good)")
                    #expect(bad.0 == 401)
                    server.requestShutdown()
                    try await group.waitForAll()
                }
            }
            let log = try String(contentsOfFile: folder.path + "/audit.jsonl", encoding: .utf8)
            #expect(log.split(separator: "\n").count == 1 && log.contains("helper") && !log.contains("Lunch"))
        }
    }

    @Test func whatServingNeeds() async throws {
        try await run { folder, client in
            func problem(_ login: GoogleLogin?) async -> String {
                await self.problem {
                    if let login { try folder.logins.store(login) }
                    let serving = try await Serving(account(folder, client)) { _ in }
                    try await serving.whileRecording { Issue.record("It started.") }
                }
            }
            #expect(await problem(nil).contains("Nobody has signed in"))
            #expect(await problem(login([.calendarList, .freeBusy])).contains("Sign in again"))
            try FileManager.default.createDirectory(atPath: folder.path + "/audit.jsonl", withIntermediateDirectories: false)
            #expect(await problem(login(configuration.scopes)).contains("The audit log can't be written"))
            #expect(google.seen.isEmpty)
        }
    }

    @Test func commandLines() {
        typealias Command = PhotonCalendarCommand.Command
        #expect(Command(["serve", "--port", "0"]) == .tryOut(port: 0) && Command(["serve", "x"]) == .serve(folder: "x"))
        #expect(Command(["sign-in", "x"]) == .signIn(folder: "x") && Command(["sign-out", "x"]) == .signOut(folder: "x"))
        for wrong in [[], ["serve"], ["serve", "--prot"], ["check"], ["check", ""], ["key", "x"], ["serve", "a", "b"], ["serve", "--port", "65536"]] {
            #expect(Command(wrong) == nil, "\(wrong)")
        }
    }
}
