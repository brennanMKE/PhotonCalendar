package import CalendarCore
package import HTTPCore
import JSON

// What Google's Calendar API answers (its version 3), as far as PhotonCalendar uses it. Everything unknown leads to the
// stricter meaning. An answer without something that must be there is refused as a whole: with an event left out, the
// owner would look free.

/// Reads JSON from Google within limits.
enum GoogleJSON {
    static let limits = JSONReader.Limits(size: 8 * 1024 * 1024, depth: 12, values: 400_000)

    static func read(_ body: ByteBuffer) throws(SourceError) -> JSONValue {
        do {
            let (value, repeated) = try body.withReadableSpan { span throws(JSONReader.Failure) in try JSONReader.read(span, limits: limits) }
            if repeated.isEmpty, case .object = value.content { return value }
        } catch {}
        throw .unreadable
    }
}

/// One page of a list.
struct GooglePage<Item: Sendable>: Sendable {
    let items: [Item]
    let nextPage: String?
    /// Only on the last page: asks for what changed since then.
    let syncToken: String?

    init(_ value: JSONValue, item: (JSONValue) throws(SourceError) -> Item?) throws(SourceError) {
        // A list without anything in it may be missing.
        guard let list = value["items"] == nil ? [] : value.list("items") else { throw .unreadable }
        var items: [Item] = []
        for element in list { if let item = try item(element) { items.append(item) } }
        self.items = items
        nextPage = value.text("nextPageToken")
        syncToken = value.text("nextSyncToken")
    }
}

extension CalendarEntry {
    /// Nil for a calendar that was deleted.
    init?(google value: JSONValue) throws(SourceError) {
        guard let id = value.text("id").flatMap(CalendarID.init) else { throw .unreadable }
        if value.flag("deleted") == true { return nil }
        // Google doesn't say whether others can see a calendar, so it counts as shared.
        self.init(id: id, isShared: true, isWritable: ["owner", "writer"].contains(value.text("accessRole")))
    }
}

