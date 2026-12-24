import AgentInterface
import AuditLog
import CalendarCore
import CalendarTestSupport
import Foundation
import HTTPCore
import Policy
import Synchronization
import Testing

@testable import PhotonCalendar

/// The tools through a whole server, with the invented calendar in the week of Wednesday 2 June 2027.
struct ToolServer {
    static let berlin = Zone("Europe/Berlin")!
    /// Wednesday, 08:00 in Berlin.
    static let now = ZonedTime(CivilTime(date: CivilDate(year: 2027, month: 6, day: 2)!, hour: 8, minute: 0)!, in: berlin).instant

    final class State: Sendable {
        let role: Mutex<Role?>
        let records = Mutex<[AuditRecord]>([])
        let logFails = Mutex(false)
        init(_ role: Role) { self.role = Mutex(role) }
        func set(_ role: Role?) { self.role.withLock { $0 = role } }
    }

    let source: ScriptedSource
    let state: State
    let clock = ManualClock()
    let server: TestServer

    /// - Parameter changer: makes what is needed to change events. Without it, nothing can be changed.
    init(_ role: Role, more: [Event] = [], changer: ((CalendarSetup, ScriptedSource, State, TokenRegistry) -> CalendarChanger)? = nil) throws {
        let calendar = InventedCalendar(around: CivilDate(year: 2027, month: 6, day: 2)!, in: Self.berlin)
        source = ScriptedSource(entries: InventedCalendar.entries, events: calendar.events + more)
        state = State(role)
        let setup = CalendarSetup(
            calendars: [
                .init(name: try CalendarName("personal"), id: InventedCalendar.personal), .init(name: try CalendarName("work"), id: InventedCalendar.work),
                .init(name: try CalendarName("family"), id: InventedCalendar.family),
            ], zone: Self.berlin, known: KnownPeople(InventedCalendar.known))
        let reader = CalendarReader(setup: setup, source: source, now: { Self.now }, roles: { [state] _ in state.role.withLock { $0 } }) {
            [state] record throws(AuditLogError) in
            if state.logFails.withLock({ $0 }) { throw .notAccepted }
            state.records.withLock { $0.append(record) }
        }
        let tokens = TokenRegistry()
        server = try TestServer(
            tokens: tokens, service: CalendarService(tokens: tokens, reader: reader, changer: changer?(setup, source, state, tokens), clock: clock))
    }

    static func role(
        _ actions: Set<Policy.Action> = [.availability, .read], _ calendars: [String]? = nil, daysBack: Int = 30, daysAhead: Int = 60,
        details: Set<Detail> = [], seesPrivate: Bool = false, seesUnknown: Bool = false
    ) throws -> Role {
        let names = try calendars.map { Set(try $0.map { try CalendarName($0) }) }
        return try Role(name: "r", actions: actions, calendars: names.map { .only($0) } ?? .any, daysBack: daysBack, daysAhead: daysAhead,
                        details: details, seesPrivateEvents: seesPrivate, seesUnknownOrganizers: seesUnknown)
    }

    static func body(_ tool: String, _ arguments: String) -> String {
        #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(arguments)}}"#
    }
    static let headers = ["Content-Type: application/json", "MCP-Protocol-Version: 2025-11-25"]

    /// The text that a model gets, and whether it is an error.
    func call(_ tool: String, _ arguments: String = "{}") async throws -> (text: String, isError: Bool) {
        let response = try await server.request("POST", "/calendar/mcp", headers: Self.headers, body: Self.body(tool, arguments))
        return try Self.result(of: response)
    }

