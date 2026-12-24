import AgentInterface
import HTTPCore
import Testing

@testable import PhotonCalendar

@Suite(.timeLimit(.minutes(1))) struct PhotonCalendarTests {
    @Test(arguments: [
        "/", "/cal", "/calendars", "/calendars/status", "/Calendar/status", "//calendar/status", "/x/calendar/status",
        // These would match only after decoding or normalizing.
        "/%63alendar/status", "/x/../calendar/status", "/./calendar/status", "/calendar%2Fstatus", "/calendar;x/status",
    ])
    func otherPathsReachTheNextHandlerUnchanged(path: String) async throws {
        try await TestServer.run { server in
            let response = try await server.requestWithoutKey("GET", path)
            #expect(response.hasSuffix("elsewhere \(path)"))
        }
    }

    @Test(arguments: [
        ("GET", "/calendar", 404), ("GET", "/calendar/", 404), ("GET", "/calendar/x", 404), ("GET", "/calendar/%73tatus", 404),
        ("GET", "/calendar/status/", 404), ("GET", "/calendar/status", 200), ("GET", "/calendar/status?x", 200), ("POST", "/calendar/status", 405),
    ])
    func ownPaths(method: String, path: String, status: Int) async throws {
        try await TestServer.run { server in
            let response = try await server.request(method, path)
            #expect(response.hasPrefix("HTTP/1.1 \(status) "))
        }
    }

    /// The same answer for every path, and for a missing, wrong and revoked key.
    @Test func withoutAValidKeyNothingIsTold() async throws {
        try await TestServer.run { server in
            let revoked = try TestServer.issue(server.tokens, to: "old", id: "t2")
            #expect(server.tokens.revoke("t2"))
            var bodies: Set<String> = []
            for path in ["/calendar", "/calendar/status", "/calendar/x"] {
                for headers in [[], [revoked], ["Authorization: Bearer pcal_x"], ["Authorization: Bearer \(AgentToken.random().reveal())"], [server.authorization, server.authorization]] {
                    let response = try await server.requestWithoutKey("GET", path, headers: headers)
                    #expect(response.hasPrefix("HTTP/1.1 401 "))
                    bodies.insert(String(response.split(separator: "\r\n\r\n").last!))
                }
            }
            #expect(bodies.count == 1)
            // Without a restart, the other key goes on working.
            #expect(try await server.request("GET", "/calendar/status").hasPrefix("HTTP/1.1 200 "))
        }
    }

    @Test(arguments: ["", "calendar", "/calendar/", "/", "/a//b", "/..", "/a b", "/é"])
    func invalidPaths(_ path: String) {
        var configuration = PhotonCalendar.Configuration()
        configuration.path = path
        #expect(throws: PhotonCalendar.ConfigurationError.invalidPath(path)) { try PhotonCalendar(configuration: configuration) }
    }
}
