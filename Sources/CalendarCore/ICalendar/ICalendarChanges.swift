/// Changes to an iCalendar object. Only what is different is written anew. Everything else stays as it was, also what
/// PhotonCalendar doesn't know.
extension ICalendar {
    /// A new object with one event.
    /// - Parameters:
    ///   - uid: never used before.
    ///   - owner: the organizer, if there are guests.
    package init(adding content: EventContent, uid: String, owner: EmailAddress, at now: Instant) throws(ICalendarError) {
        guard let id = Property.text("UID", uid) else { throw .malformed }
        root = Component(name: "VCALENDAR", properties: [.init("VERSION", "2.0"), .init("PRODID", "-//PhotonCalendar//EN"), .init("CALSCALE", "GREGORIAN")])
        var event = Component(name: "VEVENT", properties: [id, .init("DTSTAMP", "\(DateText.utc(now))"), .init("SEQUENCE", "0")])
        try event.apply(content, insteadOf: nil, owner: owner)
        root.components.append(event)
        addZones()
    }

    /// Puts `new` where `old` was.
    /// - Parameter key: for one date of a series only. It becomes an event of its own in the object, if it isn't yet.
    package mutating func replace(_ key: OccurrenceKey?, _ old: EventContent, with new: EventContent, owner: EmailAddress, reader: ICalendarReader, at now: Instant) throws(ICalendarError) {
        let index = try place(of: key, reader, orNew: old.time)
        try root.components[index].apply(new, insteadOf: old, owner: owner)
        if key == nil, old.time != new.time || old.repeats != new.repeats { try removeLostDates(new, reader) }
        try root.components[index].count(at: now)
        addZones()
    }

    /// Takes one date out of a series. A whole event is removed by removing its object.
    package mutating func remove(_ key: OccurrenceKey, reader: ICalendarReader, at now: Instant) throws(ICalendarError) {
        if let own = try index(of: key, reader) { root.components.remove(at: own) }
        guard let master = try index(of: nil, reader) else {
            // The owner was only invited to some dates.
            guard root.components.contains(where: { $0.name == "VEVENT" }) else { throw .unsupported }
            return
        }
        guard let start = try root.components[master].one("DTSTART") else { throw .malformed }
        root.components[master].properties.append(try Self.property("EXDATE", key, like: start, reader, ICalendarZones(root)))
        try root.components[master].count(at: now)
    }

    /// Sets the owner's answer, and nothing else.
    package mutating func answer(_ key: OccurrenceKey?, _ answer: Guest.Answer, time: EventTime, reader: ICalendarReader, at now: Instant) throws(ICalendarError) {
        let index = try place(of: key, reader, orNew: time)
        let word = switch answer { case .none: "NEEDS-ACTION"; case .accepted: "ACCEPTED"; case .tentative: "TENTATIVE"; case .declined: "DECLINED" }
        var found = false
        root.components[index].properties = try root.components[index].properties.map { property throws(ICalendarError) in
            guard property.isNamed("ATTENDEE"), reader.isOwner(property) else { return property }
            found = true
            return try property.with("PARTSTAT", word)
        }
        guard found else { throw .unsupported }
        // The sequence belongs to the organizer.
        root.components[index].set("DTSTAMP", "\(DateText.utc(now))")
    }

    // MARK: Parts

    private func index(of key: OccurrenceKey?, _ reader: ICalendarReader) throws(ICalendarError) -> Int? {
        let zones = ICalendarZones(root)
        for (index, component) in root.components.enumerated() where component.name == "VEVENT" {
            let found: OccurrenceKey? = switch try component.one("RECURRENCE-ID").map({ property throws(ICalendarError) in try reader.point(property, zones) }) {
            case nil: nil
            case .day(let date)?: .date(date)
            case .time(let time, _)?: .instant(time.instant)
            }
            if found == key { return index }
        }
        return nil
    }

    /// Where the event is. For a date that isn't an event of its own yet, a new one is made of the series.
    private mutating func place(of key: OccurrenceKey?, _ reader: ICalendarReader, orNew time: EventTime) throws(ICalendarError) -> Int {
        if let index = try index(of: key, reader) { return index }
        guard let key, let master = try index(of: nil, reader), let start = try root.components[master].one("DTSTART") else { throw .malformed }
        var own = root.components[master]
        for name in ["RRULE", "RDATE", "EXDATE", "DURATION"] as [StaticString] { own.set(name, []) }
        own.set(time)
        own.properties.append(try Self.property("RECURRENCE-ID", key, like: start, reader, ICalendarZones(root)))
        let index = root.components.lastIndex { $0.name == "VEVENT" }! + 1
        root.components.insert(own, at: index)
        return index
    }

