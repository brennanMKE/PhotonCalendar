import AgentInterface
import CalendarCore
import CalendarTestSupport
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import JSON
import NetworkTransport
import ProviderHTTP
import Testing

@testable import CalDAV
@testable import PhotonCalendar

private let now = Instant(secondsSince1970: 1_811_900_000)

/// The program with a scripted CalDAV server in place of Google.
@Suite(.timeLimit(.minutes(1))) struct CalDAVCommandTests {
    private let server = ScriptedCalDAV()

    init() {
        server.add(calendar: "home")
        server.put("lunch.ics", in: "home", "DTSTART:20270602T100000Z\nDTEND:20270602T110000Z\nSUMMARY:Lunch")
    }

    private static func configuration(_ replacing: (String, String) = ("", "")) throws -> Configuration {
        let text = """
            {"version": 1, "port": 0, "timeZone": "Europe/Berlin",
             "caldav": {"account": "alex@example.com", "server": "\(ScriptedCalDAV.address)", "user": "\(ScriptedCalDAV.user)", "othersWrite": []},
             "calendars": {"personal": "home"}, "knownPeople": [],
             "roles": {"editor": {"actions": ["availability", "read", "edit"], "calendars": ["personal"], "daysBack": 7, "daysAhead": 60}},
             "agents": {"helper": {"role": "editor", "keys": [{"id": "helper-1", "sha256": "\(AgentToken.random().hash)"}]}}}
            """
        return try #require(Configuration.check(Array((replacing.0.isEmpty ? text : text.replacing(replacing.0, with: replacing.1)).utf8)).configuration)
    }

    private func run(_ body: (OwnFolder, _ account: (Configuration) -> Account) async throws -> Void) async throws {
        let path = FileManager.default.temporaryDirectory.path + "/caldav-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: path) }
        let host = Server(listeners: [try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))], protocols: [HTTP1()], handler: server)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await host.run() }
            defer { group.cancelAll() }
            let port = try #require(try await host.waitUntilRunning().first).port
            let client = ProviderClient { _ in .tcp(host: "127.0.0.1", port: port) }, folder = OwnFolder(path)
            try await body(folder) { Account(folder: folder, configuration: $0, client: client, now: { now }) }
            await client.close()
            host.requestShutdown()
            try await group.waitForAll()
        }
    }

    private func problem(_ body: () async throws -> Void) async -> String {
        do { try await body() } catch { return "\(error)" }
        return ""
    }

    @Test func signingInAndOut() async throws {
        let configuration = try Self.configuration()
        try await run { folder, account in
            let wrong = await problem { _ = try await account(configuration).signIn(password: "wrong") }
            let nothing = await problem { _ = try await account(configuration).signIn(password: "") }
            #expect(wrong.contains("refused the user name or the password") && nothing.contains("can't be the password"))
            let other = try Self.configuration(("alex@example.com", "kim@example.com"))
            let notMine = await problem { _ = try await account(other).signIn(password: ScriptedCalDAV.password) }
            #expect(notMine.contains("isn't yours") && !FileManager.default.fileExists(atPath: folder.path + "/caldav-login"))

            #expect(try await account(configuration).signIn(password: ScriptedCalDAV.password) == ["\"home\" is \"My home\""])
            let mode = try FileManager.default.attributesOfItem(atPath: folder.path + "/caldav-login")[.posixPermissions] as? Int
            #expect(mode == 0o600)
            guard case .calDAV(let owner) = configuration.provider else { return }
            let stored = try folder.password.login(for: owner)
            #expect(stored?.account == owner.account)

            // Whoever changes the configuration doesn't get the password sent elsewhere.
            for change in [("dav.example.com", "evil.example.com"), ("dav.example.com", "dav.example.com:8443"), ("\"user\": \"alex\"", "\"user\": \"kim\""), ("alex@example.com", "kim@example.com")] {
                let changed = try Self.configuration(change), before = server.seen.count
                let words = await problem { _ = try await Serving(account(changed)) { _ in } }
                #expect(words.contains("Nobody has signed in yet") && server.seen.count == before)
            }

            try await account(configuration).signOut()
            let text = try String(contentsOfFile: folder.path + "/caldav-login", encoding: .utf8)
            #expect(!text.contains(ScriptedCalDAV.password))
            let again = await problem { try await account(configuration).signOut() }
            #expect(again == "Nobody is signed in.")
        }
    }

    /// The server doesn't say who made an event.
    @Test func aCalendarThatOthersWriteTo() async throws {
        let mine = try Self.configuration(), shared = try Self.configuration(("\"othersWrite\": []", "\"othersWrite\": [\"personal\"]"))
        try await run { folder, account in
            _ = try await account(mine).signIn(password: ScriptedCalDAV.password)
            for (configuration, organizer) in [(mine, Organizer.owner), (shared, .unknown)] {
                guard case .calDAV(let owner) = configuration.provider, let login = try folder.password.login(for: owner) else { Issue.record("No login"); return }
                let found = try await account(configuration).source(login).events(in: CalendarID("home")!, overlapping: TimeSpan(from: .min, to: .max)!)
                #expect(found.events.map(\.organizer) == [organizer])
            }
        }
    }

    @Test func checking() async throws {
        try await run { folder, account in
            let configuration = try Self.configuration(), check = ConfigurationCheck(configuration: configuration, problems: [])
            #expect(CheckReport(check, login: .missing).text.contains("Nobody has signed in yet"))
            let text = CheckReport(check, login: .password).text
            #expect(text.contains("sent only to \"dav.example.com\"") && text.contains("do everything with your calendars") && text.contains("You are signed in."))
            _ = try await account(configuration).signIn(password: ScriptedCalDAV.password)
            try Data("{}".utf8).write(to: URL(fileURLWithPath: folder.path + "/caldav-login"))
            guard case .calDAV(let owner) = configuration.provider else { return }
            #expect(throws: CalDAVLoginError.damaged) { try folder.password.login(for: owner) }
        }
    }

    @Test func serving() async throws {
        let configuration = try Self.configuration()
        try await run { folder, account in
            _ = try await account(configuration).signIn(password: ScriptedCalDAV.password)
            try await folder.createLedger()
            for _ in 0..<2 {
                let serving = try await Serving(account(configuration)) { _ in }
                try await serving.whileRecording {
                    let arguments = #"{"calendar":"personal","title":"Swim","start":"2027-06-04T10:00","end":"2027-06-04T11:00","key":"k"}"#
                    let value = try ByteBuffer(bytes: arguments.utf8).withReadableSpan { try JSONReader.read($0).value }
                    let command = try ChangeTool.addEvent.command(value, from: "helper", in: Zone("Europe/Berlin")!)
                    let reply = await (try #require(serving.changer)).perform(command, for: Agent(id: AgentID("helper"), tokenID: "helper-1"))
                    guard case .status(.ended(.done), _) = reply else { Issue.record("\(reply)"); return }
                }
                // Also after a restart, the same command made one event.
                #expect(server.files(in: "home").count == 2 && server.seen.count { !$0.isReading } == 1 && server.told.isEmpty)
            }
            let log = try String(contentsOfFile: folder.path + "/audit.jsonl", encoding: .utf8)
            #expect(!log.contains("Swim") && !log.contains(ScriptedCalDAV.password))
        }
    }
}
