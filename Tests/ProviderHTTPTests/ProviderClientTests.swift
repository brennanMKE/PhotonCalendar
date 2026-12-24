import CalendarTestSupport
import HTTP1
import HTTPClient
import HTTPCore
import HTTPServer
import HTTPTestSupport
import NetworkTransport
import Synchronization
import Testing

@testable import ProviderHTTP

extension ProviderHost { fileprivate static let calendar = ProviderHost("www.googleapis.com")! }

/// Answers on loopback and remembers what arrived.
struct LoopbackHost: HTTPHandler {
    final class Seen: Sendable { let requests = Mutex<[String]>([]) }
    let seen = Seen()

    func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        let path = request.string(of: request.path)
        let query = request.string(of: request.query)
        var lines = ["\(request.method) \(path)\(query.isEmpty ? "" : "?\(query)")"]
        for index in 0..<request.headers.count {
            lines.append("\(request.headers.nameString(at: index).lowercased()): \(request.headers.valueString(at: index))")
        }
        let body = try await request.body.collect(upTo: 1 << 20)
        lines.append(body.readableView.string(in: body))
        seen.requests.withLock { $0.append(lines.joined(separator: "\n")) }
        switch path {
        case "/redirect":
            var response = HTTPResponse(status: HTTPStatus(code: 302))
            response.headers.append(name: "Location", value: "/other")
            response.headers.append(name: "Set-Cookie", value: "a=b")
            return response
        case "/large": return HTTPResponse(body: .bytes(ByteBuffer(bytes: [UInt8](repeating: 0x20, count: ProviderClient.Limit.body + 1))))
        case "/busy":
            var response = HTTPResponse(status: HTTPStatus(code: 429))
            response.headers.append(name: "Retry-After", value: "7")
            return response
        case "/slow":
            return HTTPResponse(body: .stream(length: nil) { writer in
                try await writer.write(ByteBuffer("{"))
                while true { try await Task.sleep(for: .milliseconds(5)); try await writer.write(ByteBuffer(" ")) }
            })
        default: return HTTPResponse(body: .bytes(ByteBuffer(#"{"ok":true}"#)))
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ProviderClientTests {
    private func run(
        time: Duration = .seconds(20), clock: any Clock<Duration> = ContinuousClock(), _ body: (ProviderClient, LoopbackHost) async throws -> Void
    ) async throws {
        let host = LoopbackHost()
        let server = Server(listeners: [try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))], protocols: [HTTP1()], handler: host)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            let port = try #require(try await server.waitUntilRunning().first).port
            let client = ProviderClient(time: time, clock: clock) { _ in .tcp(host: "127.0.0.1", port: port) }
            try await body(client, host)
            await client.close()
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    @Test func whatIsSent() async throws {
        try await run { client, host in
            var request = ProviderRequest(.get, "/calendar/v3/x?a=" + ProviderRequest.encoded("a b/é&"))
            request.token = Secret("token-1")
            let answer = try await client.send(request, to: .calendar)
            let text = answer.body.readableView.string(in: answer.body)
            #expect(answer.status == 200 && text == #"{"ok":true}"#)
            var change = ProviderRequest(.put, "/calendar/v3/y")
            (change.token, change.ifMatch, change.body) = (Secret("token-1"), "\"7\"", ByteBuffer(#"{"a":1}"#))
            _ = try await client.send(change, to: .calendar)

            let seen = host.seen.requests.withLock { $0 }
            #expect(seen[0].contains("/calendar/v3/x?a=a%20b%2F%C3%A9%26"))
            #expect(seen[0].contains("authorization: Bearer token-1"))
            #expect(seen[0].contains("host: www.googleapis.com") && !seen[0].contains("content-type"))
            #expect(seen[1].contains("if-match: \"7\"") && seen[1].contains("content-type: application/json") && seen[1].hasSuffix(#"{"a":1}"#))
        }
    }

    @Test func redirectsAreNotFollowedAndCookiesNotKept() async throws {
        try await run { client, host in
            let redirect = try await client.send(ProviderRequest(.get, "/redirect"), to: .calendar)
            #expect(redirect.status == 302)
            _ = try await client.send(ProviderRequest(.get, "/next"), to: .calendar)
            let seen = host.seen.requests.withLock { $0 }
            #expect(seen.count == 2)
            for request in seen { #expect(!request.contains("/other") && !request.contains("cookie")) }
        }
    }

    @Test func limits() async throws {
        try await run { client, _ in
            await #expect(throws: ProviderFailure.unreadable) { try await client.send(ProviderRequest(.get, "/large"), to: .calendar) }
            let busy = try await client.send(ProviderRequest(.get, "/busy"), to: .calendar)
            #expect(busy.retryAfter == 7)
        }
    }

    /// An answer that comes a little at a time never runs into the limit for one read.
    @Test func theWholeAnswerHasATimeLimit() async throws {
        let clock = ManualClock()
        try await run(clock: clock) { client, host in
            let answer = Task { try await client.send(ProviderRequest(.get, "/slow"), to: .calendar) }
            await clock.waitForSleeper(within: .seconds(20))
            while host.seen.requests.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(1)) }
            clock.advance(by: .seconds(20))
            await #expect(throws: ProviderFailure.noAnswer) { try await answer.value }
        }
    }

    @Test func requestsThatWouldBreakTheFirstLine() async throws {
        try await run { client, host in
            for target in ["x", "/a b", "/a\r\nHost: x", "/é", "/" + String(repeating: "a", count: 8192)] {
                await #expect(throws: ProviderFailure.notSent) { try await client.send(ProviderRequest(.get, target), to: .calendar) }
            }
            var change = ProviderRequest(.put, "/a")
            change.ifMatch = "\"1\"\r\nX: y"
            let request = change
            await #expect(throws: ProviderFailure.notSent) { try await client.send(request, to: .calendar) }
            #expect(host.seen.requests.withLock { $0.isEmpty })
        }
    }

    /// Whether a change may have been made depends on whether anything was sent.
    @Test func whetherSomethingWasSent() async throws {
        // Nobody listens there any more.
        let listener = try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))
        let port = try await listener.start()
        await listener.close()
        let nobody = ProviderClient { _ in .tcp(host: "127.0.0.1", port: port) }
        await #expect(throws: ProviderFailure.notSent) { try await nobody.send(ProviderRequest(.post, "/a"), to: .calendar) }

        // Somebody who reads the request and hangs up.
        let rude = try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))
        let rudePort = try await rude.start()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var connections = rude.connections.makeAsyncIterator()
                guard let connection = try await connections.next() else { return }
                var bytes = ByteBuffer()
                _ = try await connection.receive(into: &bytes, maxLength: 4096)
                await connection.close(.normal)
            }
            let client = ProviderClient { _ in .tcp(host: "127.0.0.1", port: rudePort) }
            await #expect(throws: ProviderFailure.noAnswer) { try await client.send(ProviderRequest(.post, "/a"), to: .calendar) }
            try await group.waitForAll()
        }
        await rude.close()
    }

    @Test func secretsAreNeverShown() {
        let secret = Secret("pssst")!
        var request = ProviderRequest(.get, "/")
        request.token = secret
        let printed = "\(secret)\(String(reflecting: secret))\(request)"
        #expect(!printed.contains("pssst"))
        var dumped = ""
        dump(request, to: &dumped)
        #expect(!dumped.contains("pssst"))
        for bad in ["", "a b", "a\r\nb", "é", String(repeating: "a", count: 8193)] { #expect(Secret(bad) == nil) }
    }

    #if canImport(Network)
    /// The system doesn't know who signed this certificate.
    @Test func aCertificateThatNobodyVouchesForIsRefused() async throws {
        let identity = try TestIdentity.load()
        let tls = TLSConfiguration(identity: try TLSIdentity(pkcs12: identity.pkcs12, password: TestIdentity.password), alpn: ["http/1.1"])
        let host = LoopbackHost()
        let server = Server(listeners: [try TCPListener(configuration: .init(host: "127.0.0.1", port: 0), tls: tls)], protocols: [HTTP1()], handler: host)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            let port = try #require(try await server.waitUntilRunning().first).port
            func client(_ configuration: TLSClientConfiguration) -> ProviderClient {
                ProviderClient { _ in .tls(host: "127.0.0.1", port: port, configuration: configuration) }
            }
            let strict = client(TLSClientConfiguration(serverName: "localhost"))
            await #expect(throws: ProviderFailure.self) { try await strict.send(ProviderRequest(.get, "/"), to: .calendar) }
            #expect(host.seen.requests.withLock { $0.isEmpty })
            // The server itself is fine.
            let pinned = client(TLSClientConfiguration(pinnedCertificate: identity.certificateDER))
            let answer = try await pinned.send(ProviderRequest(.get, "/"), to: .calendar)
            #expect(answer.status == 200)
            await pinned.close()
            server.requestShutdown()
            try await group.waitForAll()
        }
    }
    #endif
}