    /// A date of a series, written like the start of the series, because many programs compare the texts.
    private static func property(
        _ name: StaticString, _ key: OccurrenceKey, like start: Property, _ reader: ICalendarReader, _ zones: ICalendarZones
    ) throws(ICalendarError) -> Property {
        switch (try reader.point(start, zones), key) {
        case (.day, .date(let date)): return Property(name, [("VALUE", "DATE")], "\(DateText.date(date))")
        case (.time(let first, isZoneKnown: true), .instant(let instant)):
            guard let time = ZonedTime(instant, in: first.zone) else { throw .malformed }
            // The first of two times is meant. Only UTC can say the second.
            if start.value.hasSuffix("Z") || time.isSecond { return Property(name, "\(DateText.utc(instant))") }
            var zone: [(StaticString, String)] = []
            if let name = start.parameter("TZID") { zone = [("TZID", name)] }
            return Property(name, zone, "\(DateText.clock(time.civil))")
        default: throw .unsupported
        }
    }

    /// Takes out dates that were changed by themselves and that the series doesn't have any more.
    private mutating func removeLostDates(_ new: EventContent, _ reader: ICalendarReader) throws(ICalendarError) {
        let zones = ICalendarZones(root)
        let work = WorkLimit()
        var kept: [Component] = []
        for component in root.components {
            if component.name == "VEVENT", let property = try component.one("RECURRENCE-ID") {
                let key: OccurrenceKey = switch try reader.point(property, zones) {
                case .day(let date): .date(date)
                case .time(let time, _): .instant(time.instant)
                }
                guard let repeats = new.repeats else { continue }
                do { guard try Series(time: new.time, repeats: repeats).contains(key, work: work) else { continue } } catch { throw .unsupported }
            }
            kept.append(component)
        }
        root.components = kept
    }

    /// Adds the rules of all zones that are named and not described yet.
    private mutating func addZones() {
        var described = Set(root.components.filter { $0.name == "VTIMEZONE" }.compactMap { $0.all("TZID").first?.value }), new: [Component] = []
        for component in root.components where component.name == "VEVENT" {
            for property in component.properties {
                guard let name = property.parameter("TZID"), let zone = ICalendarZones.known(name), described.insert(name).inserted,
                      let year = Int(property.value.prefix(4))
                else { continue }
                var component = ICalendarZones.component(for: zone, from: year)
                component.set("TZID", name)
                new.append(component)
            }
        }
        root.components.insert(contentsOf: new, at: 0)
    }
}

extension ICalendar.Property {
    /// The same with another value of one parameter.
    fileprivate func with(_ parameter: StaticString, _ value: String) throws(ICalendarError) -> ICalendar.Property {
        // All others stay as they are written.
        let bytes = Array(line.utf8), name = Array(";\(parameter)=".utf8)
        var index = 0, isQuoted = false, found: Range<Int>?, colon = bytes.count
        while index < bytes.count {
            if bytes[index] == 0x22 { isQuoted.toggle() }
            if !isQuoted {
                if bytes[index] == 0x3A {
                    colon = index
                    break
                }
                if found == nil, bytes[index...].prefix(name.count).elementsEqual(name, by: { $0 == $1 || (0x61...0x7A ~= $0 && $0 - 0x20 == $1) }) {
                    var end = index + name.count, isQuoted = false
                    while end < bytes.count, isQuoted || (bytes[end] != 0x3A && bytes[end] != 0x3B) {
                        if bytes[end] == 0x22 { isQuoted.toggle() }
                        end += 1
                    }
                    found = index..<end
                    index = end
                    continue
                }
            }
            index += 1
        }
        let range = found ?? colon..<colon
        return try ICalendar.Property(line: String(decoding: bytes[..<range.lowerBound], as: UTF8.self) + ";\(parameter)=\(value)"
            + String(decoding: bytes[range.upperBound...], as: UTF8.self))
    }
}

