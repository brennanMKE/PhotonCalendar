import AgentInterface
import CalendarCore
import CalendarTestSupport
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import JSON
import NetworkTransport
import Policy
import Testing
import ProviderHTTP

@testable import Changes
@testable import GoogleCalendar
@testable import PhotonCalendar

private let now = Instant(secondsSince1970: 1_811_900_000)
private let main = "alex@example.com"
private let agentKey = AgentToken.random()

/// Doesn't wait.
private struct ImpatientClock: Clock {
    typealias Instant = ContinuousClock.Instant
    var now: Instant { ContinuousClock().now }
    var minimumResolution: Duration { .zero }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws { try Task.checkCancellation() }
}

/// The proof that ends milestone M4: nobody but the owner hears of a change that the owner didn't approve exactly like that.
///
/// The whole program runs against a scripted Google that writes down whom it tells. Agents have a role with everything.
@Suite(.timeLimit(.minutes(1))) struct GuestTests {
    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return mixed ^ (mixed >> 31)
        }
    }

    private struct Approval { let events: [String], people: Set<String> }

    private static func item(_ id: String, _ hours: Int, _ more: String = "", organizer: String = #"{"email":"alex@example.com","self":true}"#) -> ScriptedGoogle.Item {
        let start = Instant(secondsSince1970: now.secondsSince1970 + hours * 3600), end = Instant(secondsSince1970: start.secondsSince1970 + 3600)
        func point(_ time: Instant) -> String { #"{"dateTime":"\#(InternetTime.text(time, in: .utc)!)","timeZone":"UTC"}"# }
        return .init(id: id, start: start, end: end, json:
            #"{"id":"\#(id)","etag":"\"1\"","iCalUID":"\#(id.prefix { $0 != "_" })@google.com","status":"confirmed","summary":"\#(id)","creator":\#(organizer),"organizer":\#(organizer),"start":\#(point(start)),"end":\#(point(end))\#(more)}"#)
    }

    private static func calendar() -> ScriptedGoogle {
        let google = ScriptedGoogle(), original = InternetTime.text(Instant(secondsSince1970: now.secondsSince1970 + 26 * 3600), in: .utc)!
        google.add(calendar: main, isMain: true, [
            item("lunch", 5), item("walk", 7), item("meeting", 10, #","attendees":[{"email":"kim@example.com"},{"email":"sam@example.com"}]"#),
            item("gym", 2, #","recurrence":["RRULE:FREQ=DAILY;COUNT=5"]"#),
            item("gym_2", 27, #","recurringEventId":"gym","originalStartTime":{"dateTime":"\#(original)"}"#),
            item("party", 30, #","attendees":[{"email":"alex@example.com","self":true,"responseStatus":"needsAction"},{"email":"kim@example.com"}]"#, organizer: #"{"email":"kim@example.com"}"#),
        ])
        return google
    }

    private static func configuration() throws -> Configuration {
        let text = """
            {"version": 1, "port": 0, "timeZone": "Europe/Berlin", "google": {"account": "alex@example.com", "appID": "app-1"},
             "calendars": {"personal": "alex@example.com"}, "knownPeople": ["kim@example.com"],
             "roles": {"all": {"actions": ["availability", "read", "propose", "edit", "invite", "respond"], "calendars": ["personal"], "daysBack": 365, "daysAhead": 365,
                               "details": ["notes", "guests", "meetingLinks", "attachmentNames"], "privateEvents": true, "unknownOrganizers": true,
                               "changesPerHour": 200, "guestsPerEvent": 50, "guestsPerDay": 100}},
             "agents": {"helper": {"role": "all", "keys": [{"id": "helper-1", "sha256": "\(agentKey.hash)"}]}}}
            """
        return try #require(Configuration.check(Array(text.utf8)).configuration)
    }

    /// A folder, and a client that takes the scripted Google for the real one. `serve` starts PhotonCalendar anew.
    private func run(_ google: ScriptedGoogle, _ body: (_ serve: () async throws -> Serving) async throws -> Void) async throws {
        let path = FileManager.default.temporaryDirectory.path + "/guests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: path) }
        let folder = OwnFolder(path), configuration = try Self.configuration()
        try folder.logins.store(GoogleLogin(account: main, app: GoogleApp(id: "app-1", secret: "s")!, scopes: configuration.scopes, refreshToken: Secret("refresh-1")!))
        try await folder.createLedger()
        let server = Server(listeners: [try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))], protocols: [HTTP1()], handler: google)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            let port = try #require(try await server.waitUntilRunning().first).port
            let client = ProviderClient { _ in .tcp(host: "127.0.0.1", port: port) }
            let account = Account(folder: folder, configuration: configuration, client: client, now: { now }, clock: ImpatientClock())
            try await body { try await Serving(account) { _ in } }
            await client.close()
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    private func call(_ serving: Serving, _ tool: ChangeTool, _ arguments: String) async throws -> ChangeReply {
        let value = try ByteBuffer(bytes: arguments.utf8).withReadableSpan { try JSONReader.read($0).value }
        let command = try tool.command(value, from: "helper", in: Zone("Europe/Berlin")!)
        return await (try #require(serving.changer)).perform(command, for: Agent(id: AgentID("helper"), tokenID: "helper-1"))
    }

    // MARK: One after the other

    /// Every tool, on every event with guests: nothing arrives before the approval, and then exactly what was approved.
    @Test func nothingWithoutApproval() async throws {
        let google = Self.calendar()
        try await run(google) { serve in
            let serving = try await serve()
            try await serving.whileRecording {
                let calls: [(ChangeTool, String)] = [
                    (.addEvent, #""title":"New","start":"2027-06-04","end":"2027-06-04","guests":["robin@example.com"]"#),
                    (.addEvent, #""title":"New","start":"2027-06-04","end":"2027-06-04","guests":["robin@example.com"],"repeats":"FREQ=DAILY;COUNT=2""#),
                    (.changeEvent, #""event":"lunch","guests":["robin@example.com"]"#), (.changeEvent, #""event":"meeting","title":"x""#),
                    (.changeEvent, #""event":"meeting","guests":[]"#), (.removeEvent, #""event":"lunch""#), (.answerInvitation, #""event":"party","answer":"yes""#),
                ]
                for (index, (tool, arguments)) in calls.enumerated() {
                    let before = google.told.count
                    let reply = try await call(serving, tool, #"{"calendar":"personal",\#(arguments),"key":"\#(index)"}"#)
                    guard case .status(.waitingForApproval, _) = reply else { Issue.record("\(tool) \(arguments): \(reply)"); continue }
                    let desk = try #require(serving.desk), item = try #require(desk.items().first)
                    await #expect(throws: DeskRefusal.notApproved) { try await serving.make(item.id) }
                    #expect(google.told.count == before)
                    try await desk.approve(OwnerProof(id: item.id, hash: item.change.hash))
                    #expect(try await serving.make(item.id)?.ending == .done, "\(arguments)")
                    #expect(google.told.count == before + 1 && google.told.last?.query.contains("sendUpdates=all") == true)
                    #expect(google.told.last?.people == Set(item.change.people.map(\.text.untrustedValue)))
                }
            }
        }
    }

    /// The command works from another process while `serve` runs, and after a restart.
    @Test func stopping() async throws {
        let google = Self.calendar()
        try await run(google) { serve in
            for run in 0..<2 {
                let serving = try await serve()
                try await serving.whileRecording {
                    let add = #""title":"New","start":"2027-06-04","end":"2027-06-04"}"#
                    if run == 0 {
                        let first = try await call(serving, .addEvent, #"{"calendar":"personal","key":"1","# + add)
                        guard case .status(.ended(.done), _) = first else { Issue.record("\(first)"); return }
                        try await serving.folder.stopChanges()
                    }
                    #expect(try await call(serving, .addEvent, #"{"calendar":"personal","key":"2","# + add) == .desk(.ledger(.stopped)))
                }
            }
            #expect(google.calendarRequests.count { !$0.isReading } == 1)
        }
    }

    /// Somebody is invited after the owner looked, to the event or to a single date of it. The approval doesn't hold for them.
    @Test(arguments: [
        (ChangeTool.changeEvent, "gym", #""event":"gym","date":"20270602T033320Z","dates":"all","title":"x""#, "gym_2"),
        (.changeEvent, "gym", #""event":"gym","date":"20270603T033320Z","dates":"this_and_later","title":"x""#, "gym_2"),
        (.removeEvent, "gym", #""event":"gym","date":"20270602T033320Z","dates":"all""#, "gym_2"),
        (.changeEvent, "lunch", #""event":"lunch","title":"x""#, "lunch"), (.removeEvent, "lunch", #""event":"lunch""#, "lunch"),
    ])
    func guestsAfterTheApproval(tool: ChangeTool, event: String, arguments: String, invitedTo: String) async throws {
        let google = Self.calendar()
        try await run(google) { serve in
            let serving = try await serve()
            try await serving.whileRecording {
                let reply = try await call(serving, tool, #"{"calendar":"personal",\#(arguments),"key":"1","propose":true}"#)
                guard case .status(.waitingForApproval, _) = reply else { Issue.record("\(reply)"); return }
                let desk = try #require(serving.desk), item = try #require(desk.items().first)
                try await desk.approve(OwnerProof(id: item.id, hash: item.change.hash))
                google.edit(invitedTo, in: main, replacing: #""status":"confirmed""#, with: #""status":"confirmed","attendees":[{"email":"robin@example.com"}]"#)
                #expect(try await serving.make(item.id)?.ending == .notDone(.changedMeanwhile))
                #expect(google.told.isEmpty && google.calendarRequests.allSatisfy(\.isReading))
            }
        }
    }

    // MARK: Everything at once

    /// Agents, the owner in Google's own app, approvals, undoing, lost connections and restarts in a random order.
    @Test func randomCourses() async throws {
        let counts = try await withThrowingTaskGroup(of: [Int].self) { group in
            for seed in 0..<4 { group.addTask { try await randomCourse(seed) } }
            return try await group.reduce(into: [0, 0, 0, 0]) { sum, counts in for index in counts.indices { sum[index] += counts[index] } }
        }
        // It isn't a proof if hardly anything happened. How much does depends on what comes first, so all courses count together.
        let (told, waited, approved, changed) = (counts[0], counts[1], counts[2], counts[3])
        #expect(told >= 4 * 5 && waited >= 4 * 20 && approved > told && changed > told + 4 * 5, "\(counts)")
    }

    /// Returns how often somebody was told, how much waited, and how many approvals and changes there were.
    private func randomCourse(_ seed: Int) async throws -> [Int] {
        let google = Self.calendar()
        var counts: [Int] = []
        try await run(google) { serve in
            var random = Random(state: UInt64(seed)), approvals: [Approval] = [], keys = 0, waited = 0
            for _ in 0..<3 {
                let serving = try await serve(), desk = try #require(serving.desk), changer = try #require(serving.changer)
                try await serving.whileRecording {
                    for _ in 0..<22 {
                        var calls: [(ChangeTool, String)] = []
                        for _ in 0..<Int.random(in: 1...2, using: &random) {
                            // Sometimes the key of another call.
                            if Int.random(in: 0..<8, using: &random) > 0 { keys += 1 }
                            calls.append(Self.randomCall(key: keys, google.eventIDs(in: main), &random))
                        }
                        if Int.random(in: 0..<6, using: &random) == 0 {
                            google.failChanges([.hangUp, .hangUpAfterwards, .status(503)].randomElement(using: &random)!)
                        }
                        let edited = ["lunch", "walk", "gym_2", "gym", "meeting"].randomElement(using: &random)!, addsGuest = Int.random(in: 0..<4, using: &random) == 0
                        // The owner invites somebody while an agent changes the same calendar.
                        try await withThrowingTaskGroup(of: Void.self) { group in
                            for (tool, arguments) in calls { group.addTask { _ = try? await self.call(serving, tool, arguments) } }
                            if addsGuest {
                                group.addTask {
                                    google.edit(edited, in: main, replacing: #""status":"confirmed""#, with: #""status":"confirmed","attendees":[{"email":"robin@example.com"}]"#)
                                }
                            }
                            try await group.waitForAll()
                        }
                        if Int.random(in: 0..<5, using: &random) == 0 { _ = try? await changer.undo(Int.random(in: 1..<max(2, keys), using: &random)) }

                        let items = desk.items().sorted { $0.id.description < $1.id.description }
                        waited += items.count
                        for item in items {
                            switch Int.random(in: 0..<6, using: &random) {
                            case 0: _ = try? await desk.reject(item.id)
                            case 1:
                                // The approval of another change is worth nothing here.
                                guard let other = items.first(where: { $0.change.hash != item.change.hash }) else { continue }
                                _ = try? await desk.approve(OwnerProof(id: item.id, hash: other.change.hash))
                                _ = try? await serving.make(item.id)
                            case 2: _ = try? await serving.make(item.id)
                            case 3, 4:
                                try? await desk.approve(OwnerProof(id: item.id, hash: item.change.hash))
                                let events = item.change.steps.map { step in
                                    switch step {
                                    case .add(let id, _): id.value
                                    case .replace(let target, _, _), .remove(let target, _), .answer(let target, _, _, _): target.event.value
                                    }
                                }
                                approvals.append(Approval(events: events, people: Set(item.change.people.map(\.text.untrustedValue))))
                                // Something happens between the approval and the change.
                                if Bool.random(using: &random) {
                                    google.edit(events[0] == "gym" ? "gym_2" : events[0], in: main, replacing: #""status":"confirmed""#, with: #""status":"confirmed","attendees":[{"email":"sam@example.com"}]"#)
                                }
                                _ = try? await serving.make(item.id)
                                _ = try? await serving.make(item.id)
                            default: break
                            }
                        }
                    }
                }
            }
            // Each approval reaches its events once, and nobody whom it doesn't name.
            var left = approvals.flatMap { approval in approval.events.map { (event: $0, people: approval.people) } }
            for told in google.told {
                #expect(told.query.contains("sendUpdates=all"))
                guard let index = left.firstIndex(where: { $0.event == told.event && told.people.isSubset(of: $0.people) }) else {
                    Issue.record("Nobody approved \(told)")
                    continue
                }
                left.remove(at: index)
            }
            counts = [google.told.count, waited, approvals.count, google.calendarRequests.count { !$0.isReading }]
        }
        return counts
    }

    private static func randomCall(key: Int, _ events: [String], _ random: inout Random) -> (ChangeTool, String) {
        let event = events.randomElement(using: &random)!, series = event == "gym" ? #","date":"20270602T033320Z""# : ""
        let dates = event.hasPrefix("gym") ? #","dates":"\#(["this_one", "this_and_later", "all"].randomElement(using: &random)!)""# : ""
        let guests = [#","guests":["robin@example.com"]"#, #","guests":[]"#, "", ""].randomElement(using: &random)!
        let start = #""start":"2027-06-0\#(Int.random(in: 3...8, using: &random))T10:00""#, propose = Int.random(in: 0..<4, using: &random) == 0 ? #","propose":true"# : ""
        let base = #"{"calendar":"personal","key":"k\#(key)""#
        switch Int.random(in: 0..<8, using: &random) {
        case 0, 1: return (.addEvent, base + #","title":"New",\#(start),"end":"2027-06-09T11:00"\#(guests)}"#)
        case 2: return (.proposeEvent, base + #","title":"Idea",\#(start),"end":"2027-06-09T11:00"\#(guests)}"#)
        case 3, 4: return (.changeEvent, base + #","event":"\#(event)"\#(series)\#(dates),"title":"T\#(key)"\#(guests)\#(propose)}"#)
        case 5: return (.changeEvent, base + #","event":"\#(event)"\#(series)\#(dates),\#(start)\#(propose)}"#)
        case 6: return (.removeEvent, base + #","event":"\#(event)"\#(series)\#(dates)\#(propose)}"#)
        default: return (.answerInvitation, base + #","event":"party","answer":"\#(["yes", "maybe", "no"].randomElement(using: &random)!)"}"#)
        }
    }
}
