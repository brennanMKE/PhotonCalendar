package import HTTPClient
package import HTTPCore
import NetworkTransport
import Synchronization

/// Where a provider is reached, always over HTTPS.
package struct ProviderHost: Sendable, Hashable {
    /// In small letters.
    package let name: String
    package let port: Int

    /// Nil if it isn't a name with at least two parts, or an address in brackets.
    package init?(_ name: String, port: Int = 443) {
        let name = name.lowercased(), parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard 1...253 ~= name.utf8.count, 1...65_535 ~= port, parts.count >= 2, parts.allSatisfy({ part in
            1...63 ~= part.utf8.count && part.first != "-" && part.last != "-" && part.utf8.allSatisfy { byte in
                switch byte {
                case 0x30...0x39, 0x61...0x7A, 0x2D: true
                default: false
                }
            }
        }) else { return nil }
        self.name = name
        self.port = port
    }

    var header: String { port == 443 ? name : "\(name):\(port)" }
}

/// One request to a provider.
package struct ProviderRequest: Sendable, Equatable {
    package let method: HTTPMethod
    /// The path and query. Whatever isn't fixed in it must be encoded: see ``encoded(_:)``.
    package let target: String
    /// The login, only ever sent in the header for it.
    package var token: Secret?
    /// How ``token`` is meant: `Bearer` or `Basic`.
    package var scheme: StaticString = "Bearer"
    /// The version that an event must still have.
    package var ifMatch: String?
    /// Only if there is nothing at this address yet.
    package var isForNew = false
    /// For WebDAV: whether what is in a folder is meant too (1), or only the folder (0).
    package var depth: Int?
    package var body: ByteBuffer?
    package var contentType: StaticString = "application/json"
    /// Whether it may change something, so that it must never be sent twice by itself.
    package let isChange: Bool

    /// - Parameter onlyAsks: for a method that could change something, but doesn't here.
    package init(_ method: HTTPMethod, _ target: String, onlyAsks: Bool = false) {
        self.method = method
        self.target = target
        isChange = method != .get && !onlyAsks
    }

    package static func == (a: Self, b: Self) -> Bool {
        a.method == b.method && a.target == b.target && a.token == b.token && a.ifMatch == b.ifMatch && a.isForNew == b.isForNew && a.depth == b.depth
            && a.body.map { $0.readableView.string(in: $0) } == b.body.map { $0.readableView.string(in: $0) }
    }

    /// Text for one part of a path or query: everything but the plainest characters is written as `%XX`.
    package static func encoded(_ text: String) -> String {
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
    package static func segment(_ id: String) -> String? { id.isEmpty || id == "." || id == ".." ? nil : encoded(id) }
}

package struct ProviderAnswer: Sendable {
    package let status: Int
    /// Seconds, if the host said how long to wait.
    package var retryAfter: Int?
    /// The `ETag`.
    package var version: String?
    /// What a WebDAV server can do, in small letters, from the header `DAV`.
    package var abilities: Set<String> = []
    package let body: ByteBuffer
}

/// Why there is no answer. For a change the difference matters.
package enum ProviderFailure: Error, Sendable, Hashable {
    /// Nothing was sent, so nothing was done.
    case notSent
    /// The request, or a part of it, was sent. It may have been carried out.
    case noAnswer
    /// The answer was too large or not HTTP. The request may have been carried out.
    case unreadable
    case cancelled
}

/// What carries requests to a host. Tests have their own.
package protocol ProviderConnection: Sendable {
    func send(_ request: ProviderRequest, to host: ProviderHost) async throws(ProviderFailure) -> ProviderAnswer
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

/// Sends requests over HTTPS to the provider's hosts.
///
/// It follows no redirects and keeps no cookies and no cache. A request that may change something gets a connection of
/// its own and is never repeated here.
package final class ProviderClient: ProviderConnection {
    package enum Limit {
        package static let body = 8 * 1024 * 1024
        /// One provider has only a few.
        static let hosts = 4
    }

    private let clients = Mutex<[ProviderHost: HTTPClient]>([:])
    private let endpoint: @Sendable (ProviderHost) -> HTTPClientEndpoint
    private let clock: any Clock<Duration>
    private let time: Duration

    /// Nil where PhotonHTTP can't make HTTPS connections, which is on Linux so far.
    package static func overHTTPS() -> ProviderClient? {
        #if canImport(Network)
        // The system checks the certificates, and the name in them.
        return ProviderClient { host in .tls(host: host.name, port: UInt16(host.port), configuration: TLSClientConfiguration(serverName: host.name)) }
        #else
        return nil
        #endif
    }

    /// - Parameters:
    ///   - time: longest time for one request and its whole answer.
    ///   - endpoint: where a host is. Only tests give something other than the host itself.
    package init(time: Duration = .seconds(25), clock: any Clock<Duration> = ContinuousClock(), endpoint: @escaping @Sendable (ProviderHost) -> HTTPClientEndpoint) {
        self.endpoint = endpoint
        self.clock = clock
        self.time = time
    }

    private func client(for host: ProviderHost) -> HTTPClient? {
        let configuration = HTTPClientConfiguration(
            connectTimeout: .seconds(10), responseTimeout: .seconds(20), readTimeout: .seconds(10), maxResponseBodySize: Limit.body, maxIdleConnections: 2)
        return clients.withLock { clients in
            if let client = clients[host] { return client }
            guard clients.count < Limit.hosts else { return nil }
            let client = HTTPClient(endpoint: endpoint(host), configuration: configuration)
            clients[host] = client
            return client
        }
    }

    /// Closes the connections that nobody uses.
    package func close() async { for client in clients.withLock({ Array($0.values) }) { await client.close() } }

    package func send(_ request: ProviderRequest, to host: ProviderHost) async throws(ProviderFailure) -> ProviderAnswer {
        guard let client = client(for: host), let message = Self.message(request, to: host) else { throw .notSent }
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
            return .success(ProviderAnswer(status: Int(response.status.code), retryAfter: retryAfter(response.headers), version: value("etag", in: response.headers), abilities: abilities(response.headers), body: response.body))
        } catch let error as HTTPClientError {
            return switch error {
            case .responseTooLarge, .malformedResponse: .failure(.unreadable)
            default: .failure(isConnected ? .noAnswer : .notSent)
            }
        } catch {
            return .failure(isConnected ? .noAnswer : .notSent)
        }
    }

    private static func message(_ request: ProviderRequest, to host: ProviderHost) -> HTTPClientRequest? {
        // No space or line break may end the first line early.
        guard request.target.hasPrefix("/"), request.target.utf8.count <= 8192, request.target.utf8.allSatisfy({ 0x21...0x7E ~= $0 }),
              request.ifMatch?.utf8.allSatisfy({ 0x21...0x7E ~= $0 }) != false
        else { return nil }
        var headers = HTTPFields()
        headers.append(name: "Host", value: host.header)
        headers.append(name: "Accept", value: request.depth == nil ? "application/json" : "*/*")
        headers.append(name: "User-Agent", value: "PhotonCalendar" as StaticString)
        if let token = request.token { headers.append(name: "Authorization", value: "\(request.scheme) \(token.reveal())") }
        if let version = request.ifMatch { headers.append(name: "If-Match", value: version) }
        if request.isForNew { headers.append(name: "If-None-Match", value: "*" as StaticString) }
        if let depth = request.depth { headers.append(name: "Depth", value: "\(depth)") }
        guard let body = request.body else { return HTTPClientRequest(method: request.method, path: request.target, headers: headers) }
        headers.append(.contentType, request.contentType)
        return HTTPClientRequest(method: request.method, path: request.target, headers: headers, body: .bytes(body))
    }

    private static func retryAfter(_ headers: HTTPFields) -> Int? {
        // It can also be a date. Then the usual pause has to do.
        value("retry-after", in: headers).flatMap { Int($0) }.flatMap { $0 >= 0 ? min($0, 86_400) : nil }
    }

    private static func abilities(_ headers: HTTPFields) -> Set<String> {
        var words: Set<String> = []
        for index in 0..<headers.count where headers.nameString(at: index).lowercased() == "dav" {
            for word in headers.valueString(at: index).lowercased().split(separator: ",").prefix(100) { words.insert(String(word.filter { $0 != " " })) }
        }
        return words
    }

    private static func value(_ name: String, in headers: HTTPFields) -> String? {
        for index in 0..<headers.count where headers.nameString(at: index).lowercased() == name { return headers.valueString(at: index) }
        return nil
    }
}