extension ICalendar.Component {
    fileprivate mutating func set(_ time: EventTime) {
        set("DURATION", [])
        switch time.kind {
        case .allDay(let start, let end):
            set("DTSTART", [.init("DTSTART", [("VALUE", "DATE")], "\(DateText.date(start))")])
            set("DTEND", [.init("DTEND", [("VALUE", "DATE")], "\(DateText.date(end))")])
        case .timed(let start, let end):
            func property(_ name: StaticString, _ time: ZonedTime) -> ICalendar.Property {
                // The second of two times on the clock can only be said in UTC.
                if time.zone == .utc || time.isSecond { return .init(name, "\(DateText.utc(time.instant))") }
                return .init(name, [("TZID", time.zone.name)], "\(DateText.clock(time.civil))")
            }
            set("DTSTART", [property("DTSTART", start)])
            set("DTEND", [property("DTEND", end)])
        }
    }

    /// One more change by the organizer.
    fileprivate mutating func count(at now: Instant) throws(ICalendarError) {
        let sequence = try value("SEQUENCE").flatMap { Int($0) } ?? 0
        guard 0..<Int(Int32.max) ~= sequence else { throw .malformed }
        set("SEQUENCE", "\(sequence + 1)")
        set("DTSTAMP", "\(DateText.utc(now))")
        set("LAST-MODIFIED", "\(DateText.utc(now))")
    }

    fileprivate mutating func apply(_ new: EventContent, insteadOf old: EventContent?, owner: EmailAddress) throws(ICalendarError) {
        if new.time != old?.time { set(new.time) }
        if new.repeats != old?.repeats {
            // A series can't begin with the second of two times, because its rule goes by the clock.
            if new.repeats != nil, case .timed(let start, _) = new.time.kind, start.isSecond { throw .unsupported }
            let dates: [ICalendar.Property] = try (new.repeats?.lines ?? []).map { line throws(ICalendarError) in try .init(line: line) }
            for name in ["RRULE", "RDATE", "EXDATE"] as [StaticString] { set(name, dates.filter { $0.isNamed(name) }) }
        }
        func text(_ name: StaticString, _ text: String) throws(ICalendarError) -> [ICalendar.Property] {
            guard !text.isEmpty else { return [] }
            guard let property = ICalendar.Property.text(name, text) else { throw .unsupported }
            return [property]
        }
        if new.title != old?.title { set("SUMMARY", try text("SUMMARY", new.title)) }
        if new.place != old?.place {
            set("LOCATION", try text("LOCATION", new.place))
            // They say the old place in other ways.
            for name in ["GEO", "X-APPLE-STRUCTURED-LOCATION"] as [StaticString] { set(name, []) }
        }
        if new.notes != old?.notes {
            set("DESCRIPTION", try text("DESCRIPTION", new.notes))
            set("X-ALT-DESC", [])
        }
        if new.visibility != old?.visibility {
            let word: String? = switch new.visibility { case .standard: nil; case .everyone: "PUBLIC"; case .onlyOwner: "PRIVATE" }
            set("CLASS", word)
        }
        if new.isBusy != old?.isBusy { set("TRANSP", new.isBusy ? "OPAQUE" : "TRANSPARENT") }
        if new.guests != old?.guests ?? [] { try setGuests(new.guests, owner) }
    }

    /// Guests that stay keep their lines, and so their answers.
    private mutating func setGuests(_ guests: [EventContent.Invitee], _ owner: EmailAddress) throws(ICalendarError) {
        let before = all("ATTENDEE")
        func address(_ property: ICalendar.Property) -> EmailAddress? { ICalendarReader.address(property).flatMap(EmailAddress.init) }
        guard !guests.isEmpty else {
            set("ATTENDEE", [])
            set("ORGANIZER", [])
            return
        }
        let mail = "mailto:\(owner.text.untrustedValue)"
        if all("ORGANIZER").isEmpty { set("ORGANIZER", [.init("ORGANIZER", mail)]) }
        var lines = before.filter { address($0) == owner }
        if lines.isEmpty { lines = [.init("ATTENDEE", [("PARTSTAT", "ACCEPTED"), ("ROLE", "REQ-PARTICIPANT")], mail)] }
        for guest in guests {
            let role = guest.isOptional ? "OPT-PARTICIPANT" : "REQ-PARTICIPANT"
            if let known = before.first(where: { address($0) == guest.address }) {
                let wasOptional = ["OPT-PARTICIPANT", "NON-PARTICIPANT"].contains(known.parameter("ROLE")?.uppercased())
                lines.append(wasOptional == guest.isOptional ? known : try known.with("ROLE", role))
            } else {
                lines.append(.init(
                    "ATTENDEE", [("PARTSTAT", "NEEDS-ACTION"), ("ROLE", role), ("RSVP", "TRUE")], "mailto:\(guest.address.text.untrustedValue)"))
            }
        }
        set("ATTENDEE", lines)
    }
}
