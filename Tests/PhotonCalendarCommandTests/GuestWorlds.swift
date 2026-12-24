import CalendarCore
import CalendarTestSupport
import HTTPCore
import ProviderHTTP
import Testing

@testable import CalDAV
@testable import GoogleCalendar
@testable import PhotonCalendar

enum Provider: CaseIterable {
    case google, calDAV
    func world() -> any GuestWorld { switch self { case .google: GoogleWorld(); case .calDAV: CalDAVWorld() } }
}
enum Failure: CaseIterable { case hangUp, hangUpAfterwards, unavailable }

/// Somebody but the owner heard of a change.
struct ToldPeople {
    let event: String
    let people: Set<String>
    /// The provider was asked to tell all guests, not only some.
    let isEverybodyTold: Bool
}

/// A scripted provider with the same events: `lunch`, `walk`, `meeting` with two guests, the series `gym` with the changed date `gym_2`, and
/// the invitation `party`.
protocol GuestWorld: Sendable {
    associatedtype Handler: HTTPHandler
    var handler: Handler { get }
    /// The part of the configuration.
    var provider: String { get }
    var calendar: String { get }
    func signIn(_ folder: OwnFolder, _ configuration: Configuration) throws

    func id(_ name: String) -> String
    var eventIDs: [String] { get }
    /// The owner does it, in another program.
    func invite(_ person: String, to id: String)
    var told: [ToldPeople] { get }
    /// What `told` calls an event.
    func told(as id: String) -> String
    var changeCount: Int { get }
    func failChange(_ failure: Failure)
}

private func at(_ hours: Int) -> Instant { Instant(secondsSince1970: 1_811_900_000 + hours * 3600) }

struct GoogleWorld: GuestWorld {
    let handler = ScriptedGoogle()
    let calendar = "alex@example.com"
    let provider = #""google": {"account": "alex@example.com", "appID": "app-1"}"#

