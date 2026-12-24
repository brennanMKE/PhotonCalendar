import AgentInterface
import CalendarCore
import CalendarTestSupport
import Foundation
import PhotonCalendar
import Policy

/// PhotonCalendar with an invented calendar around today, and a key that works until it stops.
struct Trial {
    let calendar: PhotonCalendar
    let key: AgentToken

    /// - Parameters:
    ///   - showsStrangers: also shows the event from somebody unknown, which has instructions for agents in it.
    ///   - show: gets a line for each record that would be in the audit log.
    init(zone: Zone, showsStrangers: Bool = false, show: @escaping @Sendable (String) -> Void) throws {
        guard Zone.hasData() else { throw OwnFolder.Problem.noTimeZones }
        let now: @Sendable () -> Instant = { Instant(secondsSince1970: Int(Date().timeIntervalSince1970.rounded(.down))) }
        guard let today = zone.civilTime(at: now())?.date else { throw CocoaError(.featureUnsupported) }
        let agent = Agent(id: AgentID("trial"), tokenID: "trial")
        // Everything that can be read except the private event and, unless asked for, people whom the owner doesn't know.
        let role = try Role(
            name: "trial", actions: [.availability, .read], calendars: .any, daysBack: 30, daysAhead: 365, details: Set(Detail.allCases),
            seesUnknownOrganizers: showsStrangers)
        let setup = CalendarSetup(
            calendars: [
                .init(name: try CalendarName("personal"), id: InventedCalendar.personal), .init(name: try CalendarName("work"), id: InventedCalendar.work),
                .init(name: try CalendarName("family"), id: InventedCalendar.family),
            ], zone: zone, known: KnownPeople(InventedCalendar.known))
        let reader = CalendarReader(
            setup: setup, source: ScriptedSource(InventedCalendar(around: today, in: zone)), now: now, roles: { $0 == agent.id ? role : nil },
            record: { show($0.text) })
        let tokens = TokenRegistry()
        key = AgentToken.random()
        try tokens.add(StoredToken(agent: agent, hash: key.hash))
        calendar = try PhotonCalendar(service: CalendarService(tokens: tokens, reader: reader))
    }
}
