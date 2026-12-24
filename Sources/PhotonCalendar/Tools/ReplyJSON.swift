import AgentInterface
import JSON
import CalendarCore
import Policy

// Whatever is from an event is an ``Untrusted`` value, and ``untrusted(_:)`` is the only way to write one: it ends up
// in a field named `untrusted`.

extension JSONOutput {
    fileprivate static func untrusted(_ text: EventText) -> JSONOutput {
        var members: [Member] = [.init("untrusted", .string(text.text.untrustedValue))]
        members.add("cut", ifTrue: text.isCut)
        members.add("hiddenCharacters", ifTrue: text.hasHiddenCharacters)
        return .object(members)
    }

    fileprivate static func untrusted(_ address: EmailAddress) -> JSONOutput { ["untrusted": .string(address.text.untrustedValue)] }

    fileprivate static func names(_ names: [CalendarName]) -> JSONOutput { .array(names.map { .string($0.description) }) }

    fileprivate static func span(_ span: TimeSpan, in zone: Zone) -> JSONOutput {
        ["start": .string(TimeText.text(span.start, in: zone)), "end": .string(TimeText.text(span.end, in: zone))]
    }
}

extension [JSONOutput.Member] {
    /// Facts that are rarely true are left out when they aren't.
    fileprivate mutating func add(_ key: StaticString, ifTrue isTrue: Bool) { if isTrue { append(.init(key, .boolean(true))) } }
    fileprivate mutating func add(_ key: StaticString, _ value: JSONOutput?) { if let value { append(.init(key, value)) } }

    /// Whole days are written with their last day, because most readers take an end that way.
    fileprivate mutating func add(_ time: EventTime, in zone: Zone) {
        func add(weekdayOf date: CivilDate) { append(.init("weekday", .string(TimeText.name(date.weekday).description))) }
        switch time.kind {
        case .allDay(let start, let end):
            add(weekdayOf: start)
            append(.init("firstDay", .string(start.description)))
            append(.init("lastDay", .string((end.adding(days: -1) ?? start).description)))
        case .timed(let start, let end):
            if let local = zone.civilTime(at: start.instant) { add(weekdayOf: local.date) }
            append(.init("start", .string(TimeText.text(start.instant, in: zone))))
            append(.init("end", .string(TimeText.text(end.instant, in: zone))))
            if start.zone != zone { append(.init("startTimeZone", .string(start.zone.name))) }
            if end.zone != start.zone { append(.init("endTimeZone", .string(end.zone.name))) }
        }
    }
}

/// What the model gets: a result, or a text that says why there is none.
enum Told { case result(JSONOutput), problem(String) }

extension ReadingReply {
    func told(in zone: Zone) -> Told {
        let zoneMember = JSONOutput.Member("timeZone", .string(zone.name))
        switch self {
        case .calendars(let calendars):
            return .result(["calendars": .array(calendars.map {
                ["name": .string($0.name.description), "othersCanSeeIt": .boolean($0.isShared), "readOnly": .boolean(!$0.isWritable)]
            })])

        case .freeTimes(let times, let names, let range):
            var members = [zoneMember, .init("calendars", .names(names)), .init("searched", .span(range, in: zone))]
            members.append(.init("free", .array(times.items.map { span in
                var members: [JSONOutput.Member] = []
                let start = ZonedTime(span.start, in: zone), end = ZonedTime(span.end, in: zone)
                if let start, let end, let time = EventTime.timed(start: start, end: end) { members.add(time, in: zone) }
                members.append(.init("minutes", .integer(Int64((span.end.secondsSince1970 - span.start.secondsSince1970) / 60))))
                return .object(members)
            })))
            members.add("more", ifTrue: times.isCut)
            return .result(.object(members))

        case .events(let events, let names, let range, let unclear):
            var members = [zoneMember, .init("notice", .string(CalendarTool.notice)), .init("calendars", .names(names))]
            members.append(.init("searched", .span(range, in: zone)))
            members.append(.init("events", .array(events.items.map { .object($0.members(in: zone)) })))
            members.add("more", events.isCut ? "Some events are missing. Ask for a shorter range." : nil)
            members.add("eventsWithUnknownDates", unclear > 0 ? .integer(Int64(unclear)) : nil)
            return .result(.object(members))

        case .event(let event):
            return .result(.object([zoneMember, .init("notice", .string(CalendarTool.notice))] + event.members(in: zone)))

        case .refused(let answer): return .problem(answer.textForModel)
        case .uncertain:
            return .problem("It isn't certain when the owner is free: the times of some events couldn't be worked out. Ask the owner.")
        case .notRecorded: return .problem("PhotonCalendar can't write its audit log, so it shows nothing. Tell the owner.")
        case .failed(let error): return .problem(error.textForModel)
        }
    }
}

