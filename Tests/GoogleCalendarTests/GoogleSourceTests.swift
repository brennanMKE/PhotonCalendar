import AuditLog
import CalendarCore
import CalendarTestSupport
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
import Testing
import ProviderHTTP

@testable import GoogleCalendar

private let main = CalendarID("alex@example.com")!
private let now = Instant(secondsSince1970: 1_811_900_000)
private let app = GoogleApp(id: "app-1.apps.example.com", secret: "app-secret")!
private func at(_ hours: Int) -> Instant { Instant(secondsSince1970: now.secondsSince1970 + hours * 3600) }
private func range(_ from: Int, _ to: Int) -> TimeSpan { TimeSpan(from: at(from), to: at(to))! }

private func item(_ id: String, _ from: Int, _ to: Int, _ more: String = "") -> ScriptedGoogle.Item {
    func time(_ hours: Int) -> String { #"{"dateTime":"\#(InternetTime.text(at(hours), in: .utc)!)"}"# }
    let owner = #"{"email":"alex@example.com","self":true}"#
    return .init(id: id, start: at(from), end: at(to), json:
        #"{"id":"\#(id)","etag":"\"1\"","status":"confirmed","summary":"\#(id)","creator":\#(owner),"organizer":\#(owner),"start":\#(time(from)),"end":\#(time(to))\#(more)}"#)
}

/// A scripted Google on loopback, with a client that takes it for the real one.
struct GoogleSetup {
    let google = ScriptedGoogle()
    let clock = ManualClock()

    func run(_ body: (ProviderClient) async throws -> Void) async throws {
        let server = Server(listeners: [try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))], protocols: [HTTP1()], handler: google)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            let port = try #require(try await server.waitUntilRunning().first).port
            let client = ProviderClient { _ in .tcp(host: "127.0.0.1", port: port) }
            try await body(client)
            await client.close()
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    func source(_ client: ProviderClient, now: @escaping @Sendable () -> Instant = { GoogleCalendarTests.now }) -> GoogleSource {
        GoogleSource(login: GoogleLogin(account: "a", app: app, scopes: [.freeBusy], refreshToken: Secret("refresh-1")!), connection: client, clock: clock, now: now)
    }

    /// Lets every pause pass at once.
    func skippingPauses<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    if clock.sleeperCount > 0 { clock.advance(by: .seconds(10)) }
                    try await Task.sleep(for: .milliseconds(1))
                }
                return nil
            }
            defer { group.cancelAll() }
            return try await body()
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct GoogleSourceTests {
    private let setup = GoogleSetup()
    private var google: ScriptedGoogle { setup.google }

    init() {
        let series = #","recurringEventId":"gym","originalStartTime":{"dateTime":"\#(InternetTime.text(at(30), in: .utc)!)"}"#
        google.add(calendar: "alex@example.com", isMain: true, [
            item("a", 1, 2), item("b", 3, 4, #","transparency":"transparent""#), item("gym_1", 31, 32, series), item("c", 5, 6), item("far", 900, 901),
        ])
        google.add(calendar: "team/x@example.com", role: "reader", [item("d", 1, 3)])
    }

    @Test func calendars() async throws {
        try await setup.run { client in
            let list = try await setup.source(client).calendars()
            #expect(list.map(\.id.value) == ["alex@example.com", "team/x@example.com"] && list.map(\.isWritable) == [true, false])
        }
    }

    @Test func eventsInPages() async throws {
        try await setup.run { client in
            let source = setup.source(client)
            let list = try await source.events(in: main, overlapping: range(0, 100))
            #expect(list.events.map(\.id.value) == ["a", "b", "c", "gym_1"] && !list.isCut && list.events.allSatisfy { $0.organizer == .owner })
            #expect(google.calendarRequests.filter { $0.path.hasSuffix("/events") }.count == 2)
            // The id has a slash in it.
            let team = try await source.events(in: CalendarID("team/x@example.com")!, overlapping: range(0, 100))
            #expect(team.events.map(\.id.value) == ["d"])
            #expect(google.seen.allSatisfy { $0.isReading || $0.path == "/token" })
        }
    }

    @Test func oneEvent() async throws {
        try await setup.run { client in
            let source = setup.source(client), gym = EventID("gym_1")!
            let list = try await source.event(gym, in: main)
            #expect(try list.date(of: gym, key: .instant(at(30)))?.time.span(daysIn: .utc) == range(31, 32))
            #expect(try list.date(of: gym, key: .instant(at(31))) == nil)
            #expect(try await source.event(EventID("none")!, in: main) == EventList([]))
            google.fail(.text(#"{"id":"x","etag":"1","recurrence":["RRULE:FREQ=DAILY"],"start":{"date":"2027-06-02"},"end":{"date":"2027-06-03"}}"#))
            // Without the id that its dates share, nobody knows whether some were changed.
            let series = try await source.event(EventID("x")!, in: main)
            #expect(series.events.count == 1 && series.isCut)
            // They would stand for the calendar itself.
            google.forgetSeen()
            for id in [".", ".."] { #expect(try await source.event(EventID(id)!, in: main) == EventList([])) }
            #expect(google.seen.isEmpty)
            // Another event than the one asked for.
            google.fail(.text(item("y", 1, 2).json))
            await #expect(throws: SourceError.unreadable) { try await source.event(EventID("x")!, in: main) }
        }
    }

    /// An agent with only `availability` causes nothing else.
    @Test func onlyFreeBusyIsAskedFor() async throws {
        try await setup.run { client in
            let source = setup.source(client)
            let times = try await source.busyTimes(in: [main, CalendarID("team/x@example.com")!], range: range(0, 24), daysIn: .utc)
            #expect(times?.busy == [range(1, 3), range(5, 6)])
            #expect(google.calendarRequests.map(\.path) == ["/calendar/v3/freeBusy"])
            // Long ranges are asked for in pieces, and joined again.
            google.forgetSeen()
            let long = try await source.busyTimes(in: [main], range: range(0, 24 * 150), daysIn: .utc)
            #expect(long?.busy.count == 4 && google.calendarRequests.count == 3)
            await #expect(throws: SourceError.refused) { try await source.busyTimes(in: [CalendarID("other")!], range: range(0, 1), daysIn: .utc) }
        }
    }

    @Test func accessTokens() async throws {
        try await setup.run { client in
            let source = setup.source(client)
            func tokens() -> Int { google.seen.count { $0.path == "/token" } }
            _ = try await source.calendars()
            _ = try await source.calendars()
            #expect(tokens() == 1)
            google.endAccessTokens()
            _ = try await source.calendars()
            #expect(tokens() == 2)
            google.endLogin()
            await #expect(throws: SourceError.loginRefused) { try await source.calendars() }
            // A new token that isn't accepted either isn't tried for ever.
            let other = setup.source(client)
            google.forgetSeen()
            _ = google.allow(page: "https://accounts.google.com/x?state=s")
            google.fail(.status(401), .status(401))
            await #expect(throws: SourceError.loginRefused) { try await other.calendars() }
            #expect(tokens() == 2)
        }
    }

    @Test func failuresThatPass() async throws {
        try await setup.run { client in
            let source = setup.source(client)
            for failure in [
                ScriptedGoogle.Failure.status(500), .status(503, retryAfter: 2), .status(429), .status(403, reason: "userRateLimitExceeded"), .hangUp,
            ] {
                google.forgetSeen()
                google.fail(failure, failure)
                let list = try await setup.skippingPauses { try await source.calendars() }
                #expect(list.count == 2 && google.calendarRequests.count == 3)
            }
        }
    }

    @Test func failuresThatStay() async throws {
        try await setup.run { client in
            let source = setup.source(client)
            func problem() async throws -> SourceError? {
                google.forgetSeen()
                return try await setup.skippingPauses {
                    do throws(SourceError) { _ = try await source.calendars(); return nil } catch { return error }
                }
            }
            google.fail(.status(500), .status(500), .status(500))
            let found1 = try await problem()
            #expect(found1 == .unavailable && google.calendarRequests.count == 3)
            for (failure, error) in [
                (ScriptedGoogle.Failure.status(403, reason: "forbidden"), SourceError.refused), (.status(404), .refused), (.status(400), .refused),
                (.status(302), .unreadable), (.text("<html>"), .unreadable), (.text(#"{"items":[{}]}"#), .unreadable), (.text(#"{"items":7}"#), .unreadable),
            ] {
                google.fail(failure)
                let found2 = try await problem()
                #expect(found2 == error && google.calendarRequests.count == 1)
            }
            // The same page again and again.
            let page = ScriptedGoogle.Failure.text(#"{"items":[],"nextPageToken":"p"}"#)
            google.fail(page, page)
            let found3 = try await problem()
            #expect(found3 == .unreadable && google.calendarRequests.count == 2)
        }
    }

    /// Google asks for a longer pause than an agent waits. Until then nothing is sent.
    @Test func aLongPause() async throws {
        let time = MutableTime()
        try await setup.run { client in
            let source = setup.source(client, now: { time.now })
            google.fail(.status(429, retryAfter: 60))
            await #expect(throws: SourceError.tooManyRequests) { try await source.calendars() }
            await #expect(throws: SourceError.tooManyRequests) { try await source.calendars() }
            #expect(google.calendarRequests.count == 1)
            time.advance(by: 61)
            let list = try await source.calendars()
            #expect(list.count == 2)
        }
    }

    @Test func manyEventsAreCutOff() async throws {
        google.add(calendar: "many", (0..<60).map { item("m\($0)", $0, $0 + 1) })
        try await setup.run { client in
            let list = try await setup.source(client).events(in: CalendarID("many")!, overlapping: range(0, 100))
            #expect(list.isCut && list.events.count == 40)
        }
    }
}

final class MutableTime: Sendable {
    private let offset = ManualClock()
    var now: Instant { Instant(secondsSince1970: GoogleCalendarTests.now.secondsSince1970 + Int(offset.now.offset.components.seconds)) }
    func advance(by seconds: Int) { offset.advance(by: .seconds(seconds)) }
}

@Suite(.timeLimit(.minutes(1))) struct GoogleSignInTests {
    private let setup = GoogleSetup()
    private func attempt(_ scopes: Set<GoogleScope> = [.calendarList, .readEvents]) -> GoogleSignIn {
        GoogleSignIn(app: app, scopes: scopes, returnAddress: "http://127.0.0.1:50123/signed-in")
    }

    @Test func thePage() throws {
        let signIn = attempt(), page = signIn.page
        #expect(page.hasPrefix("https://accounts.google.com/o/oauth2/v2/auth?client_id=app-1.apps.example.com&redirect_uri=http%3A%2F%2F127.0.0.1%3A50123%2Fsigned-in&"))
        #expect(page.contains("&code_challenge_method=S256&") && !page.contains(signIn.verifier) && !page.contains("app-secret"))
        #expect(page.contains("scope=https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fcalendar.calendarlist.readonly%20https"))
        #expect(signIn.state.count == 43 && signIn.verifier.count == 43 && signIn.state != signIn.verifier && attempt().state != signIn.state)
    }

    @Test func signingInAndOut() async throws {
        try await setup.run { client in
            let host = GoogleSignInHost(client: client)
            var signIn = attempt()
            let query = try #require(setup.google.allow(page: signIn.page))
            let code = try signIn.code(from: query)
            let login = try await host.login(for: "home", code: code, of: signIn)
            #expect(login.account == "home" && login.scopes == [.calendarList, .readEvents])
            #expect(try await host.accessToken(for: login).lifetime == 3599)
            // The code works once.
            let used = signIn
            await #expect(throws: SignInError.refused) { try await host.login(for: "home", code: code, of: used) }
            try await host.revoke(login)
            await #expect(throws: SignInError.refused) { try await host.accessToken(for: login) }
            // It has ended already, so that is fine.
            try await host.revoke(login)
        }
    }

    /// Somebody who saw the code can't use it.
    @Test func aCodeOfAnotherAttempt() async throws {
        try await setup.run { client in
            var signIn = attempt()
            let query = try #require(setup.google.allow(page: signIn.page)), code = try signIn.code(from: query)
            let other = attempt()
            await #expect(throws: SignInError.refused) { try await GoogleSignInHost(client: client).login(for: "home", code: code, of: other) }
        }
    }

    @Test func otherScopesThanAskedFor() async throws {
        try await setup.run { client in
            for scope in [GoogleScope.calendarList.rawValue, attempt().scopes.map(\.rawValue).joined(separator: " ") + " " + GoogleScope.changeEvents.rawValue] {
                var signIn = attempt()
                let query = try #require(setup.google.allow(page: signIn.page, scope: scope)), code = try signIn.code(from: query)
                let used = signIn
                await #expect(throws: SignInError.otherScopes) { try await GoogleSignInHost(client: client).login(for: "home", code: code, of: used) }
            }
        }
    }

    @Test func answersThatDoNotBelongHere() throws {
        var signIn = attempt()
        let state = signIn.state
        for query in [
            "", "code=c", "state=x&code=c", "state=\(state)&code=c&iss=https%3A%2F%2Fevil.example", "state=\(state)&state=\(state)&code=c", "state=\(state)&code=%zz",
        ] {
            #expect(throws: SignInError.notThisSignIn) { try signIn.code(from: query) }
        }
        // None of them ended the attempt.
        #expect(try signIn.code(from: "state=\(state)&code=4%2Fabc").reveal() == "4/abc")
        #expect(throws: SignInError.notThisSignIn) { try signIn.code(from: "state=\(state)&code=again") }

        var refused = attempt()
        let no = "error=access_denied&state=\(refused.state)"
        #expect(throws: SignInError.denied) { try refused.code(from: no) }
    }
}

@Suite struct LoginFileTests {
    private func inFolder(_ body: (String) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.path + "/logins-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try body(folder)
    }

    private func login(_ account: String, _ token: String) -> GoogleLogin {
        GoogleLogin(account: account, app: app, scopes: [.freeBusy, .readEvents], refreshToken: Secret(token)!)
    }

    @Test func storing() throws {
        try inFolder { folder in
            let file = LoginFile(folder: folder)
            #expect(try file.login(for: "home") == nil)
            for login in [login("home", "one"), login("work", "two"), login("home", "three")] { try file.store(login) }
            #expect(try file.login(for: "home") == login("home", "three") && file.login(for: "work") == login("work", "two"))
            try file.remove("home")
            #expect(try file.login(for: "home") == nil && file.login(for: "work") != nil)
            #expect(!"\(login("home", "pssst"))".contains("pssst") && !"\(login("home", "pssst"))".contains("app-secret"))
        }
    }

    @Test func damaged() throws {
        try inFolder { folder in
            let file = LoginFile(folder: folder), path = folder + "/" + LoginFile.name
            try file.store(login("home", "one"))
            let good = try String(contentsOfFile: path, encoding: .utf8)
            for text in ["", "{}", good + "x", good.replacing("\"version\":1", with: "\"version\":2"), good.replacing("calendar.freebusy", with: "calendar.all"),
                         good.replacing("\"one\"", with: "\"\"")] {
                try Data(text.utf8).write(to: URL(fileURLWithPath: path))
                #expect(throws: LoginFileError.damaged) { try file.login(for: "home") }
                // A damaged file isn't replaced, because it may hold other logins.
                #expect(throws: LoginFileError.damaged) { try file.store(login("home", "two")) }
            }
        }
    }
}
