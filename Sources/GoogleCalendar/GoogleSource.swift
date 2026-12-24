package import CalendarCore
import HTTPCore
import JSON
import Synchronization

/// Reads calendars through Google's Calendar API.
///
/// **This type only sends requests that read:** `GET`, and `POST /freeBusy`. ``GoogleWriter`` sends the others.
///
/// Google expands repeating events itself here (`singleEvents`), so what an agent sees are the same dates that the owner
/// sees in Google's own app.
package final class GoogleSource: CalendarSource {
    package enum Limit {
        static let pageSize = 250, pages = 20
        /// Google's own limit for one free/busy request.
        static let calendarsAtOnce = 50
        /// Google doesn't say how long a range can be, so longer ones are asked for in pieces.
        static let secondsAtOnce = 60 * 86_400
        static let attempts = 3
    }

    let connection: any ProviderConnection
    let tokens: AccessTokens
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Instant
    private struct State {
        /// The address of the login, once the list of calendars was read.
        var owner: EmailAddress?
        /// Google asked to send nothing before this.
        var pauseEnds: Instant?
    }
    private let state = Mutex(State())

    /// - Parameter clock: for the pauses before Google is asked again.
    package convenience init(
        login: GoogleLogin, client: ProviderClient, now: @escaping @Sendable () -> Instant, clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.init(login: login, connection: client, clock: clock, now: now)
    }

    init(login: GoogleLogin, connection: any ProviderConnection, clock: any Clock<Duration>, now: @escaping @Sendable () -> Instant) {
        self.connection = connection
        self.clock = clock
        self.now = now
        tokens = AccessTokens(login: login, host: GoogleSignInHost(connection: connection), now: now)
    }

    // MARK: Reading

    package func calendars() async throws(SourceError) -> [CalendarEntry] {
        let target = "/calendar/v3/users/me/calendarList?maxResults=250&minAccessRole=freeBusyReader"
        let (list, isCut) = try await pages(target) { value throws(SourceError) -> (CalendarEntry, isMain: Bool)? in
            try CalendarEntry(google: value).map { ($0, value.flag("primary") == true) }
        }
        guard !isCut else { throw .unreadable }
        // The id of the main calendar is the address of the login.
        let main = list.first { $0.isMain }?.0.id.value
        state.withLock { $0.owner = main.flatMap(EmailAddress.init) }
        return list.map(\.0)
    }

    /// Whose login it is.
    package func account() async throws(SourceError) -> EmailAddress {
        _ = try await calendars()
        guard let owner = state.withLock({ $0.owner }) else { throw .unreadable }
        return owner
    }

    package func events(in calendar: CalendarID, overlapping range: TimeSpan) async throws(SourceError) -> EventList {
        guard let start = InternetTime.text(range.start, in: .utc), let end = InternetTime.text(range.end, in: .utc),
              let place = ProviderRequest.segment(calendar.value)
        else { throw .refused }
        let reader = try await reader(for: calendar)
        let target = "/calendar/v3/calendars/\(place)/events?singleEvents=true&showDeleted=false&orderBy=startTime"
            + "&maxResults=\(Limit.pageSize)&timeMin=\(ProviderRequest.encoded(start))&timeMax=\(ProviderRequest.encoded(end))"
        let (events, isCut) = try await pages(target) { value throws(SourceError) in try reader.event(value) }
        return EventList(events, isCut: isCut)
    }

    /// A series comes with the dates that were changed or cancelled by themselves.
    package func event(_ id: EventID, in calendar: CalendarID) async throws(SourceError) -> EventList {
        guard let (value, event) = try await stored(id, in: calendar) else { return EventList([]) }
        guard case .series = event.repetition else { return EventList([event]) }
        // Google has no list of only these dates, but they share this id with the series.
        guard let place = ProviderRequest.segment(calendar.value), let shared = value.text("iCalUID"), !shared.isEmpty else { return EventList([event], isCut: true) }
        let reader = try await reader(for: calendar)
        let target = "/calendar/v3/calendars/\(place)/events?singleEvents=false&showDeleted=true&maxResults=\(Limit.pageSize)&iCalUID=\(ProviderRequest.encoded(shared))"
        let (events, isCut) = try await pages(target) { value throws(SourceError) in try reader.event(value) }
        return EventList([event] + events.filter { if case .changedDate(id, _) = $0.repetition { true } else { false } }, isCut: isCut)
    }

    /// One event with everything that Google says about it. Nil if there is none, or if it was deleted.
    func stored(_ id: EventID, in calendar: CalendarID) async throws(SourceError) -> (JSONValue, Event)? {
        guard let place = ProviderRequest.segment(calendar.value) else { throw .refused }
        // Google has no such event, so nothing needs to be asked.
        guard let name = ProviderRequest.segment(id.value) else { return nil }
        let reader = try await reader(for: calendar)
        guard let value = try await ask(.get, "/calendar/v3/calendars/\(place)/events/\(name)", orNilIfMissing: true), let event = try reader.event(value)
        else { return nil }
        // Google could understand an id as another than the one given.
        guard event.id == id else { throw .unreadable }
        return (value, event)
    }

    package func busyTimes(in calendars: [CalendarID], range: TimeSpan, daysIn zone: Zone) async throws(SourceError) -> BusyTimes? {
        var spans: [TimeSpan] = []
        var start = range.start
        while start < range.end {
            let end = min(range.end, Instant(secondsSince1970: start.secondsSince1970 + Limit.secondsAtOnce))
            guard let from = InternetTime.text(start, in: .utc), let to = InternetTime.text(end, in: .utc) else { throw .refused }
            for first in stride(from: 0, to: calendars.count, by: Limit.calendarsAtOnce) {
                let some = Array(calendars[first..<min(calendars.count, first + Limit.calendarsAtOnce)])
                let body: JSONOutput = [
                    "timeMin": .string(from), "timeMax": .string(to), "items": .array(some.map { ["id": .string($0.value)] }),
                ]
                guard let value = try await ask(.post, "/calendar/v3/freeBusy", body: body.bytes) else { throw .unreadable }
                spans += try GoogleFreeBusy.spans(value, of: some)
            }
            start = end
        }
        return BusyTimes(spans, in: range)
    }

    private func reader(for calendar: CalendarID) async throws(SourceError) -> GoogleEventReader {
        var owner = state.withLock { $0.owner }
        if owner == nil {
            _ = try await calendars()
            owner = state.withLock { $0.owner }
        }
        return GoogleEventReader(calendar: calendar, zone: .utc, owner: owner)
    }

    // MARK: Requests

    private func pages<Item: Sendable>(
        _ target: String, item: (JSONValue) throws(SourceError) -> Item?
    ) async throws(SourceError) -> (items: [Item], isCut: Bool) {
        var items: [Item] = [], next: String?
        for _ in 0..<Limit.pages {
            guard let value = try await ask(.get, target + (next.map { "&pageToken=\(ProviderRequest.encoded($0))" } ?? "")) else { throw .unreadable }
            let page = try GooglePage(value, item: item)
            items += page.items
            guard let more = page.nextPage else { return (items, false) }
            // It would go round in circles.
            guard more != next else { throw .unreadable }
            next = more
        }
        return (items, true)
    }

    /// Sends a request that only asks. After a failure that may pass, it tries again a little later.
    private func ask(
        _ method: HTTPMethod, _ target: String, body: ByteBuffer? = nil, orNilIfMissing: Bool = false
    ) async throws(SourceError) -> JSONValue? {
        var token = try await tokens.token(), hasNewToken = false, attempt = 1
        while true {
            if let end = state.withLock({ $0.pauseEnds }), now() < end { throw .tooManyRequests }
            var request = ProviderRequest(method, target, onlyAsks: true)
            (request.token, request.body) = (token, body)
            let problem: SourceError
            var pause = attempt
            do {
                let answer = try await connection.send(request, to: .calendar)
                switch answer.status {
                case 200: return try GoogleJSON.read(answer.body)
                case 401:
                    // The token may have ended early. A new one that isn't accepted either means that the login is over.
                    guard !hasNewToken else { throw SourceError.loginRefused }
                    hasNewToken = true
                    token = try await tokens.token(insteadOf: token)
                    continue
                case 404, 410:
                    if orNilIfMissing { return nil }
                    throw SourceError.refused
                case 429: problem = .tooManyRequests
                case 403 where Self.isAboutLimits(answer.body): problem = .tooManyRequests
                case 400..<500: throw SourceError.refused
                case 500...: problem = .unavailable
                // Redirects are not followed, and nothing else is expected.
                default: throw SourceError.unreadable
                }
                pause = max(pause, answer.retryAfter ?? 0)
            } catch let error as SourceError {
                throw error
            } catch let error as ProviderFailure {
                switch error {
                case .notSent, .noAnswer: problem = .unavailable
                case .unreadable: throw .unreadable
                case .cancelled: throw .cancelled
                }
            } catch {
                throw .unavailable
            }
            // An agent waits, so only for a short time.
            guard attempt < Limit.attempts, pause <= 5 else {
                if problem == .tooManyRequests {
                    let end = Instant(secondsSince1970: now().secondsSince1970 + max(pause, 30))
                    state.withLock { $0.pauseEnds = end }
                }
                throw problem
            }
            // Not all at the same moment.
            do { try await clock.sleep(for: .seconds(pause) + .milliseconds(Int.random(in: 0..<500))) } catch { throw .cancelled }
            attempt += 1
        }
    }

    /// Google uses 403 for limits too.
    static func isAboutLimits(_ body: ByteBuffer) -> Bool {
        let errors = (try? GoogleJSON.read(body))?.member("error")?.list("errors") ?? []
        return errors.contains { ["rateLimitExceeded", "userRateLimitExceeded", "quotaExceeded"].contains($0.text("reason")) }
    }
}