extension ListedEvent {
    fileprivate func members(in zone: Zone) -> [JSONOutput.Member] {
        var members = [JSONOutput.Member("calendar", .string(calendar.description))]
        switch view {
        case .busy(let time):
            members.append(.init("private", .boolean(true)))
            members.add(time, in: zone)
        case .event(let event):
            members.append(.init("event", .string(event.id.value)))
            members.add("date", event.key.map { .string($0.description) })
            members.add(event.time, in: zone)
            members.add("title", event.title.map(JSONOutput.untrusted))
            members.add("place", event.place.map(JSONOutput.untrusted))
            members.add("tentative", ifTrue: event.status == .tentative)
            members.add("ownerIsFree", ifTrue: !event.isBusy)
            members.add("repeats", ifTrue: event.repeats)
            var hidden: [JSONOutput] = []
            func part<Value>(_ part: VisibleEvent.Part<Value>, _ name: JSONOutput, _ add: (Value) -> Void) {
                switch part {
                case .notGranted: hidden.append(name)
                case .shown(let value): add(value)
                }
            }
            part(event.notes, "notes") { members.add("notes", $0.map(JSONOutput.untrusted)) }
            part(event.people, "guests") { people in
                members.add("organizer", people.organizer.json)
                guard !people.guests.isEmpty else { return }
                members.append(.init("guests", .array(people.guests.items.map(\.json))))
                members.add("moreGuests", ifTrue: people.guests.isCut)
            }
            part(event.meetingLink, "meeting link") { members.add("meetingLink", $0.map(JSONOutput.untrusted)) }
            part(event.attachmentNames, "attachments") { names in
                guard !names.isEmpty else { return }
                members.append(.init("attachments", .array(names.items.map(JSONOutput.untrusted))))
                members.add("moreAttachments", ifTrue: names.isCut)
            }
            // The same for every event, so it doesn't tell whether there is something.
            if !hidden.isEmpty { members.append(.init("notShownToYou", .array(hidden))) }
        }
        return members
    }
}

extension Person {
    fileprivate var members: [JSONOutput.Member] {
        var members: [JSONOutput.Member] = []
        members.add("name", name.map(JSONOutput.untrusted))
        members.add("address", address.map(JSONOutput.untrusted))
        return members
    }
}

extension Organizer {
    fileprivate var json: JSONOutput {
        switch self {
        case .owner: "owner"
        case .other(let person): .object(person.members)
        case .unknown: "unknown"
        }
    }
}

extension Guest {
    fileprivate var json: JSONOutput {
        var members = person.members
        let answer: StaticString = switch self.answer {
        case .none: "none"
        case .accepted: "accepted"
        case .tentative: "tentative"
        case .declined: "declined"
        }
        members.append(.init("answer", .string(answer.description)))
        members.add("optional", ifTrue: isOptional)
        members.add("isOwner", ifTrue: isOwner)
        members.add("room", ifTrue: isRoom)
        return .object(members)
    }
}

extension Refusal.Answer {
    var textForModel: String {
        switch self {
        case .notFound:
            "Not found. Check the name of the calendar with list_calendars. For an event, give \"event\" and \"date\" exactly as in list_events."
        case .actionNotGranted(let action): "Your role doesn't have \"\(action.rawValue)\". Only the owner can change that."
        case .timeOutsideWindow(let back, let ahead): "Your role reaches from \(back) days ago to \(ahead) days ahead."
        case .calendarReadOnly: "You can't change this calendar."
        case .tooManyGuests(let limit): "An event can have at most \(limit) guests."
        case .notOrganizer: "Somebody else made this event, so it can't be changed here."
        case .eventNotChangeable: "Your role can't change this event."
        case .hiddenDetail(.meetingLinks): "This text has a link in it that your role doesn't show you, so you can't replace the text."
        case .hiddenDetail(let detail): "Your role doesn't show you the \(detail.rawValue) of events, so you can't replace them. Leave \"\(detail.rawValue)\" out."
        case .notInvited: "The owner isn't invited to this event."
        case .eventNotComplete: "This event has parts that PhotonCalendar can't read, so it doesn't change it."
        }
    }
}

extension SourceError {
    var textForModel: String {
        switch self {
        case .unavailable: "The calendar can't be reached now. Try again later."
        case .loginRefused: "The calendar doesn't accept PhotonCalendar's login any more. Tell the owner."
        case .refused: "The calendar refused this. Tell the owner."
        case .tooManyRequests: "The calendar gets too many requests. Try again in a few minutes."
        case .unreadable: "The calendar's answer couldn't be understood. Tell the owner."
        case .cancelled: "PhotonCalendar stopped before there was a result."
        }
    }
}
