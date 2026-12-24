import HTTPClient
import HTTPCore
import NetworkTransport

/// The only two hosts that PhotonCalendar's Google code talks to.
package enum GoogleHost: String, Sendable, Hashable, CaseIterable {
    /// The Calendar API.
    case calendar = "www.googleapis.com"
    /// Where a login is exchanged, refreshed and revoked.
    case signIn = "oauth2.googleapis.com"
}

/// One request to Google.
struct ProviderRequest: Sendable, Equatable {
    let method: HTTPMethod
    /// The path and query. Whatever isn't fixed in it must be encoded: see ``encoded(_:)``.
    let target: String
    /// The access token, only ever sent in the header for it.
    var token: Secret?
    /// The version that an event must still have.
    var ifMatch: String?
    var body: ByteBuffer?
    var contentType: StaticString = "application/json"
    /// Whether it may change something, so that it must never be sent twice by itself.
    let isChange: Bool

    /// - Parameter onlyAsks: for a `POST` that changes nothing.
    init(_ method: HTTPMethod, _ target: String, onlyAsks: Bool = false) {
        self.method = method
        self.target = target
        isChange = method != .get && !onlyAsks
    }

    static func == (a: Self, b: Self) -> Bool {
        a.method == b.method && a.target == b.target && a.token == b.token && a.ifMatch == b.ifMatch
            && a.body.map { $0.readableView.string(in: $0) } == b.body.map { $0.readableView.string(in: $0) }
    }

    /// Text for one part of a path or query: everything but the plainest characters is written as `%XX`.
    static func encoded(_ text: String) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var bytes: [UInt8] = []
        for byte in text.utf8 {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E: bytes.append(byte)
            default: bytes += [0x25, digits[Int(byte >> 4)], digits[Int(byte & 15)]]
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// An id as one part of a path. Nil for `.` and `..`, which are steps in a path even when they are encoded: an event
    /// with such an id would stand for its whole calendar.
    static func segment(_ id: String) -> String? { id.isEmpty || id == "." || id == ".." ? nil : encoded(id) }
}

struct ProviderAnswer: Sendable {
    let status: Int
    /// Seconds, if the host said how long to wait.
    var retryAfter: Int?
    let body: ByteBuffer
}

/// Why there is no answer. For a change the difference matters.
enum ProviderFailure: Error, Sendable, Hashable {
    /// Nothing was sent, so nothing was done.
    case notSent
    /// The request, or a part of it, was sent. It may have been carried out.
    case noAnswer
    /// The answer was too large or not HTTP. The request may have been carried out.
    case unreadable
    case cancelled
}

/// What carries requests to a host. Tests have their own.
protocol ProviderConnection: Sendable {
    func send(_ request: ProviderRequest, to host: GoogleHost) async throws(ProviderFailure) -> ProviderAnswer
}

/// Text that must never be shown or logged: a login or a part of one.
package struct Secret: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let text: String

    /// Nil if it is empty, too long, or has characters that don't belong into a header.
    package init?(_ text: String) {
        guard 1...8192 ~= text.utf8.count, text.utf8.allSatisfy({ 0x21...0x7E ~= $0 }) else { return nil }
        self.text = text
    }

    /// The text itself, to send it to its host or write it to its file.
    package func reveal() -> String { text }

