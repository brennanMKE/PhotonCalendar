// Follows PhotonMail's Sources/PhotonMail/HTTP/Responses.swift at 6f7f440.

import AgentInterface
import JSON
import HTTPCore

extension HTTPResponse {
    /// A response of PhotonCalendar's. It is never cached, and no browser guesses its type.
    static func calendar(_ status: HTTPStatus = .ok) -> HTTPResponse {
        var response = HTTPResponse(status: status)
        response.headers.append(.cacheControl, "no-store")
        response.headers.append(.xContentTypeOptions, "nosniff")
        return response
    }

    /// Only for something short. Long answers go out as an event stream.
    static func calendar(_ status: HTTPStatus = .ok, json: JSONOutput) -> HTTPResponse {
        var response = calendar(status)
        response.headers.append(.contentType, "application/json")
        response.body = .bytes(json.bytes)
        return response
    }

    /// - Parameter detail: what to do about it. Never repeats anything from the request unescaped.
    static func problem(_ status: Int, _ error: JSONOutput, _ detail: String? = nil) -> HTTPResponse {
        calendar(HTTPStatus(code: status), json: .object([.init("error", error)] + (detail.map { [.init("detail", .string($0))] } ?? [])))
    }

    static var notFound: HTTPResponse { problem(404, "not_found") }

    static func wrongMethod(allowed: StaticString) -> HTTPResponse {
        var response = problem(405, "method_not_allowed")
        response.headers.append(.allow, allowed)
        return response
    }

    /// Without a valid key. The same for every request, so it doesn't tell a missing key from a wrong or revoked one,
    /// nor whether the path exists.
    static var unauthorized: HTTPResponse {
        var response = problem(401, "unauthorized")
        response.headers.append(.wwwAuthenticate, "Bearer")
        return response
    }
}

// MARK: Event streams

extension HTTPResponse {
    static var unavailable: HTTPResponse {
        var response = problem(503, "unavailable")
        response.headers.append(.retryAfter, "1")
        return response
    }

    private enum Wake<Reply: Sendable>: Sendable { case outcome(HandOffOutcome<Reply>?), heartbeat }

    /// The answer to an MCP call as one Server-Sent Event, once it is there. If the client leaves first, the command
    /// is stopped.
    static func calendar<Reply>(
        resultOf awaited: Awaited<Reply>, clock: any Clock<Duration>, heartbeat: Duration,
        as json: @escaping @Sendable (HandOffOutcome<Reply>?) -> JSONOutput
    ) -> HTTPResponse {
        var response = calendar()
        response.headers.append(.contentType, "text/event-stream")
        response.headers.append(name: "x-accel-buffering", value: "no" as StaticString)
        response.body = .stream(length: nil) { writer in
            defer { awaited.leave() }
            try await withThrowingTaskGroup(of: Wake<Reply>.self) { group in
                defer { group.cancelAll() }
                func waitForHeartbeat() {
                    group.addTask {
                        try await clock.sleep(for: heartbeat)
                        return .heartbeat
                    }
                }
                group.addTask { .outcome(await awaited.next()) }
                waitForHeartbeat()
                while let wake = try await group.next() {
                    switch wake {
                    case .outcome(let outcome):
                        try await writer.write(event: json(outcome))
                        return
                    case .heartbeat:
                        try await writer.write(ByteBuffer(":\n\n"))
                        waitForHeartbeat()
                    }
                }
            }
        }
        return response
    }
}

extension HTTPBodyWriter {
    /// One event in the format of the HTML standard, section 9.2. JSON has no line breaks here, so the data is always
    /// one line. It is written in pieces, and other work on this thread goes on between them.
    fileprivate func write(event data: JSONOutput) async throws {
        try await write(ByteBuffer("event: message\ndata: "))
        var pieces = JSONPieces(data)
        while let piece = pieces.next() {
            await Task.yield()
            try await write(piece)
        }
        try await write(ByteBuffer("\n\n"))
    }
}
