// The MCP part follows PhotonMail's Sources/PhotonMail/HTTP/MailService.swift at 6f7f440.

package import AgentInterface
import JSON
import CalendarCore
import Changes
import HTTPCore

/// Answers the requests that are PhotonCalendar's. Without a valid key, every request gets the same 401.
///
/// No request waits for a calendar. An MCP call is answered at once with an event stream, and its result comes on
/// that.
package struct CalendarService: Sendable {
    /// Largest body of a request.
    static let bodyLimit = 64 * 1024

    private let tokens: TokenRegistry
    private let reader: CalendarReader?
    private let server: MCPServer
    let handOff: HandOff<ReadingCommand, ReadingReply>
    /// Nil if nothing can be changed. Then no tool for it is offered.
    let changes: HandOff<ChangeCommand, ChangeReply>?
    private let clock: any Clock<Duration>
    private let heartbeat: Duration

    /// - Parameters:
    ///   - reader: `nil` if there is no calendar. Then the tools refuse everything.
    ///   - changer: `nil` if nothing may be changed.
    ///   - heartbeat: how often an event stream sends a comment. Without them it wouldn't notice that its client is
    ///     gone.
    package init(
        tokens: TokenRegistry, reader: CalendarReader? = nil, changer: CalendarChanger? = nil, clock: any Clock<Duration> = ContinuousClock(),
        limits: HandOffLimits = HandOffLimits(), heartbeat: Duration = .seconds(15)
    ) {
        self.tokens = tokens
        self.reader = reader
        self.clock = clock
        self.heartbeat = heartbeat
        handOff = HandOff(tokens: tokens, clock: clock, limits: limits) { command, agent in
            await reader?.perform(command, for: agent) ?? .refused(.notFound)
        }
        changes = changer.map { changer in
            HandOff(tokens: tokens, clock: clock, limits: limits, finishes: true) { command, agent in await changer.perform(command, for: agent) }
        }
        server = CalendarTool.server(changes: changer != nil)
    }

    /// Whether calls are taken. They aren't in the first moment, nor when the server drains.
    var isOpen: Bool { handOff.isOpen && changes?.isOpen ?? true }

    /// Runs until the server drains. Requests get 503 from then on.
    func run(server: ServerHandle) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [handOff, changes] in
                await server.draining.wait()
                handOff.shutDown()
                changes?.shutDown()
            }
            // Changes that began are finished first.
            await withTaskGroup(of: Void.self) { work in
                work.addTask { [handOff] in await handOff.run() }
                if let changes { work.addTask { await changes.run() } }
            }
            group.cancelAll()
        }
    }

    /// Answers a request whose path is PhotonCalendar's for its first `prefix` bytes.
    func answer(_ request: HTTPRequest, below prefix: Int) async throws -> HTTPResponse {
        // Before anything looks at the path, method or body.
        guard let agent = tokens.agent(for: request) else { return .unauthorized }
        switch String(request.string(of: request.path).utf8.dropFirst(prefix)) {
        case "/status":
            guard request.method == .get else { return .wrongMethod(allowed: "GET") }
            return isOpen ? .calendar(json: ["status": "ok"]) : .unavailable
        case "/mcp":
            guard request.method == .post else { return .wrongMethod(allowed: "POST") }
            return try await answerMCP(request, from: agent)
        default: return .notFound
        }
    }

    private func answerMCP(_ request: HTTPRequest, from agent: Agent) async throws -> HTTPResponse {
        guard request.hasJSONBody else { return .problem(415, "not_json", "Send application/json.") }
        let headers = MCPHeaders(request)
        let body: ByteBuffer
        do { body = try await request.body.collect(upTo: Self.bodyLimit) }
        catch HTTPRequestBodyError.tooLarge { return .problem(413, "too_large") }
        // The body may have taken a long time.
        guard tokens.isValid(agent) else { return .unauthorized }

        let message: MCPMessage
        do { message = try MCPMessage.read(body, headers) }
        catch { return .calendar(HTTPStatus(code: error.status), json: error.json) }
        guard case .request(let call) = message else { return .calendar(HTTPStatus(code: 202)) }

        func answer(_ result: [JSONOutput.Member]) -> HTTPResponse { .calendar(json: call.answer(result, server: server)) }
        switch call.method {
        case .initialize: return answer(server.initialized)
        case .discover: return answer(server.discovered)
        case .ping: return answer([])
        case .listTools:
            let tools = JSONOutput.Member("tools", .array(CalendarTool.allCases.map(\.json) + (changes == nil ? [] : ChangeTool.allCases.map(\.json))))
            return answer([tools] + (call.version == .current ? MCPServer.cacheable : []))
        case .callTool(let name, let arguments):
            let reading = CalendarTool(rawValue: name), changing = changes == nil ? nil : ChangeTool(rawValue: name)
            guard reading != nil || changing != nil else { return .calendar(json: call.unknownTool.json) }
            guard let reader else { return answer(ToolResult.problem("PhotonCalendar has no calendar yet.")) }
            let zone = reader.setup.zone
            do throws(ArgumentProblem) {
                if let changing, let changes {
                    let command = try changing.command(arguments, from: agent.id.name, in: zone)
                    return follow(command, on: changes, from: agent, call) { ToolResult.of($0, of: command.id) }
                }
                guard let reading else { return .calendar(json: call.unknownTool.json) }
                return follow(try reading.command(arguments, now: reader.currentTime, in: zone), on: handOff, from: agent, call) { ToolResult.of($0, in: zone) }
            } catch { return answer(ToolResult.problem(error.text)) }
        }
    }

    private func follow<Command, Reply>(
        _ command: Command, on handOff: HandOff<Command, Reply>, from agent: Agent, _ call: MCPRequest,
        result: @escaping @Sendable (HandOffOutcome<Reply>?) -> [JSONOutput.Member]
    ) -> HTTPResponse {
        do {
            let awaited = try handOff.follow(command, from: agent)
            return .calendar(resultOf: awaited, clock: clock, heartbeat: heartbeat) { [server] in call.answer(result($0), server: server) }
        } catch {
            return .calendar(json: call.answer(ToolResult.problem(error == .agentLimit
                ? "You have too many calls waiting. Try again when some are done." : "PhotonCalendar can't take this now. Try again in a moment."), server: server))
        }
    }
}

