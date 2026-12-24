package import CalendarCore
package import HTTPCore
import JSON
import Synchronization

/// Answers like Google's Calendar API and its host for logins, as far as PhotonCalendar uses them. Written from Google's
/// reference, never compared with the real one. It runs on loopback and only knows invented people.
package final class ScriptedGoogle: HTTPHandler {
    /// One event as Google lists it: single events, and each date of a series.
    package struct Item: Sendable {
        package let id: String
        package let start: Instant
        package let end: Instant
        package let json: String

        package init(id: String, start: Instant, end: Instant, json: String) {
            self.id = id
            self.start = start
            self.end = end
            self.json = json
        }
    }

    package struct Seen: Sendable {
        package let host: String
        package let method: String
        package let path: String
        package let query: String
        package let body: String
        package var ifMatch: String?
        package var isReading: Bool { method == "GET" || (method == "POST" && path == "/calendar/v3/freeBusy") }
    }

    package enum Failure: Sendable {
        case status(Int, reason: String = "", retryAfter: Int? = nil)
        /// Answers with this text and status 200.
        case text(String)
        case hangUp
        /// Does what was asked, but the answer gets lost.
        case hangUpAfterwards
    }

    private struct State {
        /// Calendars by id, with the JSON of their entry in the list.
        var calendars: [(id: String, entry: String)] = []
        var items: [String: [Item]] = [:]
        var seen: [Seen] = []
        var failures: [Failure] = []
        var changeFailures: [Failure] = []
        var told: [Told] = []
        var lastVersion = 100
        var pageSize = 2
        var accessTokens: Set<String> = []
        var tokensGiven = 0
        var refreshToken = "refresh-1"
        var isLoginValid = true
        /// What the owner allowed on the page, and the code that stands for it.
        var code: (text: String, challenge: String, returnAddress: String, scope: String)?
    }

    private let state = Mutex(State())
    package init() {}

    // MARK: What a test sets and sees

    package var seen: [Seen] { state.withLock { $0.seen } }
    /// Requests to the Calendar API.
    package var calendarRequests: [Seen] { seen.filter { $0.host == "www.googleapis.com" } }
    package func forgetSeen() { state.withLock { $0.seen = [] } }

    package func add(calendar id: String, role: String = "owner", isMain: Bool = false, _ items: [Item] = []) {
        let entry = #"{"kind":"calendar#calendarListEntry","id":"\#(id)","summary":"\#(id)","accessRole":"\#(role)"\#(isMain ? #","primary":true"# : "")}"#
        state.withLock { state in
            state.calendars.append((id, entry))
            state.items[id] = items.sorted { $0.start < $1.start }
        }
    }

    /// Somebody but the owner heard of a change that was carried out.
    package struct Told: Sendable, Equatable {
        package let event: String
        package let people: Set<String>
        package let query: String
    }
    package var told: [Told] { state.withLock { $0.told } }

    package func forgetFailures() { state.withLock { ($0.failures, $0.changeFailures) = ([], []) } }
    /// The next requests to the Calendar API fail like this, one after the other.
    package func fail(_ failures: Failure...) { state.withLock { $0.failures += failures } }
    /// The next requests that change something fail like this. Others work.
    package func failChanges(_ failures: Failure...) { state.withLock { $0.changeFailures += failures } }

    /// The JSON of an event as it is now.
    package func event(_ id: String, in calendar: String) -> String? { state.withLock { $0.items[calendar]?.first { $0.id == id }?.json } }
    package func eventIDs(in calendar: String) -> [String] { state.withLock { $0.items[calendar]?.map(\.id) ?? [] } }

    /// The owner changes an event, in Google's own app.
    package func edit(_ id: String, in calendar: String, title: String) {
        state.withLock { state in
            guard let index = state.items[calendar]?.firstIndex(where: { $0.id == id }), let old = Self.value(state.items[calendar]![index].json) else { return }
            _ = Self.store(.changed(old, [.init("summary", .string(title))]), as: id, in: calendar, &state)
        }
    }
    package func edit(_ id: String, in calendar: String, replacing text: String, with new: String) {
        state.withLock { state in
            guard let index = state.items[calendar]?.firstIndex(where: { $0.id == id }), let value = Self.value(state.items[calendar]![index].json.replacing(text, with: new)) else { return }
            _ = Self.store(.read(value), as: id, in: calendar, &state)
        }
    }
    package func endAccessTokens() { state.withLock { $0.accessTokens = [] } }
    package func endLogin() { state.withLock { $0.isLoginValid = false; $0.accessTokens = [] } }

    /// What Google's page does after the owner said yes: returns the query that the browser brings back.
    package func allow(page: String, scope: String? = nil) -> String? {
        guard let query = page.split(separator: "?").last, let fields = Self.fields(String(query)), let state = fields["state"] else { return nil }
        self.state.withLock {
            $0.code = ("code-1", fields["code_challenge"] ?? "", fields["redirect_uri"] ?? "", scope ?? fields["scope"] ?? "")
            $0.isLoginValid = true
        }
        return "state=\(state)&iss=https%3A%2F%2Faccounts.google.com&code=code-1&scope=x"
    }

    // MARK: Answering

    package func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        var headers: [String: String] = [:]
        for index in 0..<request.headers.count { headers[request.headers.nameString(at: index).lowercased()] = request.headers.valueString(at: index) }
        let received = try await request.body.collect(upTo: 1 << 20), body = received.readableView.string(in: received)
        var seen = Seen(host: headers["host"] ?? "", method: "\(request.method)".uppercased(), path: request.string(of: request.path),
                        query: request.string(of: request.query), body: body)
        seen.ifMatch = headers["if-match"]
        let isChange = seen.host == "www.googleapis.com" && !seen.isReading
        let failure = state.withLock { state -> Failure? in
            state.seen.append(seen)
            if isChange, !state.changeFailures.isEmpty { return state.changeFailures.removeFirst() }
            return seen.host == "www.googleapis.com" && !state.failures.isEmpty ? state.failures.removeFirst() : nil
        }
        switch failure {
        case .status(let code, let reason, let wait)?:
            var response = Self.answer(code, #"{"error":{"errors":[{"domain":"usageLimits","reason":"\#(reason)","message":"m"}],"code":\#(code),"message":"m"}}"#)
            if let wait { response.headers.append(name: "Retry-After", value: "\(wait)") }
            return response
        case .text(let text)?: return Self.answer(200, text)
        case .hangUp?: throw CancellationError()
        case .hangUpAfterwards?:
            _ = calendar(seen, received)
            throw CancellationError()
        case nil: break
        }
        if seen.host == "oauth2.googleapis.com" { return signIn(seen) }
        guard let token = headers["authorization"]?.split(separator: " ").last.map(String.init), state.withLock({ $0.accessTokens.contains(token) }) else {
            return Self.answer(401, #"{"error":{"errors":[{"domain":"global","reason":"authError"}],"code":401}}"#)
        }
        return calendar(seen, received)
    }

    private func signIn(_ request: Seen) -> HTTPResponse {
        guard request.method == "POST", let fields = Self.fields(request.body) else { return Self.answer(400, "{}") }
        let refused = Self.answer(400, #"{"error":"invalid_grant"}"#)
        return state.withLock { state in
            func token(_ more: String) -> HTTPResponse {
                state.tokensGiven += 1
                let token = "access-\(state.tokensGiven)"
                state.accessTokens.insert(token)
                return Self.answer(200, #"{"access_token":"\#(token)","expires_in":3599,"token_type":"Bearer"\#(more)}"#)
            }
            switch (request.path, fields["grant_type"]) {
            case ("/token", "authorization_code"):
                // It works once, and only with the text whose hash was sent before.
                guard let code = state.code, fields["code"] == code.text, fields["redirect_uri"] == code.returnAddress else { return refused }
                state.code = nil
                let hash = Base64.encodeForURL(SHA256.bytes(SHA256.digest(Array((fields["code_verifier"] ?? "").utf8))))
                guard hash == code.challenge else { return refused }
                return token(#","refresh_token":"\#(state.refreshToken)","scope":"\#(code.scope)""#)
            case ("/token", "refresh_token"):
                guard state.isLoginValid, fields["refresh_token"] == state.refreshToken else { return refused }
                return token("")
            case ("/revoke", _):
                guard state.isLoginValid, fields["token"] == state.refreshToken else { return refused }
                state.isLoginValid = false
                state.accessTokens = []
                return Self.answer(200, "")
            default: return Self.answer(404, "{}")
            }
        }
    }

    private func calendar(_ request: Seen, _ body: ByteBuffer) -> HTTPResponse {
        let missing = Self.answer(404, #"{"error":{"errors":[{"domain":"global","reason":"notFound"}],"code":404}}"#)
        let parts = request.path.split(separator: "/").map { Self.decoded(String($0)) ?? "" }
        let fields = Self.fields(request.query) ?? [:]
        return state.withLock { state in
            func page(_ all: [String]) -> HTTPResponse {
                let first = fields["pageToken"].flatMap(Int.init) ?? 0, last = min(all.count, first + state.pageSize)
                let next = last < all.count ? #","nextPageToken":"\#(last)""# : ""
                return Self.answer(200, #"{"kind":"list","items":[\#(all[min(first, last)..<last].joined(separator: ","))]\#(next)}"#)
            }
            switch (request.method, parts.dropFirst(2).first, parts.count) {
            case ("GET", "users", 5): return page(state.calendars.map(\.entry))
            case ("GET", "calendars", 5) where parts[4] == "events":
                guard let items = state.items[parts[3]] else { return missing }
                if let shared = fields["iCalUID"] {
                    return page(items.map(\.json).filter { Self.value($0)?.text("iCalUID") == shared })
                }
                guard let from = fields["timeMin"].flatMap(InternetTime.init)?.instant, let to = fields["timeMax"].flatMap(InternetTime.init)?.instant,
                      fields["singleEvents"] == "true"
                else { return Self.answer(400, "{}") }
                return page(items.filter { $0.start < to && $0.end > from && !$0.json.contains(#""recurrence""#) }.map(\.json))
            case ("GET", "calendars", 6) where parts[4] == "events":
                guard let item = state.items[parts[3]]?.first(where: { $0.id == parts[5] }) else { return missing }
                return Self.answer(200, item.json)
            case ("POST", "calendars", 5) where parts[4] == "events":
                guard state.items[parts[3]] != nil, let new = Self.value(request.body), let id = new.text("id") else { return missing }
                guard !state.items[parts[3]]!.contains(where: { $0.id == id }) else { return Self.answer(409, #"{"error":{"code":409,"errors":[{"reason":"duplicate"}]}}"#) }
                let owner: JSONOutput = ["email": .string("alex@example.com"), "self": .boolean(true)]
                let event = JSONOutput.changed(new, [
                    .init("status", "confirmed"), .init("iCalUID", .string(id + "@google.com")), .init("creator", owner), .init("organizer", owner),
                ])
                Self.tell(nil, new, id, in: parts[3], request.query, &state)
                return Self.store(event, as: id, in: parts[3], &state) ?? Self.answer(400, "{}")
            case ("PUT", "calendars", 6), ("DELETE", "calendars", 6):
                guard parts[4] == "events", let index = state.items[parts[3]]?.firstIndex(where: { $0.id == parts[5] }),
                      let old = Self.value(state.items[parts[3]]![index].json)
                else { return missing }
                if let version = request.ifMatch, version != old.text("etag") { return Self.answer(412, #"{"error":{"code":412}}"#) }
                if request.method == "DELETE" {
                    guard old.text("status") != "cancelled" else { return Self.answer(410, #"{"error":{"code":410}}"#) }
                    Self.tell(old, nil, parts[5], in: parts[3], request.query, &state)
                    _ = Self.store(.changed(old, [.init("status", "cancelled")]), as: parts[5], in: parts[3], &state)
                    return Self.answer(204, "")
                }
                guard let new = Self.value(request.body) else { return Self.answer(400, "{}") }
                Self.tell(old, new, parts[5], in: parts[3], request.query, &state)
                return Self.store(.read(new), as: parts[5], in: parts[3], &state) ?? Self.answer(400, "{}")
            case ("POST", "freeBusy", 3):
                let value = body.withReadableSpan { try? JSONReader.read($0).value }
                guard let from = value?.text("timeMin").flatMap(InternetTime.init)?.instant, let to = value?.text("timeMax").flatMap(InternetTime.init)?.instant
                else { return Self.answer(400, "{}") }
                let answers = (value?.list("items") ?? []).compactMap { $0.text("id") }.map { id in
                    guard let items = state.items[id] else { return #""\#(id)":{"errors":[{"domain":"global","reason":"notFound"}],"busy":[]}"# }
                    let busy = items.filter { $0.start < to && $0.end > from && !$0.json.contains(#""transparent""#) }.map {
                        #"{"start":"\#(InternetTime.text(max($0.start, from), in: .utc)!)","end":"\#(InternetTime.text(min($0.end, to), in: .utc)!)"}"#
                    }
                    return #""\#(id)":{"busy":[\#(busy.joined(separator: ","))]}"#
                }
                return Self.answer(200, #"{"kind":"calendar#freeBusy","calendars":{\#(answers.joined(separator: ","))}}"#)
            default: return missing
            }
        }
    }

    /// Writes down who hears of a change: the guests before and after, those of single dates, and whoever invited the owner.
    private static func tell(_ old: JSONValue?, _ new: JSONValue?, _ id: String, in calendar: String, _ query: String, _ state: inout State) {
        let dates = (state.items[calendar] ?? []).compactMap { value($0.json) }.filter { $0.text("recurringEventId") == id && $0.text("status") != "cancelled" }
        var people: Set<String> = []
        for event in [old, new].compactMap({ $0 }) + dates {
            for person in (event.list("attendees") ?? []) + [event.member("organizer")].compactMap({ $0 }) where person.flag("self") != true {
                people.insert(person.text("email") ?? "?")
            }
        }
        if !people.isEmpty { state.told.append(Told(event: id, people: people, query: query)) }
    }

    /// Gives the event a new version. Nil if it isn't one.
    private static func store(_ event: JSONOutput, as id: String, in calendar: String, _ state: inout State) -> HTTPResponse? {
        guard let read = value(text(event)), let start = moment(read.member("start")), let end = moment(read.member("end")), start <= end else { return nil }
        state.lastVersion += 1
        let json = text(.changed(read, [.init("etag", .string("\"\(state.lastVersion)\""))]))
        state.items[calendar]?.removeAll { $0.id == id }
        state.items[calendar]?.append(Item(id: id, start: start, end: end, json: json))
        state.items[calendar]?.sort { $0.start < $1.start }
        return answer(200, json)
    }

    private static func value(_ json: String) -> JSONValue? { ByteBuffer(bytes: json.utf8).withReadableSpan { try? JSONReader.read($0).value } }
    private static func text(_ json: JSONOutput) -> String {
        let bytes = json.bytes
        return bytes.readableView.string(in: bytes)
    }
    private static func moment(_ point: JSONValue?) -> Instant? {
        if let time = point?.text("dateTime") { return InternetTime(time)?.instant }
        return point?.text("date").flatMap { InternetTime($0) }.flatMap { CivilTime(date: $0.date, hour: 0, minute: 0) }.map { ZonedTime($0, in: .utc).instant }
    }

    private static func answer(_ status: Int, _ json: String) -> HTTPResponse {
        var response = HTTPResponse(status: HTTPStatus(code: status))
        response.headers.append(name: "Content-Type", value: "application/json; charset=UTF-8")
        response.body = .bytes(ByteBuffer(bytes: json.utf8))
        return response
    }

    private static func fields(_ text: String) -> [String: String]? {
        var fields: [String: String] = [:]
        for part in text.split(separator: "&") {
            let sides = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard sides.count == 2, let name = decoded(String(sides[0])), let value = decoded(String(sides[1])) else { return nil }
            fields[name] = value
        }
        return fields
    }

    private static func decoded(_ text: String) -> String? {
        var bytes: [UInt8] = [], rest = text.utf8[...]
        while let byte = rest.popFirst() {
            guard byte == UInt8(ascii: "%") else { bytes.append(byte); continue }
            guard rest.count >= 2, let value = UInt8(String(decoding: rest.prefix(2), as: UTF8.self), radix: 16) else { return nil }
            bytes.append(value)
            rest = rest.dropFirst(2)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
