import AgentInterface
import AuditLog
import CalendarCore
import CalendarTestSupport
import Foundation
import HTTP1
import HTTPClient
import HTTPCore
import HTTPServer
import JSON
import NetworkTransport
import Synchronization
import Testing
import ProviderHTTP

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

    /// Through the whole program: an event is added once, and a role without `edit` has no tool for it.
    @Test func changing() async throws {
        let editor = try #require(Configuration.check(Array(text.replacing(#"["availability", "read"]"#, with: #"["availability", "read", "edit"]"#).utf8)).configuration)
        let call = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"add_event","arguments":{"calendar":"personal","title":"Swim","start":"2027-06-04","end":"2027-06-04","key":"k"}}}"#
        try await run { folder, client in
            try folder.logins.store(login(editor.scopes))
            let missing = await problem { try await Serving(account(folder, client, editor)) { _ in }.whileRecording { Issue.record("It started.") } }
            #expect(missing.contains("create-ledger"))
            try await folder.createLedger()
            await #expect(throws: (any Error).self) { try await folder.createLedger() }
            for (configuration, isPossible) in [(editor, true), (self.configuration, false), (editor, true)] {
                let serving = try await Serving(account(folder, client, configuration)) { _ in }
                let server = Server(listeners: [try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))], protocols: [HTTP1()]) {
                    serving.calendar
                    NotFoundHandler()
                }
                try await serving.whileRecording {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask { try await server.run() }
                        defer { group.cancelAll() }
                        let port = try #require(try await server.waitUntilRunning().first).port
                        let answer = try await request(.post, port: port, "/calendar/mcp", headers: [
                            ("Authorization", "Bearer \(agentKey.reveal())"), ("Content-Type", "application/json"), ("Accept", "application/json, text/event-stream"),
                            ("MCP-Protocol-Version", "2025-11-25"),
                        ], body: call)
                        #expect(answer.1.contains(#"\"status\":\"done\""#) == isPossible && answer.1.contains("Unknown tool") != isPossible, "\(answer.1)")
                        server.requestShutdown()
                        try await group.waitForAll()
                    }
                }
                // Also after a restart, the same command made one event.
                #expect(google.eventIDs(in: "alex@example.com").count == 2 && google.calendarRequests.count { !$0.isReading } == 1)
            }
        }
    }

    /// The proof that ends milestone M2: whatever an agent sends to the tools that read, only requests that read arrive at
    /// Google.
    @Test func nothingButReading() async throws {
        #expect(configuration.scopes.allSatisfy { $0.rawValue.hasSuffix(".readonly") || $0 == .freeBusy })
        // A role with everything, so that nothing but the tools themselves is in the way.
        let everything = try #require(Configuration.check(Array(text.replacing(
            #"["availability", "read"]"#, with: #"["availability", "read", "propose", "edit", "invite", "respond"]"#).utf8)).configuration)
        func quoted(_ text: String) -> String { JSONOutput.string(text).bytes.withReadableSpan { span in String(decoding: span.indices.map { span[$0] }, as: UTF8.self) } }
        let texts = [
            "lunch", "personal", "primary", ".", "..", "../lunch", "lunch/move?destination=x", "lunch?sendUpdates=all", "%2e%2e", "lunch%2Fmove", "quickAdd", "import",
            "watch", "x\r\nDELETE /calendar/v3/calendars/a HTTP/1.1", "x&sendUpdates=all", "#", "\u{202E}", "2027-06-02", "2027-06-02T09:00", "2027-06-09", "09:00", "24:00", "",
            String(repeating: "x", count: 2000),
        ].map(quoted)
        let others = ["30", "0", "-1", "true", "null", "[]", "{}", #"["personal"]"#, #"["personal","personal"]"#, #"["..","primary"]"#]
        let usual: [CalendarTool: [String: String]] = [
            .listCalendars: [:], .findFreeTime: ["minutes": "30"], .listEvents: [:], .getEvent: ["calendar": #""personal""#, "event": #""lunch""#],
        ]
        var calls: [(tool: String, arguments: [String: String])] = []
        for tool in CalendarTool.allCases {
            let base = try #require(usual[tool])
            calls.append((tool.rawValue, base))
            // Each field with each value, and two that aren't there.
            for field in tool.fields.map({ "\($0.name)" }) + ["method", "sendUpdates"] {
                for value in texts + others { calls.append((tool.rawValue, base.merging([field: value]) { $1 })) }
            }
        }
        // They need more than that.
        for name in ["add_event", "remove_event", "propose_event", "events.delete", ".."] { calls.append((name, ["event": #""lunch""#])) }

        try await run { folder, client in
            let account = Account(folder: folder, configuration: everything, client: client, now: { now })
            try await folder.createLedger()
            try await signIn(account) { [google] page, port in
                let scopes = try #require(page.split(separator: "&scope=").last?.prefix { $0 != "&" }).split(separator: "%20")
                #expect(scopes.count == 4 && scopes.count { !$0.hasSuffix(".readonly") && !$0.hasSuffix("calendar.freebusy") } == 1, "\(scopes)")
                _ = try await request(.get, port: port, "/signed-in?" + (try #require(google.allow(page: page))))
            }
            google.forgetSeen()
            let serving = try await Serving(account) { _ in }
            let server = Server(listeners: [try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))], protocols: [HTTP1()]) {
                serving.calendar
                NotFoundHandler()
            }
            var results = 0
            try await serving.whileRecording {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await server.run() }
                    defer { group.cancelAll() }
                    let port = try #require(try await server.waitUntilRunning().first).port
                    for (tool, arguments) in calls {
                        let body = arguments.map { "\(quoted($0.key)):\($0.value)" }.joined(separator: ",")
                        let answer = try await request(.post, port: port, "/calendar/mcp", headers: [
                            ("Authorization", "Bearer \(agentKey.reveal())"), ("Content-Type", "application/json"),
                            ("Accept", "application/json, text/event-stream"), ("MCP-Protocol-Version", "2025-11-25"),
                        ], body: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":\#(quoted(tool)),"arguments":{\#(body)}}}"#)
                        #expect(answer.0 == 200 || answer.0 == 400)
                        if answer.1.contains(#""isError":false"#) { results += 1 }
                    }
                    server.requestShutdown()
                    try await group.waitForAll()
                }
            }
            // It isn't a proof if nearly everything was refused before.
            let paths = Set(google.calendarRequests.map { $0.path.split(separator: "/").dropFirst(2).first ?? "" })
            #expect(results > 20 && paths == ["users", "calendars", "freeBusy"], "\(results) \(paths)")
            // The worst ids did arrive, each as one part of the path.
            let events = Set(google.calendarRequests.filter { $0.path.contains("/events/") }.map { $0.path.split(separator: "/").last ?? "" })
            #expect(events.isSuperset(of: [
                "lunch", "..%2Flunch", "lunch%2Fmove%3Fdestination%3Dx", "lunch%3FsendUpdates%3Dall", "%252e%252e", "lunch%252Fmove", "quickAdd", "import",
                "x%26sendUpdates%3Dall", "%23",
            ]), "\(events)")
            let known: Set = ["maxResults", "minAccessRole", "singleEvents", "showDeleted", "orderBy", "timeMin", "timeMax", "pageToken"]
            for seen in google.seen {
                if seen.host == "oauth2.googleapis.com" {
                    #expect(seen.path == "/token" && seen.body.contains("grant_type=refresh_token"))
                    continue
                }
                let parts = seen.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst(3)
                #expect(seen.isReading, "\(seen)")
                #expect(["users/me/calendarList", "freeBusy"].contains(parts.joined(separator: "/")) || (parts.starts(with: ["calendars", "alex%40example.com", "events"])
                    && parts.count <= 4 && ![".", "..", ""].contains(parts.dropFirst(3).first ?? "x")), "\(seen)")
                #expect(seen.query.split(separator: "&").allSatisfy { known.contains(String($0.prefix { $0 != "=" })) }, "\(seen)")
            }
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
        #expect(Command(["serve", "--port", "0"]) == .tryOut(port: 0, showsStrangers: false) && Command(["serve", "--port", "0", "--show-strangers"]) == .tryOut(port: 0, showsStrangers: true) && Command(["serve", "x"]) == .serve(folder: "x", logs: false))
        #expect(Command(["serve", "x", "--log"]) == .serve(folder: "x", logs: true) && Command(["create-configuration", "x"]) == .createConfiguration(folder: "x"))
        #expect(Command(["stop", "x"]) == .stop(folder: "x"))
        #expect(Command(["create-ledger", "x"]) == .createLedger(folder: "x"))
        #expect(Command(["sign-in", "x"]) == .signIn(folder: "x") && Command(["sign-out", "x"]) == .signOut(folder: "x"))
        for wrong in [[], ["serve"], ["serve", "--prot"], ["check"], ["check", ""], ["key", "x"], ["serve", "a", "b"], ["serve", "--log", "x"], ["serve", "", "--log"], ["create-configuration"], ["serve", "--port", "65536"]] {
            #expect(Command(wrong) == nil, "\(wrong)")
        }
    }
}