/// The `result` of a tool call.
enum ToolResult {
    private static func of(_ told: Told) -> [JSONOutput.Member] {
        switch told {
        case .result(let json): [.init("content", [["type": "text", "text": .encoded(json)]]), .init("isError", .boolean(false))]
        case .problem(let text): problem(text)
        }
    }

    static func of(_ outcome: HandOffOutcome<ChangeReply>?, of id: ChangeID) -> [JSONOutput.Member] {
        switch outcome {
        case .done(let reply): of(reply.told(id))
        case .keyRefused: problem("Your key isn't valid any more.")
        case .tooSlow, nil: problem("It isn't finished yet. Look with get_change, with \"change\": \"\(id)\".")
        case .shuttingDown: problem("PhotonCalendar stopped before it began. Try again later with the same key.")
        }
    }

    static func of(_ outcome: HandOffOutcome<ReadingReply>?, in zone: Zone) -> [JSONOutput.Member] {
        switch outcome {
        case .done(let reply): of(reply.told(in: zone))
        case .keyRefused: problem("Your key isn't valid any more.")
        case .tooSlow: problem("The calendar took too long. Try again later, or ask for less.")
        case .shuttingDown, nil: problem("PhotonCalendar stopped before there was a result.")
        }
    }

    /// A problem that the model should hear about.
    static func problem(_ text: String) -> [JSONOutput.Member] {
        [.init("content", [["type": "text", "text": .string(text)]]), .init("isError", .boolean(true))]
    }
}

extension HTTPRequest {
    /// Whether it says once that its body is JSON. Web pages can't send that without asking first.
    fileprivate var hasJSONBody: Bool {
        let types = (0..<headers.count).filter { headers.nameString(at: $0).lowercased() == "content-type" }.map { headers.valueString(at: $0) }
        guard types.count == 1 else { return false }
        return types[0].prefix { $0 != ";" }.lowercased().split(separator: " ") == ["application/json"]
    }
}