    package var description: String { "Secret(hidden)" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Sends requests over HTTPS to Google's hosts and nowhere else.
///
/// It follows no redirects and keeps no cookies and no cache. A request that may change something gets a connection of
/// its own and is never repeated here.
package final class ProviderClient: ProviderConnection {
    package enum Limit {
        static let body = 8 * 1024 * 1024
    }

    private let clients: [GoogleHost: HTTPClient]
    private let clock: any Clock<Duration>
    private let time: Duration

    /// Nil where PhotonHTTP can't make HTTPS connections, which is on Linux so far.
    package static func overHTTPS() -> ProviderClient? {
        #if canImport(Network)
        // The system checks the certificates, and the name in them.
        return ProviderClient { host in .tls(host: host.rawValue, port: 443, configuration: TLSClientConfiguration(serverName: host.rawValue)) }
        #else
        return nil
        #endif
    }

    /// - Parameters:
    ///   - time: longest time for one request and its whole answer.
    ///   - endpoint: where a host is. Only tests give something other than the host itself.
    init(time: Duration = .seconds(25), clock: any Clock<Duration> = ContinuousClock(), endpoint: (GoogleHost) -> HTTPClientEndpoint) {
        let configuration = HTTPClientConfiguration(
            connectTimeout: .seconds(10), responseTimeout: .seconds(20), readTimeout: .seconds(10), maxResponseBodySize: Limit.body, maxIdleConnections: 2)
        clients = Dictionary(uniqueKeysWithValues: GoogleHost.allCases.map { ($0, HTTPClient(endpoint: endpoint($0), configuration: configuration)) })
        self.clock = clock
        self.time = time
    }

    /// Closes the connections that nobody uses.
    package func close() async { for client in clients.values { await client.close() } }

    func send(_ request: ProviderRequest, to host: GoogleHost) async throws(ProviderFailure) -> ProviderAnswer {
        guard let client = clients[host], let message = Self.message(request, to: host) else { throw .notSent }
        let result = await withTaskGroup(of: Result<ProviderAnswer, ProviderFailure>.self) { group in
            defer { group.cancelAll() }
            group.addTask { await Self.exchange(message, isChange: request.isChange, with: client) }
            group.addTask { [clock, time] in
                do { try await clock.sleep(for: time) } catch { return .failure(.cancelled) }
                return .failure(.noAnswer)
            }
            return await group.next()!
        }
        if Task.isCancelled, case .failure = result, !request.isChange { throw .cancelled }
        return try result.get()
    }

    private static func exchange(
        _ message: HTTPClientRequest, isChange: Bool, with client: HTTPClient
    ) async -> Result<ProviderAnswer, ProviderFailure> {
        var isConnected = !isChange
        do {
            let response: HTTPClientResponse
            if isChange {
                // One that was idle may be closed already, and then nobody knows whether the request arrived.
                let connection = try await client.connect()
                isConnected = true
                do {
                    response = try await connection.send(message)
                } catch {
                    await connection.close()
                    throw error
                }
                await connection.close()
            } else {
                response = try await client.send(message)
            }
            return .success(ProviderAnswer(status: Int(response.status.code), retryAfter: retryAfter(response.headers), body: response.body))
        } catch let error as HTTPClientError {
            return switch error {
            case .responseTooLarge, .malformedResponse: .failure(.unreadable)
            default: .failure(isConnected ? .noAnswer : .notSent)
            }
        } catch {
            return .failure(isConnected ? .noAnswer : .notSent)
        }
    }

    private static func message(_ request: ProviderRequest, to host: GoogleHost) -> HTTPClientRequest? {
        // No space or line break may end the first line early.
        guard request.target.hasPrefix("/"), request.target.utf8.count <= 8192, request.target.utf8.allSatisfy({ 0x21...0x7E ~= $0 }),
              request.ifMatch?.utf8.allSatisfy({ 0x21...0x7E ~= $0 }) != false
        else { return nil }
        var headers = HTTPFields()
        headers.append(name: "Host", value: host.rawValue)
        headers.append(name: "Accept", value: "application/json" as StaticString)
        headers.append(name: "User-Agent", value: "PhotonCalendar" as StaticString)
        if let token = request.token { headers.append(name: "Authorization", value: "Bearer \(token.reveal())") }
        if let version = request.ifMatch { headers.append(name: "If-Match", value: version) }
        guard let body = request.body else { return HTTPClientRequest(method: request.method, path: request.target, headers: headers) }
        headers.append(.contentType, request.contentType)
        return HTTPClientRequest(method: request.method, path: request.target, headers: headers, body: .bytes(body))
    }

    private static func retryAfter(_ headers: HTTPFields) -> Int? {
        for index in 0..<headers.count where headers.nameString(at: index).lowercased() == "retry-after" {
            // It can also be a date, which Google doesn't use.
            return Int(headers.valueString(at: index)).flatMap { $0 >= 0 ? min($0, 86_400) : nil }
        }
        return nil
    }
}
