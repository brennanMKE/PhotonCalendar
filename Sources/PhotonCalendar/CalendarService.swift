package import AgentInterface
package import HTTPCore

/// Answers the requests that are PhotonCalendar's. Without a valid key, every request gets the same 401.
package struct CalendarService: Sendable {
    private let tokens: TokenRegistry

    package init(tokens: TokenRegistry) { self.tokens = tokens }

    /// Runs until the server drains.
    func run(server: ServerHandle) async { await server.draining.wait() }

    /// Answers a request whose path is PhotonCalendar's for its first `prefix` bytes.
    func answer(_ request: HTTPRequest, below prefix: Int) async throws -> HTTPResponse {
        // Before anything looks at the path, method or body.
        guard tokens.agent(for: request) != nil else { return .unauthorized }
        switch String(request.string(of: request.path).utf8.dropFirst(prefix)) {
        case "/status":
            guard request.method == .get else { return .wrongMethod(allowed: "GET") }
            return .calendar(json: ["status": "ok"])
        default: return .notFound
        }
    }
}