    init() {
        let original = InternetTime.text(at(26), in: .utc)!
        handler.add(calendar: calendar, isMain: true, [
            Self.item("lunch", 5), Self.item("walk", 7), Self.item("meeting", 10, #","attendees":[{"email":"kim@example.com"},{"email":"sam@example.com"}]"#),
            Self.item("gym", 2, #","recurrence":["RRULE:FREQ=DAILY;COUNT=5"]"#),
            Self.item("gym_2", 27, #","recurringEventId":"gym","originalStartTime":{"dateTime":"\#(original)"}"#),
            Self.item("party", 30, #","attendees":[{"email":"alex@example.com","self":true,"responseStatus":"needsAction"},{"email":"kim@example.com"}]"#, organizer: #"{"email":"kim@example.com"}"#),
        ])
    }

    private static func item(_ id: String, _ hours: Int, _ more: String = "", organizer: String = #"{"email":"alex@example.com","self":true}"#) -> ScriptedGoogle.Item {
        func point(_ time: Instant) -> String { #"{"dateTime":"\#(InternetTime.text(time, in: .utc)!)","timeZone":"UTC"}"# }
        return .init(id: id, start: at(hours), end: at(hours + 1), json:
            #"{"id":"\#(id)","etag":"\"1\"","iCalUID":"\#(id.prefix { $0 != "_" })@google.com","status":"confirmed","summary":"\#(id)","creator":\#(organizer),"organizer":\#(organizer),"start":\#(point(at(hours))),"end":\#(point(at(hours + 1)))\#(more)}"#)
    }

    func signIn(_ folder: OwnFolder, _ configuration: Configuration) throws {
        try folder.logins.store(GoogleLogin(account: calendar, app: GoogleApp(id: "app-1", secret: "s")!, scopes: configuration.scopes, refreshToken: Secret("refresh-1")!))
    }
    func id(_ name: String) -> String { name }
    var eventIDs: [String] { handler.eventIDs(in: calendar) }
    func invite(_ person: String, to id: String) {
        handler.edit(id, in: calendar, replacing: #""status":"confirmed""#, with: #""status":"confirmed","attendees":[{"email":"\#(person)"}]"#)
    }
    var told: [ToldPeople] { handler.told.map { .init(event: $0.event, people: $0.people, isEverybodyTold: $0.query.contains("sendUpdates=all")) } }
    func told(as id: String) -> String { id }
    var changeCount: Int { handler.calendarRequests.count { !$0.isReading } }
    func failChange(_ failure: Failure) {
        let answer: ScriptedGoogle.Failure = switch failure { case .hangUp: .hangUp; case .hangUpAfterwards: .hangUpAfterwards; case .unavailable: .status(503) }
        handler.failChanges(answer)
    }
}

struct CalDAVWorld: GuestWorld {
    let handler = ScriptedCalDAV()
    let calendar = "home"
    let provider = #""caldav": {"account": "alex@example.com", "server": "\#(ScriptedCalDAV.address)", "user": "\#(ScriptedCalDAV.user)", "othersWrite": []}"#
    private static let organizer = "ORGANIZER:mailto:alex@example.com\nATTENDEE;PARTSTAT=ACCEPTED:mailto:alex@example.com"

    init() {
        func lines(_ name: String, _ hours: Int, _ more: String...) -> String {
            (["DTSTART:\(OccurrenceKey.instant(at(hours)))", "DTEND:\(OccurrenceKey.instant(at(hours + 1)))", "SUMMARY:\(name)"] + more).joined(separator: "\n")
        }
        handler.add(calendar: calendar)
        handler.put("lunch.ics", in: calendar, lines("lunch", 5))
        handler.put("walk.ics", in: calendar, lines("walk", 7))
        handler.put("meeting.ics", in: calendar, lines("meeting", 10, Self.organizer, "ATTENDEE:mailto:kim@example.com", "ATTENDEE:mailto:sam@example.com"))
        handler.put("gym.ics", in: calendar, lines("gym", 2, "RRULE:FREQ=DAILY;COUNT=5"), lines("gym_2", 27, "RECURRENCE-ID:\(OccurrenceKey.instant(at(26)))"))
        handler.put("party.ics", in: calendar, lines("party", 30, "ORGANIZER:mailto:kim@example.com", "ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:alex@example.com"))
    }

    func signIn(_ folder: OwnFolder, _ configuration: Configuration) throws {
        guard case .calDAV(let account) = configuration.provider else { return }
        try folder.password.store(password: ScriptedCalDAV.password, for: account)
    }
    func id(_ name: String) -> String {
        name == "gym_2" ? "\(id("gym"))#\(OccurrenceKey.instant(at(26)))" : CalDAVNames.id(of: name + ".ics").value
    }
    var eventIDs: [String] {
        handler.files(in: calendar).map { CalDAVNames.id(of: $0).value } + (handler.text("gym.ics", in: calendar)?.contains("RECURRENCE-ID") == true ? [id("gym_2")] : [])
    }
    private func file(_ id: String) -> String? {
        let series = told(as: id)
        return handler.files(in: calendar).first { CalDAVNames.id(of: $0).value == series }
    }
    /// To the last date that is an event of its own, or else to the whole event.
    func invite(_ person: String, to id: String) {
        guard let file = file(id), let text = handler.text(file, in: calendar), let start = text.ranges(of: "BEGIN:VEVENT").last else { return }
        let last = text[start.lowerBound...]
        let new = last.replacing("END:VEVENT", with: (last.contains("ORGANIZER") ? "" : Self.organizer + "\n") + "ATTENDEE:mailto:\(person)\nEND:VEVENT")
        handler.put(file, in: calendar, text: String(text[..<start.lowerBound]) + new)
    }
    var told: [ToldPeople] { handler.told.map { .init(event: CalDAVNames.id(of: $0.file).value, people: $0.people, isEverybodyTold: true) } }
    /// All dates of an event are one object.
    func told(as id: String) -> String { String(id.prefix { $0 != "#" }) }
    var changeCount: Int { handler.seen.count { !$0.isReading } }
    func failChange(_ failure: Failure) {
        let answer: ScriptedCalDAV.Failure = switch failure { case .hangUp: .hangUp; case .hangUpAfterwards: .hangUpAfterwards; case .unavailable: .status(503) }
        handler.failChanges(answer)
    }
}
