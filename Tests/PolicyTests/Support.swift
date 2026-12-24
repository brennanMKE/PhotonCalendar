import CalendarCore
import Testing

@testable import Policy

/// Noon on 1 June 2027 in UTC.
let now = Instant(secondsSince1970: 1_811_851_200)

func calendar(_ name: String = "home", isShared: Bool = false, isWritable: Bool = true) throws -> CalendarFacts {
    try CalendarFacts(name: CalendarName(name), isShared: isShared, isWritable: isWritable)
}

func role(
    _ actions: Set<Action>, _ calendars: Role.Calendars = .any, details: Set<Detail> = [], seesPrivate: Bool = false, seesUnknown: Bool = false
) throws -> Role {
    try Role(name: "test", actions: actions, calendars: calendars, daysBack: 10, daysAhead: 30, details: details,
             seesPrivateEvents: seesPrivate, seesUnknownOrganizers: seesUnknown, guestsPerEvent: 2)
}

/// An hour that starts `days` after now.
func hour(in days: Int, length: Int = 3600) throws -> EventTime {
    let start = now.secondsSince1970 + days * 86_400
    let from = try #require(ZonedTime(Instant(secondsSince1970: start), in: .utc))
    let to = try #require(ZonedTime(Instant(secondsSince1970: start + length), in: .utc))
    return try #require(EventTime.timed(start: from, end: to))
}

let bob = Guest(person: Person(name: "Bob", address: "bob@example.com"))
let owner = Guest(person: Person(name: nil, address: "alice@example.com"), isOwner: true)

func event(
    in days: Int = 1, visibility: Event.Visibility = .standard, isBusy: Bool = true, status: Event.Status = .confirmed, organizer: Organizer = .owner,
    title: String = "Lunch", notes: String = "Notes", guests: [Guest] = [], repetition: Event.Repetition = .none
) throws -> EventDate {
    let time = try hour(in: days)
    let event = try Event(
        id: #require(EventID("1")), calendar: #require(CalendarID("c")), version: #require(EventVersion("v")), time: time, repetition: repetition,
        status: status, visibility: visibility, isBusy: isBusy, organizer: organizer, title: title, place: "Café, https://meet.example.com/abc",
        notes: notes, meetingLink: "https://meet.example.com/abc", guests: LimitedList(guests, limit: 10), attachmentNames: ["plan.pdf"])
    return EventDate(event: event, time: time, key: nil)
}

func content(in days: Int = 1, length: Int = 3600, guests: [String] = [], repeats: String? = nil) throws -> EventContent {
    let time = try hour(in: days, length: length)
    return try EventContent(
        time: time, repeats: repeats.map { try Repeats(lines: ["RRULE:\($0)"], for: time) }, title: "New",
        guests: guests.map { try .init(address: #require(EmailAddress($0))) })
}
