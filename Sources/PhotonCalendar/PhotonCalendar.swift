public import HTTPCore

/// Lets agents work with a calendar, under its own path in a PhotonHTTP server.
///
/// It answers nothing yet, except that its path exists: requests for other paths are passed on untouched.
public struct PhotonCalendar: HTTPMiddleware {
    public static let version = "0.0.1"

    public init() {}

    public func handle<Next: HTTPHandler>(
        _ request: HTTPRequest, context: RequestContext, next: Next
    ) async throws -> HTTPResponse {
        guard Self.isOwnPath(request.string(of: request.path)) else {
            return try await next.handle(request, context: context)
        }
        return HTTPResponse(status: .serviceUnavailable)
    }

    static func isOwnPath(_ path: String) -> Bool {
        path == "/calendar" || path.hasPrefix("/calendar/")
    }
}
