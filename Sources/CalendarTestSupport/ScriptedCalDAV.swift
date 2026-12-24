import CalendarCore
package import HTTPCore
import JSON
import Synchronization

/// Answers like a CalDAV server that sends invitations by itself (RFC 4791 and RFC 6638), as far as PhotonCalendar uses that. Written
/// from the RFCs, never compared with a real one. It runs on loopback and only knows invented people.
package final class ScriptedCalDAV: HTTPHandler {
    package static let user = "alex", password = "pass word-1", address = "https://dav.example.com/dav/"
    private static let home = "/dav/calendars/alex/"

    package struct Seen: Sendable {
        package let host: String
        package let method: String
        package let path: String
        package let headers: [String: String]
        package let body: String
        package var isReading: Bool { ["PROPFIND", "REPORT", "OPTIONS"].contains(method) }
    }

    package enum Failure: Sendable {
        case status(Int, retryAfter: Int? = nil)
        /// Answers with this text and status 207.
        case text(String)
        case hangUp
        /// Does what was asked, but the answer gets lost.
        case hangUpAfterwards
        /// Does nothing, and can't give any event either from now on.
        case breakDown
    }

    /// Somebody but the owner heard of a change.
    package struct Told: Sendable, Equatable {
        package let file: String
        package let people: Set<String>

        package init(file: String, people: Set<String>) {
            self.file = file
            self.people = people
        }
    }

    private struct State {
        var files: [String: [String: (text: String, version: String)]] = [:]
        var readOnly: Set<String> = []
        var seen: [Seen] = []
        var failures: [Failure] = []
        var changeFailures: [Failure] = []
        var told: [Told] = []
        var lastVersion = 0
        var home = ScriptedCalDAV.home
        var addresses = ["mailto:alex@example.com", "/dav/principals/alex/", "mailto:alex@example.org"]
        var givesVersions = true
        var isLoginValid = true
        /// Says that there is more.
        var isCut = false
        var isBroken = false
        var tellsGuests = true
    }
    private let state = Mutex(State())
    package init() {}

    // MARK: What a test sets and sees

    package var seen: [Seen] { state.withLock { $0.seen } }
    package var told: [Told] { state.withLock { $0.told } }
    package func forgetSeen() { state.withLock { $0.seen = [] } }
    package func add(calendar name: String, isReadOnly: Bool = false) {
        state.withLock {
            $0.files[name] = [:]
            if isReadOnly { $0.readOnly.insert(name) }
        }
    }
    /// Somebody stores an object, and nobody hears of it.
    /// - Parameter events: the lines of each event, without `UID` and `DTSTAMP`.
    package func put(_ file: String, in calendar: String, uid: String? = nil, _ events: String...) {
        let all = events.map { "BEGIN:VEVENT\nUID:\(uid ?? file)\nDTSTAMP:20270101T000000Z\n\($0)\nEND:VEVENT\n" }.joined()
        put(file, in: calendar, text: "BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:x\n\(all)END:VCALENDAR\n")
    }
    package func put(_ file: String, in calendar: String, text: String) { state.withLock { Self.store(text, file, calendar, &$0) } }
    package func remove(_ file: String, in calendar: String) { state.withLock { $0.files[calendar]?[file] = nil } }
    package func text(_ file: String, in calendar: String) -> String? {
        state.withLock { $0.files[calendar]?[file]?.text }?.replacing("\r\n ", with: "").replacing("\r\n", with: "\n")
    }
    package func files(in calendar: String) -> [String] { state.withLock { ($0.files[calendar] ?? [:]).keys.sorted() } }
    package func fail(_ failures: Failure...) { state.withLock { $0.failures += failures } }
    package func failChanges(_ failures: Failure...) { state.withLock { $0.changeFailures += failures } }
    package func forgetFailures() { state.withLock { ($0.failures, $0.changeFailures) = ([], []) } }
    package func setHome(_ address: String) { state.withLock { $0.home = address } }
    package func setAddresses(_ addresses: [String]) { state.withLock { $0.addresses = addresses } }
    package func giveNoVersions() { state.withLock { $0.givesVersions = false } }
    package func endLogin() { state.withLock { $0.isLoginValid = false } }
    package func tellNobody() { state.withLock { $0.tellsGuests = false } }
    package func cutLists() { state.withLock { $0.isCut = true } }

    // MARK: Answering

    package func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        var headers: [String: String] = [:]
        for index in 0..<request.headers.count { headers[request.headers.nameString(at: index).lowercased()] = request.headers.valueString(at: index) }
        let received = try await request.body.collect(upTo: 1 << 21)
        let method = switch request.method { case .get: "GET"; case .put: "PUT"; case .delete: "DELETE"; case .options: "OPTIONS"; case .other(let token): "\(token)"; default: "?" }
        let seen = Seen(host: headers["host"] ?? "", method: method, path: request.string(of: request.path), headers: headers, body: received.readableView.string(in: received))
        let failure = state.withLock { state -> Failure? in
            state.seen.append(seen)
            if !seen.isReading, !state.changeFailures.isEmpty { return state.changeFailures.removeFirst() }
            return state.failures.isEmpty ? nil : state.failures.removeFirst()
        }
        switch failure {
        case .status(let code, let wait)?:
            var response = Self.answer(code)
            if let wait { response.headers.append(name: "Retry-After", value: "\(wait)") }
            return response
        case .text(let text)?: return Self.answer(207, text)
        case .hangUp?: throw CancellationError()
        case .breakDown?:
            state.withLock { $0.isBroken = true }
            throw CancellationError()
        case .hangUpAfterwards?:
            _ = answer(seen)
            throw CancellationError()
        case nil: return answer(seen)
        }
    }

    private func answer(_ request: Seen) -> HTTPResponse {
        let login = "Basic " + Base64.encode(Array("\(Self.user):\(Self.password)".utf8))
        guard state.withLock({ $0.isLoginValid }), request.headers["authorization"] == login else { return Self.answer(401) }
        return state.withLock { state in
            func list(_ responses: [String]) -> HTTPResponse {
                let cut = state.isCut ? "<d:response><d:href>\(request.path)</d:href><d:status>HTTP/1.1 507 Insufficient Storage</d:status></d:response>" : ""
                return Self.answer(207, """
                    <?xml version="1.0"?>
                    <!-- invented --><d:multistatus xmlns:d="DAV:" xmlns:cal="urn:ietf:params:xml:ns:caldav" xmlns:cs='http://calendarserver.org/ns/'>\(responses.joined())\(cut)</d:multistatus>
                    """)
            }
            func response(_ path: String, _ properties: String) -> String {
                """
                <d:response><d:href>\(path)</d:href><d:propstat><d:prop>\(properties)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
                <d:propstat><d:prop><cs:getctag/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>
                """
            }
            switch (request.method, request.path) {
            case ("PROPFIND", "/dav/"):
                return list([response("/dav/", "<d:current-user-principal><d:href>/dav/principals/alex/</d:href></d:current-user-principal>")])
            case ("PROPFIND", "/dav/principals/alex/"):
                let addresses = state.addresses.map { "<d:href preferred=\"1\">\($0)</d:href>" }.joined()
                return list([response(request.path, """
                    <cal:calendar-home-set><d:href>\(state.home)</d:href></cal:calendar-home-set><cal:calendar-user-address-set>\(addresses)</cal:calendar-user-address-set>
                    """)])
            case ("PROPFIND", Self.home):
                let calendars = state.files.keys.sorted().map { name in
                    let right = state.readOnly.contains(name) ? "<d:read/>" : "<d:write/>"
                    return response(Self.home + name + "/", """
                        <d:resourcetype><d:collection/><cal:calendar/></d:resourcetype><d:displayname>My \(name)</d:displayname>\
                        <d:current-user-privilege-set><d:privilege><d:read/></d:privilege><d:privilege>\(right)</d:privilege></d:current-user-privilege-set>\
                        <cal:supported-calendar-component-set><cal:comp name="VEVENT"/></cal:supported-calendar-component-set>
                        """)
                }
                let others = [
                    response(Self.home, "<d:resourcetype><d:collection/></d:resourcetype>"),
                    response(Self.home + "inbox/", "<d:resourcetype><d:collection/><cal:schedule-inbox/></d:resourcetype>"),
                    response(Self.home + "tasks/", """
                        <d:resourcetype><d:collection/><cal:calendar/></d:resourcetype>\
                        <cal:supported-calendar-component-set><cal:comp name="VTODO"/></cal:supported-calendar-component-set>
                        """),
                ]
                return list(others + calendars)
            default: break
            }
            guard request.path.hasPrefix(Self.home) else { return Self.answer(404) }
            let parts = request.path.dropFirst(Self.home.count).split(separator: "/", omittingEmptySubsequences: false).map { Self.decoded(String($0)) }
            guard parts.count == 2, let files = state.files[parts[0]] else { return Self.answer(404) }
            func item(_ name: String) -> String {
                if state.isBroken { return "<d:response><d:href>\(request.path + Self.encoded(name))</d:href><d:status>HTTP/1.1 500 Internal Server Error</d:status></d:response>" }
                let file = files[name]!, isWhole = request.method == "REPORT"
                return response(request.path + Self.encoded(name), "<d:getetag>\(file.version)</d:getetag>" + (isWhole ? "<cal:calendar-data>\(Self.escaped(file.text))</cal:calendar-data>" : ""))
            }
            switch request.method {
            case "OPTIONS":
                var response = Self.answer(200)
                response.headers.append(name: "DAV", value: "1, 3, access-control")
                response.headers.append(name: "DAV", value: "calendar-access" + (state.tellsGuests ? ", Calendar-Auto-Schedule" : ""))
                return response
            case "PROPFIND" where parts[1].isEmpty:
                return list([response(request.path, "<d:getetag/>")] + files.keys.sorted().map(item))
            case "REPORT" where request.body.contains("calendar-query"):
                guard let start = Self.between("start=\"", "\"", request.body).flatMap({ OccurrenceKey($0) }), case .instant(let from) = start,
                      let end = Self.between("end=\"", "\"", request.body).flatMap({ OccurrenceKey($0) }), case .instant(let to) = end,
                      let range = TimeSpan(from: from, to: to)
                else { return Self.answer(400) }
                return list(files.keys.sorted().filter { name in
                    guard let events = Self.events(files[name]!.text) else { return true }
                    let found = Expansion(events, in: range, daysIn: .utc, limit: 100)
                    return !found.dates.isEmpty || !found.unclear.isEmpty
                }.map(item))
            case "REPORT" where request.body.contains("calendar-multiget"):
                guard let link = Self.between("<D:href>", "</D:href>", request.body), link.hasPrefix(request.path) else { return Self.answer(400) }
                let name = Self.decoded(String(link.dropFirst(request.path.count)))
                return list([files[name] == nil ? "<d:response><d:href>\(link)</d:href><d:status>HTTP/1.1 404 Not Found</d:status></d:response>" : item(name)])
            case "PUT", "DELETE":
                guard !state.readOnly.contains(parts[0]) else { return Self.answer(403) }
                let old = files[parts[1]]
                if request.headers["if-none-match"] == "*", old != nil { return Self.answer(412) }
                if let version = request.headers["if-match"], version != old?.version { return Self.answer(412) }
                let isNew = old == nil
                if request.method == "DELETE" {
                    guard let old else { return Self.answer(404) }
                    Self.tell(old.text, nil, parts[1], &state)
                    state.files[parts[0]]![parts[1]] = nil
                    return Self.answer(204)
                }
                guard request.headers["content-type"]?.hasPrefix("text/calendar") == true, Self.events(request.body)?.isEmpty == false else { return Self.answer(400) }
                Self.tell(old?.text, request.body, parts[1], &state)
                Self.store(request.body, parts[1], parts[0], &state)
                var response = Self.answer(isNew ? 201 : 204)
                if state.givesVersions { response.headers.append(name: "ETag", value: state.files[parts[0]]![parts[1]]!.version) }
                return response
            default: return Self.answer(405)
            }
        }
    }

    // MARK: Parts

    private static func store(_ text: String, _ file: String, _ calendar: String, _ state: inout State) {
        state.lastVersion += 1
        state.files[calendar]?[file] = (text, "\"v\(state.lastVersion)\"")
    }

    private static func events(_ text: String) -> [Event]? {
        guard let object = try? ICalendar(Array(text.utf8)) else { return nil }
        let owners = Set(["alex@example.com", "alex@example.org"].compactMap(EmailAddress.init))
        return try? ICalendarReader(calendar: CalendarID("c")!, owners: owners, zone: .utc).events(in: object, id: EventID("x")!, version: EventVersion("1")!)
    }

    /// The owner's own event: the guests of everything that is different. Another one's: the organizer.
    private static func tell(_ old: String?, _ new: String?, _ file: String, _ state: inout State) {
        let before = old.flatMap(events) ?? [], after = new.flatMap(events) ?? []
        var people: Set<String> = []
        for event in before.filter({ !after.contains($0) }) + after.filter({ !before.contains($0) }) {
            switch event.organizer {
            case .other(let person): people.insert(person.address?.text.untrustedValue ?? "?")
            case .unknown: people.insert("?")
            case .owner: for guest in event.guests.items where !guest.isOwner { people.insert(guest.person.address?.text.untrustedValue ?? "?") }
            }
        }
        if !people.isEmpty { state.told.append(Told(file: file, people: people)) }
    }

    private static func answer(_ status: Int, _ xml: String = "") -> HTTPResponse {
        var response = HTTPResponse(status: HTTPStatus(code: status))
        if !xml.isEmpty { response.headers.append(name: "Content-Type", value: "application/xml; charset=utf-8") }
        response.body = .bytes(ByteBuffer(bytes: xml.utf8))
        return response
    }

    private static func between(_ start: String, _ end: String, _ text: String) -> String? {
        guard let first = text.firstRange(of: start), let last = text[first.upperBound...].firstRange(of: end) else { return nil }
        return String(text[first.upperBound..<last.lowerBound])
    }
    private static func escaped(_ text: String) -> String { text.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing("\r", with: "&#13;") }
    /// Leaves `@` as it is, as some servers do.
    private static func encoded(_ text: String) -> String {
        text.utf8.map { byte in
            switch byte {
            case 0x30...0x39, 0x40...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F: String(UnicodeScalar(byte))
            default: "%" + (byte < 16 ? "0" : "") + String(byte, radix: 16)
            }
        }.joined()
    }
    private static func decoded(_ text: String) -> String {
        var bytes: [UInt8] = [], rest = Array(text.utf8)[...]
        while let byte = rest.popFirst() {
            if byte == UInt8(ascii: "%"), rest.count >= 2, let value = UInt8(String(decoding: rest.prefix(2), as: UTF8.self), radix: 16) {
                bytes.append(value)
                rest = rest.dropFirst(2)
            } else { bytes.append(byte) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