/// What is needed to read the events of one calendar.
package struct GoogleEventReader: Sendable {
    let calendar: CalendarID
    /// For times that don't name a zone of their own.
    let zone: Zone
    /// The address of the login, which is also the id of its main calendar.
    let owner: EmailAddress?

    package init(calendar: CalendarID, zone: Zone, owner: EmailAddress?) { (self.calendar, self.zone, self.owner) = (calendar, zone, owner) }

    /// Whether this is the main calendar of the login. Google's `self` means the calendar that an event is in, not who asks. So it means
    /// the owner only here. In a calendar that somebody else shares, it means that person.
    var isMain: Bool { owner != nil && EmailAddress(calendar.value) == owner }

    /// The events in one answer.
    package func events(in body: ByteBuffer) throws(SourceError) -> [Event] {
        try GooglePage(try GoogleJSON.read(body)) { value throws(SourceError) in try event(value) }.items
    }

    /// Nil for an event that was deleted.
    func event(_ value: JSONValue) throws(SourceError) -> Event? {
        guard let id = value.text("id").flatMap(EventID.init) else { throw .unreadable }
        let isCancelled = value.text("status") == "cancelled"
        let series = value.text("recurringEventId")
        // Google promises only these fields for a cancelled date, and only the id for a deleted event.
        if isCancelled, series == nil { return nil }

        var key: OccurrenceKey?, original: EventTime?
        if series != nil {
            guard let start = value.member("originalStartTime").flatMap(point) else { throw .unreadable }
            original = time(start, nil)
            key = original.map { OccurrenceKey($0) }
        }
        let time: EventTime
        if let start = value.member("start").flatMap(point) {
            guard let end = value.member("end").flatMap(point), let found = self.time(start, end) else { throw .unreadable }
            time = found
        } else {
            guard isCancelled, let original else { throw .unreadable }
            time = original
        }
        guard let version = value.text("etag").flatMap(EventVersion.init) ?? (isCancelled ? EventVersion("cancelled") : nil) else {
            throw .unreadable
        }

        let repetition: Event.Repetition
        if let series {
            guard let series = EventID(series), let key else { throw .unreadable }
            repetition = .changedDate(of: series, key)
        } else {
            repetition = try self.repetition(value, time)
        }
        let guests = try self.guests(value)
        let attachments = value.list("attachments") ?? []
        return Event(
            id: id, calendar: calendar, version: version, time: time, repetition: repetition, status: status(value), visibility: visibility(value),
            isBusy: isBusy(value), organizer: organizer(value), title: value.text("summary"), place: value.text("location"),
            notes: value.text("description"), meetingLink: meetingLink(value), guests: guests,
            attachmentNames: attachments.lazy.map { $0.text("title") ?? "" })
    }

    // MARK: Times

    private enum Point { case day(CivilDate), time(ZonedTime, isZoneKnown: Bool) }

    private func point(_ value: JSONValue) -> Point? {
        if let text = value.text("date") {
            guard let written = InternetTime(text), written.time == nil else { return nil }
            return .day(written.date)
        }
        guard let written = value.text("dateTime").flatMap(InternetTime.init), let time = written.time else { return nil }
        let name = value.text("timeZone"), named = name.flatMap(Zone.init)
        if let instant = written.instant {
            // The moment is right in any zone. Only the dates of a series need the right one.
            return ZonedTime(instant, in: named ?? zone).map { .time($0, isZoneKnown: name == nil || named != nil) }
        }
        return named.map { .time(ZonedTime(time, in: $0), isZoneKnown: true) }
    }

    /// - Parameter end: without one, the event is a day or a moment.
    private func time(_ start: Point, _ end: Point?) -> EventTime? {
        switch (start, end) {
        case (.day(let start), nil): start.adding(days: 1).flatMap { .allDay(start: start, end: $0) }
        case (.time(let start, _), nil): .timed(start: start, end: start)
        case (.day(let start), .day(let end)): .allDay(start: start, end: end)
        case (.time(let start, _), .time(let end, _)): .timed(start: start, end: end)
        default: nil
        }
    }

    private func repetition(_ value: JSONValue, _ time: EventTime) throws(SourceError) -> Event.Repetition {
        guard value["recurrence"] != nil else { return .none }
        guard let list = value.list("recurrence") else { throw .unreadable }
        guard !list.isEmpty else { return .none }
        if case .time(_, isZoneKnown: false)? = value.member("start").flatMap(point) { return .unreadable(.unsupported) }
        var lines: [String] = []
        for element in list {
            guard case .string(let bytes) = element.content else { throw .unreadable }
            lines.append(String(decoding: bytes, as: UTF8.self))
        }
        do { return .series(try Repeats(lines: lines, for: time)) } catch { return .unreadable(error) }
    }

    // MARK: What it says

    private func status(_ value: JSONValue) -> Event.Status {
        switch value.text("status") {
        case "cancelled": .cancelled
        case "tentative": .tentative
        default: .confirmed
        }
    }

    private func visibility(_ value: JSONValue) -> Event.Visibility {
        guard value["visibility"] != nil else { return .standard }
        return switch value.text("visibility") {
        case "default": .standard
        case "public": .everyone
        default: .onlyOwner
        }
    }

    /// Like Google's own free/busy, an event that was declined for this calendar doesn't take up time in it.
    private func isBusy(_ value: JSONValue) -> Bool {
        value.text("transparency") != "transparent"
            && !(value.list("attendees") ?? []).contains { $0.flag("self") == true && $0.text("responseStatus") == "declined" }
    }

    private func meetingLink(_ value: JSONValue) -> String? {
        if let link = value.text("hangoutLink") { return link }
        let entries = value.member("conferenceData")?.list("entryPoints") ?? []
        return (entries.first { $0.text("entryPointType") == "video" } ?? entries.first)?.text("uri")
    }

    // MARK: People

    /// The owner made an event only if Google says so for both the organizer and the creator. In a calendar that others
    /// can write to, the calendar itself is the organizer of what they add. In somebody else's, that person is both.
    private func organizer(_ value: JSONValue) -> Organizer {
        guard let organizer = value.member("organizer") else { return .unknown }
        guard organizer.flag("self") == true else { return .other(person(organizer)) }
        guard let creator = value.member("creator") else { return .unknown }
        if isMain, creator.flag("self") == true { return .owner }
        let creatorIsOwner = owner != nil && creator.text("email").flatMap(EmailAddress.init) == owner
        return creatorIsOwner ? .owner : .other(person(creator))
    }

    private func person(_ value: JSONValue) -> Person { Person(name: value.text("displayName"), address: value.text("email")) }

    private func guests(_ value: JSONValue) throws(SourceError) -> LimitedList<Guest> {
        guard value["attendees"] != nil else { return LimitedList([], limit: 0, isCut: value.flag("attendeesOmitted") == true) }
        guard let list = value.list("attendees") else { throw .unreadable }
        let guests = list.lazy.map { guest in
            let answer: Guest.Answer = switch guest.text("responseStatus") {
            case "accepted": .accepted
            case "tentative": .tentative
            case "declined": .declined
            default: .none
            }
            return Guest(person: person(guest), answer: answer, isOptional: guest.flag("optional") == true, isOwner: isMain && guest.flag("self") == true,
                         isRoom: guest.flag("resource") == true)
        }
        return LimitedList(guests, limit: Event.Limit.guests, isCut: value.flag("attendeesOmitted") == true)
    }
}

/// The answer of `freeBusy`.
enum GoogleFreeBusy {
    /// The busy times of all `calendars` together. A calendar that is missing or has an error isn't free: that throws.
    static func spans(_ value: JSONValue, of calendars: [CalendarID]) throws(SourceError) -> [TimeSpan] {
        guard let answers = value.member("calendars"), case .object(let members) = answers.content else { throw .unreadable }
        var spans: [TimeSpan] = []
        for calendar in calendars {
            guard let answer = members.first(where: { $0.key.elementsEqual(calendar.value.utf8) })?.value else { throw .unreadable }
            if answer["errors"] != nil {
                guard let errors = answer.list("errors") else { throw .unreadable }
                if let error = errors.first { throw error.text("reason") == "internalError" ? .unavailable : .refused }
            }
            guard let busy = answer.list("busy") else { throw .unreadable }
            for time in busy {
                guard let start = time.text("start").flatMap(InternetTime.init)?.instant,
                      let end = time.text("end").flatMap(InternetTime.init)?.instant, let span = TimeSpan(from: start, to: end)
                else { throw .unreadable }
                spans.append(span)
            }
        }
        return spans
    }
}
