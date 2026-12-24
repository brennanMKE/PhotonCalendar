// Follows PhotonMail's Tests/PhotonMailTests/MiddlewareTests.swift at 6f7f440.

import AgentInterface
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import Testing

@testable import PhotonCalendar

/// Says which path reached it.
struct Elsewhere: HTTPHandler {
    func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        HTTPResponse(body: .bytes(ByteBuffer(bytes: "elsewhere \(request.string(of: request.path))".utf8)))
    }
}

extension ConnectionInfo {
    static func from(_ host: String) -> ConnectionInfo {
        ConnectionInfo(
            localAddress: TransportAddress(host: "127.0.0.1", port: 80), remoteAddress: TransportAddress(host: host, port: 50000))
    }
    static let loopback = from("127.0.0.1")
}

/// One HTTP/1.1 connection, read as text.
struct TestClient {
    let transport: InMemoryTransport

    func send(_ method: String, _ path: String, headers: [String] = [], body: String? = nil) async throws {
        var lines = ["\(method) \(path) HTTP/1.1", "Host: localhost"] + headers
        if let body { lines.append("Content-Length: \(body.utf8.count)") }
        let text = lines.joined(separator: "\r\n") + "\r\n\r\n" + (body ?? "")
        try await transport.send(ByteBuffer(bytes: text.utf8), endOfStream: false)
    }

    /// Reads until `isEnough`, or until the connection ends.
    func read(until isEnough: (String) -> Bool = { _ in false }) async throws -> String {
        var bytes = ByteBuffer()
        while true {
            let text = bytes.readableView.string(in: bytes)
            if isEnough(text) { return text }
            guard try await transport.receive(into: &bytes, maxLength: 4096) > 0 else { return text }
        }
    }
}

/// A server with PhotonCalendar in its chain, over an in-memory transport.
struct TestServer {
    let listener = InMemoryListener()
    let tokens: TokenRegistry
    /// What the requests below send, unless told otherwise.
    let authorization: String
    let server: Server<InMemoryListener, Chain>
    private let service: CalendarService

    /// The chain's type, named so that it can be stored.
    struct Chain: HTTPHandler, ServerComponent {
        let calendar: PhotonCalendar
        func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
            try await calendar.handle(request, context: context, next: Elsewhere())
        }
        func run(server: ServerHandle) async throws { try await calendar.run(server: server) }
    }

    init(tokens: TokenRegistry = TokenRegistry(), access: AccessRules = AccessRules(), service: CalendarService? = nil) throws {
        self.tokens = tokens
        authorization = try Self.issue(tokens, to: "tester", id: "t1")
        var configuration = PhotonCalendar.Configuration()
        configuration.access = access
        self.service = service ?? CalendarService(tokens: tokens)
        let calendar = try PhotonCalendar(configuration: configuration, service: self.service)
        server = Server(listeners: [listener], protocols: [HTTP1()], handler: Chain(calendar: calendar))
    }

    /// Makes a key and returns the header that carries it.
    static func issue(_ tokens: TokenRegistry, to agent: String, id: String) throws -> String {
        let token = AgentToken.random()
        try tokens.add(StoredToken(agent: Agent(id: AgentID(agent), tokenID: id), hash: token.hash))
        return "Authorization: Bearer \(token.reveal())"
    }

    static func run(access: AccessRules = AccessRules(), _ body: (TestServer) async throws -> Void) async throws {
        try await TestServer(access: access).run(body)
    }

    /// Runs the server during `body`, then shuts it down and waits for every task to end.
    func run(_ body: (TestServer) async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            _ = try await server.waitUntilRunning()
            // The calendar starts a moment after the server.
            while !service.isOpen { await Task.yield() }
            try await body(self)
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    func connect(from info: ConnectionInfo = .loopback) async -> TestClient {
        TestClient(transport: await listener.connect(server: InMemoryTransport.Configuration(info: info)))
    }

    /// The whole response to one request on its own connection, with a valid key.
    func request(_ method: String, _ path: String, headers: [String] = [], body: String? = nil, as authorization: String? = nil) async throws -> String {
        try await requestWithoutKey(method, path, headers: headers + [authorization ?? self.authorization], body: body)
    }

    func requestWithoutKey(_ method: String, _ path: String, headers: [String] = [], body: String? = nil) async throws -> String {
        let client = await connect()
        try await client.send(method, path, headers: headers + ["Connection: close"], body: body)
        return try await client.read()
    }
}