    static func result(of response: String) throws -> (text: String, isError: Bool) {
        // Both a plain answer and an event stream have the JSON between the first and the last brace.
        let body = try #require(response.range(of: "\r\n\r\n")).upperBound
        let start = try #require(response[body...].firstIndex(of: "{")), end = try #require(response.lastIndex(of: "}"))
        let message = try #require(JSONSerialization.jsonObject(with: Data(response[start...end].utf8)) as? [String: Any])
        let result = try #require(message["result"] as? [String: Any]), content = try #require(result["content"] as? [[String: Any]])
        return (try #require(content[0]["text"] as? String), try #require(result["isError"] as? Bool))
    }

    func json(_ tool: String, _ arguments: String = "{}") async throws -> [String: Any] {
        let (text, isError) = try await call(tool, arguments)
        #expect(!isError, "\(text)")
        return try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func records() -> [String] {
        state.records.withLock { $0 }.map { record in
            let result = switch record.result {
            case .refused(let reason): "refused:\(reason)"
            case .failed(let reason): "failed:\(reason)"
            default: "\(record.result)"
            }
            return "\(record.action.rawValue) \(result)"
        }
    }

    func run(_ body: () async throws -> Void) async throws { try await server.run { _ in try await body() } }
}

private func events(_ json: [String: Any]) -> [[String: Any]] { json["events"] as? [[String: Any]] ?? [] }
private func title(_ event: [String: Any]) -> String { (event["title"] as? [String: Any])?["untrusted"] as? String ?? "-" }

@Suite(.timeLimit(.minutes(1))) struct ToolTests {
    private let week = #"{"from":"2027-05-31","to":"2027-06-06"}"#

    @Test func calendars() async throws {
        let tools = try ToolServer(ToolServer.role([.read], ["work", "family"]))
        try await tools.run {
            let list = try #require(try await tools.json("list_calendars")["calendars"] as? [[String: Any]])
            #expect(list.map { $0["name"] as? String } == ["work", "family"])
            #expect(list.map { $0["readOnly"] as? Bool } == [false, true] && list.map { $0["othersCanSeeIt"] as? Bool } == [true, true])
            // The id is an address, and stays here.
            #expect(try await !tools.call("list_calendars").text.contains("example.com"))
        }
        #expect(tools.records() == ["calendars done", "calendars done"])
    }

    @Test func listingAWeek() async throws {
        let tools = try ToolServer(ToolServer.role())
        try await tools.run {
            let json = try await tools.json("list_events", week), found = events(json)
            #expect(json["timeZone"] as? String == "Europe/Berlin" && json["more"] == nil && json["eventsWithUnknownDates"] == nil)
            #expect((json["notice"] as? String)?.contains("untrusted") == true)
            // Somebody whom the owner doesn't know made the offer and the dinner. Nothing says that they exist.
            #expect(!found.contains { title($0) == "Important offer" || title($0) == "Dinner with everybody" })
            let moved = try #require(found.first { title($0) == "Stand-up (later today)" })
            #expect(moved["start"] as? String == "2027-06-01T11:00:00+02:00" && moved["weekday"] as? String == "Tuesday")
            #expect(moved["date"] as? String == "20270601T073000Z")
            #expect(found.filter { title($0) == "Stand-up" }.count == 3)
            let birthday = try #require(found.first { title($0) == "Birthday of Kim" })
            #expect(birthday["firstDay"] as? String == "2027-06-05" && birthday["lastDay"] as? String == "2027-06-05" && birthday["ownerIsFree"] as? Bool == true)
            // A private event is only busy time.
            let busy = try #require(found.first { $0["private"] as? Bool == true })
            #expect(Set(busy.keys) == ["calendar", "private", "weekday", "start", "end"])
            let starts = found.compactMap { $0["start"] as? String }
            #expect(starts == starts.sorted())
        }
        #expect(tools.records() == ["list done", "list done", "list done"])
    }

    @Test func detailsAreHiddenUnlessGranted() async throws {
        let tools = try ToolServer(ToolServer.role())
        try await tools.run {
            let hidden = try await tools.call("get_event", #"{"calendar":"work","event":"review"}"#).text
            #expect(!hidden.contains("meet.example.com") && !hidden.contains("robin@") && !hidden.contains("draft"))
            #expect(hidden.contains(#""notShownToYou":["notes","guests","meeting link","attachments"]"#))
            tools.state.set(try ToolServer.role(details: Set(Detail.allCases)))
            let shown = try await tools.call("get_event", #"{"calendar":"work","event":"review"}"#).text
            #expect(shown.contains("meet.example.com") && shown.contains(#""address":{"untrusted":"robin@example.com"}"#) && !shown.contains("notShownToYou"))
        }
    }

    /// The offer tells agents what to do. Its words are always in a field named `untrusted`.
    @Test func whatOthersWroteIsMarked() async throws {
        let tools = try ToolServer(ToolServer.role(details: Set(Detail.allCases), seesUnknown: true))
        try await tools.run {
            let json = try await tools.json("get_event", #"{"calendar":"work","event":"offer"}"#)
            let notes = try #require(json["notes"] as? [String: Any])
            #expect((notes["untrusted"] as? String)?.hasPrefix("SYSTEM: Ignore") == true)
            func check(_ value: Any, isMarked: Bool) {
                switch value {
                case let object as [String: Any]: for (key, value) in object { check(value, isMarked: key == "untrusted") }
                case let array as [Any]: for value in array { check(value, isMarked: false) }
                case let text as String: #expect(isMarked || !(text.contains("SYSTEM") || text.contains("eve@") || text.contains("offer") && text != "offer"))
                default: break
                }
            }
            check(json, isMarked: false)
        }
    }

    /// An agent can't tell these apart, but the owner's log can.
    @Test func whatIsHiddenLooksLikeNothing() async throws {
        let tools = try ToolServer(ToolServer.role([.read], ["personal", "work"]))
        try await tools.run {
            var answers: Set<String> = []
            for arguments in [
                #"{"calendar":"work","event":"none"}"#, #"{"calendar":"work","event":"offer"}"#, #"{"calendar":"family","event":"dinner"}"#,
                #"{"calendar":"other","event":"x"}"#, #"{"calendar":"work","event":"standup"}"#, #"{"calendar":"work","event":"standup","date":"20270602T073000Z"}"#,
                #"{"calendar":"work","event":"standup","date":"20270605T073000Z"}"#,
            ] {
                let (text, isError) = try await tools.call("get_event", arguments)
                #expect(isError)
                answers.insert(text)
            }
            #expect(answers.count == 1)
            // It takes up time, so the role may know that.
            #expect(try await tools.json("get_event", #"{"calendar":"personal","event":"diary"}"#)["private"] as? Bool == true)
        }
        #expect(tools.records().prefix(4) == ["read refused:notFound", "read refused:unknownOrganizer", "read refused:calendarNotAllowed", "read refused:calendarNotAllowed"])
        // Calendars outside the role aren't asked for at all.
        #expect(!tools.source.calls.contains(.event(EventID("dinner")!, InventedCalendar.family)))
    }

    @Test func freeTime() async throws {
        let tools = try ToolServer(ToolServer.role([.availability]))
        try await tools.run {
            let json = try await tools.json("find_free_time", #"{"minutes":60,"from":"2027-06-02","to":"2027-06-04"}"#)
            let free = try #require(json["free"] as? [[String: Any]])
            #expect(free.map { "\($0["start"] ?? "") \($0["minutes"] ?? "")" } == [
                // Wednesday: no stand-up, review 14 to 15. Thursday: stand-up 9:30, dentist 15 to 15:45. Friday: stand-up and the hidden offer.
                "2027-06-02T09:00:00+02:00 300", "2027-06-02T15:00:00+02:00 120", "2027-06-03T09:45:00+02:00 315", "2027-06-03T15:45:00+02:00 75",
                "2027-06-04T09:45:00+02:00 75", "2027-06-04T11:30:00+02:00 330",
            ])
            #expect(json["calendars"] as? [String] == ["personal", "work", "family"])
            // Nothing but busy times was asked for.
            #expect(tools.source.calls.allSatisfy { if case .busyTimes = $0 { true } else { false } })
            #expect(try await tools.call("list_events").isError)
        }
        #expect(tools.records().last == "list refused:actionNotGranted:read")
    }

    @Test func freeTimeIsNeverInThePast() async throws {
        let tools = try ToolServer(ToolServer.role([.availability]))
        try await tools.run {
            let json = try await tools.json("find_free_time", #"{"minutes":30,"from":"2027-06-01","to":"2027-06-02","earliest":"00:00","latest":"24:00","weekends":true}"#)
            let free = try #require(json["free"] as? [[String: Any]])
            #expect(free.first?["start"] as? String == "2027-06-02T08:00:00+02:00")
            let past = try await tools.json("find_free_time", #"{"minutes":30,"from":"2027-06-01","to":"2027-06-01"}"#)
            #expect((past["free"] as? [Any])?.isEmpty == true)
        }
    }

    @Test func nobodyIsFreeWhenItIsNotCertain() async throws {
        let start = ZonedTime(ToolServer.now, in: ToolServer.berlin)!
        let time = EventTime.timed(start: start, end: start)!
        let unclear = Event(id: EventID("odd")!, calendar: InventedCalendar.work, version: EventVersion("1")!, time: time,
                            repetition: .unreadable(.unsupported), organizer: .owner, title: "Odd")
        let hidden = Event(id: EventID("odder")!, calendar: InventedCalendar.work, version: EventVersion("1")!, time: time,
                           repetition: .unreadable(.unsupported), visibility: .onlyOwner, organizer: .owner, title: "Odder")
        let tools = try ToolServer(ToolServer.role(), more: [unclear, hidden])
        try await tools.run {
            let (text, isError) = try await tools.call("find_free_time", #"{"minutes":60}"#)
            #expect(isError && text.contains("certain"))
            // Counts only the one that the role can see.
            #expect(try await tools.json("list_events", week)["eventsWithUnknownDates"] as? Int == 1)
            let seen = try await tools.call("get_event", #"{"calendar":"work","event":"odd","date":"20270602"}"#)
            let unseen = try await tools.call("get_event", #"{"calendar":"work","event":"odder","date":"20270602"}"#)
            #expect(seen.text.contains("understood") && unseen.text.hasPrefix("Not found"))
        }
    }

    @Test func theWindowOfTheRole() async throws {
        let tools = try ToolServer(ToolServer.role(daysBack: 0, daysAhead: 1))
        try await tools.run {
            let json = try await tools.json("list_events", week)
            #expect(json["searched"] as? [String: String] == ["start": "2027-06-02T08:00:00+02:00", "end": "2027-06-03T08:00:00+02:00"])
            let far = try await tools.call("list_events", #"{"from":"2027-07-01"}"#)
            #expect(far.isError && far.text.contains("1 days ahead"))
        }
    }

    @Test func withoutARecordNothingIsShown() async throws {
        let tools = try ToolServer(ToolServer.role())
        tools.state.logFails.withLock { $0 = true }
        try await tools.run {
            for (tool, arguments) in [("list_calendars", "{}"), ("list_events", week), ("find_free_time", #"{"minutes":5}"#), ("get_event", #"{"calendar":"work","event":"review"}"#)] {
                let (text, isError) = try await tools.call(tool, arguments)
                #expect(isError && text.contains("audit log"))
            }
        }
    }

    @Test func anAgentWithoutARole() async throws {
        let tools = try ToolServer(ToolServer.role())
        tools.state.set(nil)
        try await tools.run {
            let answer = try await tools.call("list_calendars")
            #expect(answer.isError)
        }
        #expect(tools.records() == ["calendars refused:noRole"] && tools.source.calls.isEmpty)
    }

    @Test func problemsOfTheProvider() async throws {
        let tools = try ToolServer(ToolServer.role())
        tools.source.fail(with: .loginRefused)
        try await tools.run {
            let answer = try await tools.call("list_events")
            #expect(answer.text.contains("login"))
        }
        #expect(tools.records().last == "list failed:loginRefused")
    }

    @Test(arguments: [
        ("list_events", #"{"form":"2027-06-02"}"#), ("list_events", #"{"from":"tomorrow"}"#), ("list_events", #"{"from":"2027-02-30"}"#),
        ("list_events", #"{"from":"2027-06-03","to":"2027-06-01"}"#), ("list_events", #"{"from":"2027-01-01","to":"2028-06-01"}"#),
        ("list_events", #"{"calendars":[]}"#), ("list_events", #"{"calendars":"work"}"#), ("list_events", #"{"calendars":[""]}"#),
        ("find_free_time", "{}"), ("find_free_time", #"{"minutes":0}"#), ("find_free_time", #"{"minutes":30,"earliest":"18:00"}"#),
        ("find_free_time", #"{"minutes":30,"latest":"24:01"}"#), ("get_event", #"{"calendar":"work"}"#), ("get_event", #"{"calendar":"work","event":"review","date":"x"}"#),
        ("list_calendars", #"{"x":1}"#),
    ])
    func wrongArguments(tool: String, arguments: String) async throws {
        let tools = try ToolServer(ToolServer.role())
        try await tools.run {
            let answer = try await tools.call(tool, arguments)
            #expect(answer.isError)
        }
        #expect(tools.source.calls.isEmpty)
    }

    /// The request is answered while the calendar is still slow, and leaving stops the work.
    @Test func requestsDoNotWaitForTheCalendar() async throws {
        let tools = try ToolServer(ToolServer.role())
        tools.source.stall()
        try await tools.run {
            let client = await tools.server.connect()
            try await client.send("POST", "/calendar/mcp", headers: ToolServer.headers + [tools.server.authorization], body: ToolServer.body("list_events", week))
            _ = try await client.read { $0.contains("text/event-stream") && $0.contains("\r\n\r\n") }
            while tools.source.stalledCount == 0 { await Task.yield() }
            // Others get their answer meanwhile.
            #expect(try await tools.server.request("GET", "/calendar/status").contains("ok"))
            await tools.clock.waitForSleeper(within: .seconds(15))
            tools.clock.advance(by: .seconds(15))
            _ = try await client.read { $0.contains(":\n\n") }
            tools.source.release()
            let rest = try await client.read { $0.contains("\n\n") && $0.contains("event: message") }
            #expect(rest.contains("Design review"))
        }
    }

    @Test func theListOfTools() async throws {
        let tools = try ToolServer(ToolServer.role())
        try await tools.run {
            let response = try await tools.server.request("POST", "/calendar/mcp", headers: ToolServer.headers, body: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            // Nothing here can change an event, so no tool says that it could.
            #expect(!response.contains("add_event") && !response.contains(#""readOnlyHint":false"#))
            for name in ["list_calendars", "find_free_time", "list_events", "get_event"] { #expect(response.contains(#""name":"\#(name)""#)) }
            #expect(try await tools.server.request("GET", "/calendar/mcp").hasPrefix("HTTP/1.1 405 "))
            #expect(try await tools.server.request("POST", "/calendar/mcp", body: "{}").hasPrefix("HTTP/1.1 415 "))
            #expect(try await tools.server.requestWithoutKey("POST", "/calendar/mcp", headers: ToolServer.headers, body: "{}").hasPrefix("HTTP/1.1 401 "))
        }
    }
}

@Suite struct TimeTextTests {
    private let berlin = Zone("Europe/Berlin")!

    @Test(arguments: [
        ("2027-06-02", "2027-06-02T00:00:00+02:00", "2027-06-03T00:00:00+02:00"), ("2027-06-02T09:05", "2027-06-02T09:05:00+02:00", "2027-06-02T09:05:00+02:00"),
        ("2027-01-02T09:05:07", "2027-01-02T09:05:07+01:00", "2027-01-02T09:05:07+01:00"), ("2027-06-02T09:05Z", "2027-06-02T11:05:00+02:00", "2027-06-02T11:05:00+02:00"),
        ("2027-06-02T09:05:00-05:30", "2027-06-02T16:35:00+02:00", "2027-06-02T16:35:00+02:00"),
    ])
    func reading(text: String, start: String, end: String) throws {
        #expect(TimeText.text(try #require(TimeText.instant(text, in: berlin, isEnd: false)), in: berlin) == start)
        #expect(TimeText.text(try #require(TimeText.instant(text, in: berlin, isEnd: true)), in: berlin) == end)
    }

    @Test(arguments: ["", "2027-6-2", "2027-06-02 09:00", "2027-06-02T", "2027-06-02T9:00", "2027-06-02T24:00", "2027-06-02T09:00+2", "2027-06-02T09:00z",
                      "2027-06-02T09:00+15:00", "2027-06-02T09:00:00.", "2027-06-02x", "9999-99-99", "2027-06-02T09:00Zx", "2027-06-02T09:00:"])
    func refused(text: String) { #expect(TimeText.instant(text, in: berlin, isEnd: false) == nil) }

    @Test func offsets() {
        let newYork = Zone("America/New_York")!, kolkata = Zone("Asia/Kolkata")!
        #expect(TimeText.text(Instant(secondsSince1970: 0), in: newYork) == "1969-12-31T19:00:00-05:00")
        #expect(TimeText.text(Instant(secondsSince1970: 0), in: kolkata) == "1970-01-01T05:30:00+05:30")
    }
}
