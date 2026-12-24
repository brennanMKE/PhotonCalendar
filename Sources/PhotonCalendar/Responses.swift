// Follows PhotonMail's Sources/PhotonMail/HTTP/Responses.swift at 6f7f440.

import AgentInterface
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
