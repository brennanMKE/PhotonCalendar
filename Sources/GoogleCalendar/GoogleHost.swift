import ProviderHTTP

/// The only two hosts that PhotonCalendar's Google code talks to.
extension ProviderHost {
    /// The Calendar API.
    static let calendar = ProviderHost("www.googleapis.com")!
    /// Where a login is exchanged, refreshed and revoked.
    static let signIn = ProviderHost("oauth2.googleapis.com")!
}
