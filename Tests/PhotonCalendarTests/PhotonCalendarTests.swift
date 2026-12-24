import Testing
@testable import PhotonCalendar

@Test(arguments: ["/calendar", "/calendar/", "/calendar/mcp"]) func ownPaths(_ path: String) {
    #expect(PhotonCalendar.isOwnPath(path))
}

@Test(arguments: ["/", "/calendars", "/mail/calendar", "", "/Calendar"]) func otherPathsArePassedOn(_ path: String) {
    #expect(!PhotonCalendar.isOwnPath(path))
}
