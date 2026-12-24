/// Reads the events in an iCalendar object of a calendar server. One object has one event, or one series with the dates that
/// were changed by themselves (RFC 4791 section 4.1).
package struct ICalendarReader: Sendable {
    package let calendar: CalendarID
    /// All addresses of the owner.
    package let owners: Set<EmailAddress>
    /// For times that name no zone.
    package let zone: Zone
    /// Whether others write to the calendar. Nothing in an event proves who made it, so then none counts as the owner's.
    package let othersWrite: Bool

    package init(calendar: CalendarID, owners: Set<EmailAddress>, zone: Zone, othersWrite: Bool = false) {
        self.calendar = calendar
        self.owners = owners
        self.zone = zone
        self.othersWrite = othersWrite
    }

    /// Empty if the object has something else than events, such as a task.
    /// - Parameters:
    ///   - id: names the object at the server. A date that was changed by itself gets an id made of this one and its date.
    ///   - version: of the whole object.
    ///   - work: a limit for all objects of a list together. One object may take a fifth of it at most.
    package func events(in object: ICalendar, id: EventID, version: EventVersion, work: WorkLimit = WorkLimit()) throws(ICalendarError) -> [Event] {
        try work.part(200_000) { part in Result { () throws(ICalendarError) in try events(in: object, id: id, version: version, ICalendarZones(object.root, work: part)) } }.get()
    }

    private func events(in object: ICalendar, id: EventID, version: EventVersion, _ zones: ICalendarZones) throws(ICalendarError) -> [Event] {
        let components = object.root.components.filter { $0.name == "VEVENT" }
        guard let first = components.first else { return [] }
        guard let uid = try first.value("UID"), !uid.isEmpty else { throw .malformed }
        var master: Event?, dates: [Event] = [], reachesFurther = false
        for component in components {
            guard try component.value("UID") == uid else { throw .malformed }
            guard let recurrence = try component.one("RECURRENCE-ID") else {
                guard master == nil else { throw .malformed }
                master = try event(component, id: id, version: version, zones, key: nil)
                continue
            }
            // Such a date changes all later ones too.
            if recurrence.parameters.contains(where: { $0.name == "RANGE" }) { reachesFurther = true }
            let key: OccurrenceKey = switch try point(recurrence, zones) {
            case .day(let date): .date(date)
            case .time(let time, _): .instant(time.instant)
            }
            guard let own = Self.id(of: key, in: id) else { throw .malformed }
            dates.append(try event(component, id: own, version: version, zones, key: (id, key)))
        }
        guard Set(dates.map(\.id)).count == dates.count else { throw .malformed }
        guard let found = master else { return dates }
        if reachesFurther {
            return [try event(components.first { $0.all("RECURRENCE-ID").isEmpty }!, id: id, version: version, zones, key: nil, repetition: .unreadable(.unsupported))] + dates
        }
        return [found] + dates
    }

    /// The id of a date that was changed by itself.
    package static func id(of key: OccurrenceKey, in series: EventID) -> EventID? { EventID("\(series.value)#\(key)") }

    /// The object, and the date if it is one that was changed by itself.
    package static func parts(of id: EventID) -> (series: EventID, key: OccurrenceKey?)? {
        guard let mark = id.value.lastIndex(of: "#") else { return (id, nil) }
        guard let series = EventID(String(id.value[..<mark])), let key = OccurrenceKey(id.value[id.value.index(after: mark)...]) else { return nil }
        return (series, key)
    }

    private func event(
        _ component: ICalendar.Component, id: EventID, version: EventVersion, _ zones: ICalendarZones, key: (EventID, OccurrenceKey)?,
        repetition given: Event.Repetition? = nil
    ) throws(ICalendarError) -> Event {
        let (time, isZoneKnown) = try time(of: component, zones)
        let repetition: Event.Repetition = if let given { given } else if let (series, key) = key { .changedDate(of: series, key) } else {
            repetition(component, time, isZoneKnown, zones)
        }
        let guests = guests(component), status = try component.value("STATUS")?.uppercased()
        let classification = try component.value("CLASS")?.uppercased()
        let isDeclined = guests.items.contains { $0.isOwner && $0.answer == .declined }
        return Event(
            id: id, calendar: calendar, version: version, time: time, repetition: repetition,
            status: status == "CANCELLED" ? .cancelled : status == "TENTATIVE" ? .tentative : .confirmed,
            visibility: classification == nil ? .standard : classification == "PUBLIC" ? .everyone : .onlyOwner,
            isBusy: try component.value("TRANSP")?.uppercased() != "TRANSPARENT" && !isDeclined, organizer: try organizer(component, guests),
            title: try component.text("SUMMARY"), place: try component.text("LOCATION"), notes: try component.text("DESCRIPTION"),
            meetingLink: (component.all("CONFERENCE") + component.all("X-GOOGLE-CONFERENCE")).first?.value, guests: guests,
            attachmentNames: component.all("ATTACH").lazy.map { $0.parameter("FILENAME") ?? $0.parameter("X-FILENAME") ?? "" })
    }

    // MARK: Times

    enum Point { case day(CivilDate), time(ZonedTime, isZoneKnown: Bool) }

    func point(_ property: ICalendar.Property, _ zones: ICalendarZones) throws(ICalendarError) -> Point {
        switch DateText(property.value) {
        case nil: throw .malformed
        case .date(let date): return .day(date)
        case .utc(let instant):
            guard let time = ZonedTime(instant, in: .utc) else { throw .malformed }
            return .time(time, isZoneKnown: true)
        case .clock(let clock):
            guard let name = property.parameter("TZID") else { return .time(ZonedTime(clock, in: zone), isZoneKnown: true) }
            switch try zones.zone(name) {
            case .zone(let zone): return .time(ZonedTime(clock, in: zone), isZoneKnown: true)
            case .described(let component):
                guard let time = ZonedTime(try zones.instant(of: clock, in: component), in: zone) else { throw .malformed }
                return .time(time, isZoneKnown: false)
            }
        }
    }

    private func time(of component: ICalendar.Component, _ zones: ICalendarZones) throws(ICalendarError) -> (EventTime, isZoneKnown: Bool) {
        guard let start = try component.one("DTSTART") else { throw .malformed }
        let end = try component.one("DTEND"), duration = try component.value("DURATION")
        guard end == nil || duration == nil else { throw .malformed }
        let time: EventTime?, isKnown: Bool
        switch (try point(start, zones), try end.map { end throws(ICalendarError) in try point(end, zones) }) {
        case (.day(let start), nil):
            let length = try duration.map { text throws(ICalendarError) in try Self.duration(text) } ?? (days: 1, seconds: 0)
            guard length.seconds == 0 else { throw .malformed }
            (time, isKnown) = (start.adding(days: length.days).flatMap { .allDay(start: start, end: $0) }, true)
        case (.day(let start), .day(let end)):
            // Some programs write the same day twice for one day.
            (time, isKnown) = (start == end ? start.adding(days: 1).flatMap { .allDay(start: start, end: $0) } : .allDay(start: start, end: end), true)
        case (.time(let start, let isZoneKnown), nil):
            let length = try duration.map { text throws(ICalendarError) in try Self.duration(text) } ?? (days: 0, seconds: 0)
            // Days are days on the clock, and the rest is exact (RFC 5545 section 3.3.6).
            let end = start.civil.date.adding(days: length.days).flatMap {
                CivilTime(date: $0, hour: start.civil.hour, minute: start.civil.minute, second: start.civil.second)
            }.map { length.days == 0 ? start : ZonedTime($0, in: start.zone) }.flatMap {
                ZonedTime(Instant(secondsSince1970: $0.instant.secondsSince1970 + length.seconds), in: start.zone)
            }
            (time, isKnown) = (end.flatMap { .timed(start: start, end: $0) }, isZoneKnown)
        case (.time(let start, let isStartKnown), .time(let end, let isEndKnown)): (time, isKnown) = (.timed(start: start, end: end), isStartKnown && isEndKnown)
        default: throw .malformed
        }
        guard let time else { throw .malformed }
        return (time, isKnown)
    }

    /// Such as `P1D`, `PT1H30M` or `P2W`. Not a negative one.
    static func duration(_ text: String) throws(ICalendarError) -> (days: Int, seconds: Int) {
        var rest = text.uppercased()[...]
        if rest.first == "+" { rest.removeFirst() }
        guard rest.popFirst() == "P" else { throw .malformed }
        var days = 0, seconds = 0, isTime = false, units = Substring("WDHMS"), count = 0
        while let character = rest.first {
            if character == "T", !isTime {
                isTime = true
                rest.removeFirst()
                continue
            }
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            rest = rest.dropFirst(digits.count)
            guard 1...7 ~= digits.count, let number = Int(digits), let unit = rest.popFirst(), let place = units.firstIndex(of: unit), "HMS".contains(unit) == isTime
            else { throw .malformed }
            units = units[units.index(after: place)...]
            count += 1
            switch unit {
            case "W": days += number * 7
            case "D": days += number
            case "H": seconds += number * 3600
            case "M": seconds += number * 60
            default: seconds += number
            }
        }
        guard count > 0 else { throw .malformed }
        return (days, seconds)
    }

    private func repetition(_ component: ICalendar.Component, _ time: EventTime, _ isZoneKnown: Bool, _ zones: ICalendarZones) -> Event.Repetition {
        let properties = component.properties.filter { ["RRULE", "RDATE", "EXDATE", "EXRULE"].contains($0.name) }
        guard !properties.isEmpty else { return .none }
        guard isZoneKnown else { return .unreadable(.unsupported) }
        var lines: [String] = []
        for property in properties {
            var line = property.name
            if let kind = property.parameter("VALUE") { line += ";VALUE=\(kind)" }
            if let name = property.parameter("TZID") {
                guard case .zone(let zone)? = try? zones.zone(name) else { return .unreadable(.unsupported) }
                line += ";TZID=\(zone.name)"
            } else if case .timed = time.kind, property.name != "RRULE", case .clock? = DateText(property.value.prefix { $0 != "," }) {
                // Without a zone it is the owner's, like for the event itself.
                line += ";TZID=\(zone.name)"
            }
            lines.append("\(line):\(property.value)")
        }
        do { return .series(try Repeats(lines: lines, for: time)) } catch { return .unreadable(error) }
    }

    // MARK: People

    /// Some servers put an id of their own where the address belongs, and the address beside it.
    static func address(_ property: ICalendar.Property) -> String? {
        let value = property.value
        if value.prefix(7).lowercased() == "mailto:" { return String(value.dropFirst(7)) }
        return property.parameter("EMAIL")
    }

    func isOwner(_ property: ICalendar.Property) -> Bool { Self.address(property).flatMap(EmailAddress.init).map(owners.contains) ?? false }

    private func organizer(_ component: ICalendar.Component, _ guests: LimitedList<Guest>) throws(ICalendarError) -> Organizer {
        let own: Organizer = othersWrite ? .unknown : .owner
        // Only an event that is sent to somebody has one.
        guard let organizer = try component.one("ORGANIZER") else { return guests.isEmpty ? own : .unknown }
        return isOwner(organizer) ? own : .other(Person(name: organizer.parameter("CN"), address: Self.address(organizer)))
    }

    private func guests(_ component: ICalendar.Component) -> LimitedList<Guest> {
        LimitedList(component.all("ATTENDEE").lazy.map { property in
            let answer: Guest.Answer = switch property.parameter("PARTSTAT")?.uppercased() {
            case "ACCEPTED": .accepted
            case "TENTATIVE": .tentative
            case "DECLINED": .declined
            default: .none
            }
            return Guest(
                person: Person(name: property.parameter("CN"), address: Self.address(property)), answer: answer,
                isOptional: ["OPT-PARTICIPANT", "NON-PARTICIPANT"].contains(property.parameter("ROLE")?.uppercased()), isOwner: isOwner(property),
                isRoom: ["ROOM", "RESOURCE"].contains(property.parameter("CUTYPE")?.uppercased()))
        }, limit: Event.Limit.guests)
    }
}
