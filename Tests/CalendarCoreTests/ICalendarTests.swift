import Testing

@testable import CalendarCore

private let home = CalendarID("home")!, id = EventID("a.ics")!, version = EventVersion("\"1\"")!
private let alex = EmailAddress("alex@example.com")!, kim = EmailAddress("kim@example.com")!, robin = EmailAddress("robin@example.com")!
private let berlin = Zone("Europe/Berlin")!, newYork = Zone("America/New_York")!
private let reader = ICalendarReader(calendar: home, owners: [alex, EmailAddress("alex@example.org")!], zone: berlin)
private let now = Instant(secondsSince1970: 1_811_900_000)

private func object(_ events: String..., zones: String = "") throws(ICalendarError) -> ICalendar {
    let all = events.map { "BEGIN:VEVENT\nUID:1\nDTSTAMP:20270101T000000Z\n\($0)\nEND:VEVENT\n" }.joined()
    return try ICalendar(Array("BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:x\n\(zones)\(all)END:VCALENDAR\n".utf8))
}
private func events(_ object: ICalendar) throws -> [Event] { try reader.events(in: object, id: id, version: version) }
private func event(_ lines: String, zones: String = "") throws -> Event { try #require(try events(object(lines, zones: zones)).first) }
private func text(_ object: ICalendar) -> String { String(decoding: object.bytes, as: UTF8.self).replacing("\r\n ", with: "").replacing("\r\n", with: "\n") }
private func problem<T>(_ body: () throws -> T) -> ICalendarError? { do { _ = try body(); return nil } catch { return error as? ICalendarError } }

private func time(_ day: Int, _ hour: Int, _ minutes: Int = 60, zone: Zone = berlin) -> EventTime {
    let start = ZonedTime(CivilTime(date: CivilDate(year: 2027, month: 6, day: day)!, hour: hour, minute: 0)!, in: zone)
    return .timed(start: start, end: ZonedTime(Instant(secondsSince1970: start.instant.secondsSince1970 + minutes * 60), in: zone)!)!
}
private func key(_ day: Int, _ hour: Int) -> OccurrenceKey { OccurrenceKey(time(day, hour)) }

/// What an event says, as it would be written.
private func content(_ event: Event) throws -> EventContent {
    let repeats: Repeats? = if case .series(let repeats) = event.repetition { repeats } else { nil }
    func text(_ text: EventText?) -> String { text?.text.untrustedValue ?? "" }
    return try EventContent(
        time: event.time, repeats: repeats, title: text(event.title), place: text(event.place), notes: text(event.notes),
        guests: event.guests.items.filter { !$0.isOwner }.map { .init(address: try #require($0.person.address), isOptional: $0.isOptional) },
        visibility: event.visibility, isBusy: event.isBusy)
}

@Suite(.timeLimit(.minutes(1))) struct ICalendarTests {
    // MARK: The format

    @Test func linesAndParameters() throws {
        let written = "BEGIN:VCALENDAR\r\nX-A;b=\"x;y:z\",w;C=^n^'^^^x:a:b\r\nBEGIN:VEVENT\r\nSUMM\r\n ARY:Caf\r\n\u{9}é\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n\r\n"
        let object = try ICalendar(Array(written.utf8)), property = try #require(object.root.properties.first)
        #expect(property.name == "X-A" && property.value == "a:b")
        #expect(property.parameters.map(\.name) == ["B", "C"] && property.parameters.map(\.values) == [["x;y:z", "w"], ["\n\"^^x"]])
        #expect(object.root.components.first?.properties.first?.line == "SUMMARY:Café")
    }

    /// A line can be folded in the middle of a character.
    @Test func foldingWithinACharacter() throws {
        var bytes = Array("BEGIN:VCALENDAR\r\nX:".utf8)
        bytes += [0xC3, 0x0D, 0x0A, 0x20, 0xA9] + Array("\r\nEND:VCALENDAR\r\n".utf8)
        #expect(try ICalendar(bytes).root.properties.first?.value == "é")
    }

    /// Everybody can send such an invitation. Each rule alone is within its limit.
    @Test func manyRulesAreRefusedQuickly() throws {
        func zone(_ name: String, _ parts: Int, _ part: String) -> String {
            "BEGIN:VTIMEZONE\nTZID:\(name)\n" + String(repeating: "BEGIN:STANDARD\nTZOFFSETFROM:+0000\nTZOFFSETTO:+0000\n\(part)\nEND:STANDARD\n", count: parts) + "END:VTIMEZONE\n"
        }
        let start = "DTSTART;TZID=X:20270602T090000"
        let long = try object(start, zones: zone("X", 2000, "DTSTART:16500101T000000\nRRULE:FREQ=DAILY;COUNT=999999999")), clock = ContinuousClock()
        var found: ICalendarError?
        let duration = clock.measure { found = problem { try events(long) } }
        #expect(found == .unsupported && duration < .seconds(20), "\(duration)")
        // Without rules, but with many times. Each could have its own name too.
        let dates = "\(start)\nRRULE:FREQ=DAILY" + (1...1500).map { "\nEND:VEVENT\nBEGIN:VEVENT\nUID:1\nRECURRENCE-ID;TZID=X:20270602T09\(10 + $0 % 50)00\n\(start)" }.joined()
        #expect(problem { try events(object(dates, zones: zone("X", 2000, "DTSTART:19700101T000000"))) } == .unsupported)
        // Many dates, all the same or not, and lines without a meaning are read again for each time.
        let many = "DTSTART:19700101T000000" + (1...10).map { _ in "\nRDATE:" + Array(repeating: "19700101T000000", count: 3000).joined(separator: ",") }.joined()
        let some = "DTSTART:19700101T000000\nRDATE:" + Array(repeating: "19700101T000000", count: 3000).joined(separator: ",")
        let junk = "DTSTART:19700101T000000" + String(repeating: "\nX-A:b", count: 8000)
        for part in [many, some, junk] {
            let object = try object(dates, zones: zone("X", 1, part))
            let duration = clock.measure { found = problem { try events(object) } }
            #expect(found == .unsupported && duration < .seconds(20), "\(duration)")
        }
        // A list has a limit for all its objects together, and what one object takes counts for the next.
        let work = WorkLimit(150_000)
        #expect(problem { try reader.events(in: long, id: id, version: version, work: work) } == .unsupported && work.left == 0)
        let small = try object(start, zones: zone("X", 1, "DTSTART:19700101T000000"))
        #expect(problem { try reader.events(in: small, id: id, version: version, work: work) } == .unsupported)
        #expect(try events(small).count == 1)
    }

    /// Any property can name a zone, and its value can be anything.
    @Test(arguments: ["-999", "0000", "9999", "99999999", "tomorrow", "+123"]) func strangeYears(value: String) throws {
        var object = try object("DTSTART:20270602T090000Z\nDTEND:20270602T100000Z\nSUMMARY:Lunch\nX-A;TZID=Europe/Paris:\(value)")
        let old = try content(try #require(try events(object).first)), new = try EventContent(time: old.time, title: "Dinner")
        try object.replace(nil, old, with: new, owner: alex, reader: reader, at: now)
        #expect(try events(object).first?.title?.text.untrustedValue == "Dinner")
    }

    @Test func writingFoldsLines() throws {
        let long = String(repeating: "é👩‍👧,\\", count: 100)
        let object = ICalendar(root: .init(name: "VCALENDAR", properties: [try #require(.text("X-LONG", long))]))
        let bytes = object.bytes
        for line in String(decoding: bytes, as: UTF8.self).split(separator: "\r\n") { #expect(line.utf8.count <= 75) }
        #expect(try ICalendar(bytes) == object && ICalendar(bytes).root.properties.first?.text == long)
    }

    @Test func brokenObjects() throws {
        for (broken, expected) in [
            ("", ICalendarError.malformed), ("BEGIN:VCALENDAR", .malformed), ("BEGIN:VEVENT\nEND:VEVENT", .malformed), ("X:1\nBEGIN:VCALENDAR\nEND:VCALENDAR", .malformed),
            ("BEGIN:VCALENDAR\nEND:VEVENT", .malformed), ("BEGIN:VCALENDAR\nEND:VCALENDAR\nBEGIN:VCALENDAR\nEND:VCALENDAR", .malformed),
            ("BEGIN:VCALENDAR\nBEGIN:VCALENDAR\nEND:VCALENDAR\nEND:VCALENDAR", .malformed), ("BEGIN:VCALENDAR\nNO COLON\nEND:VCALENDAR", .malformed),
            ("BEGIN:VCALENDAR\nX;A:1\nEND:VCALENDAR", .malformed), ("BEGIN:VCALENDAR\nX;A=\"1:2\nEND:VCALENDAR", .malformed), ("BEGIN:VCALENDAR\nX;A=1;A=2:2\nEND:VCALENDAR", .malformed),
            ("BEGIN:VCALENDAR\nX:\u{0}\nEND:VCALENDAR", .malformed), ("BEGIN:VCALENDAR\nX;A=\"1\"2:3\nEND:VCALENDAR", .malformed),
            (String(repeating: "BEGIN:A\n", count: 9), .malformed), ("BEGIN:VCALENDAR\n" + String(repeating: "BEGIN:A\n", count: 9), .tooLong),
            ("BEGIN:VCALENDAR\nX:" + String(repeating: "x", count: 300_000), .tooLong), (String(repeating: "x", count: 1_100_000), .tooLong),
            ("BEGIN:VCALENDAR\n" + String(repeating: "X:1\n", count: 20_001), .tooLong), ("BEGIN:VCALENDAR\n" + String(repeating: "BEGIN:A\nEND:A\n", count: 5001), .tooLong),
        ] {
            #expect(problem { try ICalendar(Array(broken.utf8)) } == expected, "\(broken.prefix(60))")
        }
        #expect(problem { try ICalendar(Array("BEGIN:VCALENDAR\nX:".utf8) + [0xFF] + Array("\nEND:VCALENDAR".utf8)) } == .malformed)
    }

    // MARK: Events

    @Test func anEvent() throws {
        let found = try event("""
            DTSTART;TZID=Europe/Berlin:20270602T090000
            DTEND;TZID=America/New_York:20270602T050000
            SUMMARY:Lunch\\, with \\"Kim\\"\\nand others
            LOCATION:Room 1\\;2
            DESCRIPTION:a\\\\nb
            STATUS:TENTATIVE
            CLASS:CONFIDENTIAL
            TRANSP:TRANSPARENT
            CONFERENCE;VALUE=URI:https://meet.example.com/1
            ATTACH;FILENAME=plan.pdf:https://example.com/x
            ORGANIZER;CN="Kim, K":mailto:kim@example.com
            ATTENDEE;PARTSTAT=ACCEPTED:MAILTO:ALEX@example.org
            ATTENDEE;ROLE=OPT-PARTICIPANT;EMAIL=robin@example.com:urn:uuid:1
            ATTENDEE;CUTYPE=ROOM:urn:uuid:2
            """)
        #expect(found.time.span(daysIn: .utc).length == 7200 && found.repetition == .none && found.id == id)
        #expect(found.title?.text.untrustedValue == "Lunch, with \"Kim\"\nand others" && found.title?.hasHiddenCharacters == true)
        #expect(found.place?.text.untrustedValue == "Room 1;2" && found.notes?.text.untrustedValue == "a\\nb")
        #expect(found.status == .tentative && found.visibility == .onlyOwner && !found.isBusy && found.meetingLink != nil)
        #expect(found.attachmentNames.items.map(\.text.untrustedValue) == ["plan.pdf"] && found.organizer == .other(Person(name: "Kim, K", address: "kim@example.com")))
        #expect(found.guests.items.map(\.isOwner) == [true, false, false] && found.guests.items.map(\.answer) == [.accepted, .none, .none])
        #expect(found.guests.items.map(\.person.address) == [EmailAddress("alex@example.org"), robin, nil] && found.guests.items.map(\.isRoom) == [false, false, true])
    }

    @Test func whoseEventItIs() throws {
        let start = "DTSTART:20270602T090000Z\n"
        #expect(try event(start + "SUMMARY:x").organizer == .owner)
        #expect(try event(start + "ORGANIZER:mailto:alex@example.com").organizer == .owner)
        // The name proves nothing, and guests without an organizer are strange.
        #expect(try event(start + "ORGANIZER;CN=alex@example.com:mailto:eve@example.com").organizer != .owner)
        #expect(try event(start + "ATTENDEE:mailto:kim@example.com").organizer == .unknown)
        // Where others write, one of them may have made it, whatever it says.
        let shared = ICalendarReader(calendar: home, owners: [alex], zone: berlin, othersWrite: true)
        for more in ["SUMMARY:x", "ORGANIZER:mailto:alex@example.com", "ORGANIZER:mailto:kim@example.com"] {
            #expect(try shared.events(in: object(start + more), id: id, version: version).first?.organizer == .unknown)
        }
        #expect(try event(start + "ORGANIZER:urn:uuid:3").organizer == .other(Person(name: nil, address: nil)))
    }

    @Test func lengths() throws {
        func days(_ lines: String) throws -> String {
            guard case .allDay(let start, let end) = try event(lines).time.kind else { return "" }
            return "\(start) \(end)"
        }
        #expect(try days("DTSTART;VALUE=DATE:20270602") == "2027-06-02 2027-06-03" && days("DTSTART;VALUE=DATE:20270602\nDTEND;VALUE=DATE:20270602") == "2027-06-02 2027-06-03")
        #expect(try days("DTSTART;VALUE=DATE:20270602\nDURATION:P1W") == "2027-06-02 2027-06-09")
        func seconds(_ duration: String) throws -> Int { try event("DTSTART;TZID=Europe/Berlin:20270327T120000\nDURATION:\(duration)").time.span(daysIn: .utc).length }
        #expect(try event("DTSTART:20270602T090000Z").time.span(daysIn: .utc).length == 0)
        // A day on the clock is an hour shorter when summer time begins.
        #expect(try seconds("P1D") == 23 * 3600 && seconds("PT24H") == 24 * 3600 && seconds("P1DT1H1M1S") == 24 * 3600 + 61)
        for wrong in ["", "P", "-PT1H", "PT", "P1H", "PT1D", "PT1M1H", "1D", "P99999999D", "P1"] { #expect(problem { try seconds(wrong) } == .malformed, "\(wrong)") }
        // A time without a zone is on the owner's clock.
        #expect(try event("DTSTART:20270602T090000").time.span(daysIn: .utc).start == time(2, 9).span(daysIn: .utc).start)
    }

    @Test func brokenEvents() throws {
        for lines in [
            "SUMMARY:x", "DTSTART:tomorrow", "DTSTART:20270231T000000Z", "DTSTART:20270602T090000Z\nDTEND:20270602T080000Z", "DTSTART:20270602T090000Z\nDTEND;VALUE=DATE:20270603",
            "DTSTART:20270602T090000Z\nDTSTART:20270603T090000Z", "DTSTART:20270602T090000Z\nDTEND:20270602T100000Z\nDURATION:PT1H", "DTSTART;TZID=Nowhere:20270602T090000",
            "DTSTART:20270602T090000Z\nSUMMARY:a\nSUMMARY:b", "DTSTART:20270602T090000Z\nUID:2",
        ] {
            #expect(problem { try event(lines) } == .malformed, "\(lines)")
        }
        let start = "DTSTART:20270602T090000Z"
        #expect(problem { try events(object(start, start)) } == .malformed)
        #expect(problem { try events(object(start + "\nRRULE:FREQ=DAILY", start + "\nRECURRENCE-ID:20270603T090000Z", start + "\nRECURRENCE-ID:20270603T090000Z")) } == .malformed)
        #expect(try events(ICalendar(Array("BEGIN:VCALENDAR\nBEGIN:VTODO\nUID:1\nEND:VTODO\nEND:VCALENDAR".utf8))).isEmpty)
    }

    @Test func aSeries() throws {
        let found = try events(object(
            "DTSTART;TZID=Europe/Berlin:20270601T090000\nDTEND;TZID=Europe/Berlin:20270601T100000\nRRULE:FREQ=DAILY;COUNT=5\nEXDATE;TZID=Europe/Berlin:20270603T090000\nRDATE:20270610T070000Z",
            "DTSTART;TZID=Europe/Berlin:20270602T110000\nRECURRENCE-ID;TZID=Europe/Berlin:20270602T090000", "DTSTART:20270604T070000Z\nSTATUS:CANCELLED\nRECURRENCE-ID:20270604T070000Z"))
        guard case .series(let repeats)? = found.first?.repetition else { Issue.record("\(found)"); return }
        #expect(repeats.removed == [key(3, 9)] && repeats.added == [key(10, 9)])
        #expect(found.dropFirst().map(\.repetition) == [.changedDate(of: id, key(2, 9)), .changedDate(of: id, key(4, 9))] && found.last?.status == .cancelled)
        #expect(found[1].id.value == "a.ics#20270602T070000Z")
        let parts = try #require(ICalendarReader.parts(of: found[1].id)), whole = try #require(ICalendarReader.parts(of: id))
        #expect(parts.series == id && parts.key == key(2, 9) && whole.series == id && whole.key == nil && ICalendarReader.parts(of: EventID("a#b")!) == nil)
        // Invited to one date only.
        #expect(try events(object("DTSTART:20270602T090000Z\nRECURRENCE-ID:20270602T070000Z")).map(\.repetition) == [.changedDate(of: id, key(2, 9))])
    }

    /// What can't be worked out is said, so that nobody takes the time for free.
    @Test func whatIsNotSupported() throws {
        for lines in ["RRULE:FREQ=HOURLY", "RRULE:FREQ=DAILY\nEXRULE:FREQ=WEEKLY", "RDATE;VALUE=PERIOD:20270603T090000Z/PT1H", "RRULE:FREQ=DAILY\nRRULE:FREQ=WEEKLY", "EXDATE;TZID=Nowhere:20270603T090000"] {
            guard case .unreadable = try event("DTSTART:20270602T090000Z\n" + lines).repetition else { Issue.record("\(lines)"); continue }
        }
        let further = try events(object("DTSTART:20270602T090000Z\nRRULE:FREQ=DAILY", "DTSTART:20270604T100000Z\nRECURRENCE-ID;RANGE=THISANDFUTURE:20270604T090000Z"))
        guard case .unreadable = further.first?.repetition else { Issue.record("\(further)"); return }
    }

    // MARK: Zones

    @Test func namesOfZones() throws {
        for (name, expected) in [
            ("W. Europe Standard Time", "Europe/Berlin"), ("/mozilla.org/20070129_1/Europe/Berlin", "Europe/Berlin"), ("/x.org/America/Indiana/Indianapolis", "America/Indiana/Indianapolis"),
            ("UTC", "UTC"), ("GMT", "UTC"),
        ] { #expect(ICalendarZones.known(name)?.name == expected) }
        #expect(ICalendarZones.known("Nowhere") == nil && ICalendarZones.known("/") == nil && ICalendarZones.known("a/b/c") == nil)
    }

    private let described = """
        BEGIN:VTIMEZONE
        TZID:Office
        BEGIN:DAYLIGHT
        DTSTART:19810329T020000
        RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=-1SU
        TZOFFSETFROM:+0100
        TZOFFSETTO:+0200
        END:DAYLIGHT
        BEGIN:STANDARD
        DTSTART:19961027T030000
        RRULE:FREQ=YEARLY;BYMONTH=10;BYDAY=-1SU
        TZOFFSETFROM:+0200
        TZOFFSETTO:+0100
        END:STANDARD
        END:VTIMEZONE

        """

    @Test func zonesDescribedInTheObject() throws {
        for (time, utc) in [("20270602T090000", "20270602T070000Z"), ("20270102T090000", "20270102T080000Z"), ("20271231T090000", "20271231T080000Z")] {
            let found = try event("DTSTART;TZID=Office:\(time)", zones: described)
            #expect("\(OccurrenceKey(found.time))" == utc)
        }
        // The moment is right, but the next ones can't be worked out without the zone.
        #expect(try event("DTSTART;TZID=Office:20270602T090000\nRRULE:FREQ=DAILY", zones: described).repetition == .unreadable(.unsupported))
        let place = described.replacing("TZID:Office", with: "TZID:Office\nX-LIC-LOCATION:Europe/Berlin")
        guard case .series = try event("DTSTART;TZID=Office:20270602T090000\nRRULE:FREQ=DAILY", zones: place).repetition else { Issue.record("No series"); return }
        #expect(problem { try event("DTSTART;TZID=Office:20270602T090000", zones: "BEGIN:VTIMEZONE\nTZID:Office\nEND:VTIMEZONE\n") } == .malformed)
    }

    /// The rules that are written for a zone give the same offsets as the system does.
    @Test(arguments: [
        "Europe/Berlin", "America/New_York", "Asia/Tokyo", "Asia/Kolkata", "Australia/Sydney", "Australia/Lord_Howe", "America/Sao_Paulo", "Africa/Casablanca", "Asia/Jerusalem",
        "Pacific/Chatham", "Europe/Dublin", "America/Santiago", "Etc/GMT+5",
    ])
    func rulesOfZones(name: String) throws {
        let zone = try #require(Zone(name)), component = ICalendarZones.component(for: zone, from: 2027)
        #expect(component.components.count <= 30)
        for day in stride(from: 0, to: 11 * 365, by: 3) {
            let date = try #require(CivilDate(year: 2026, month: 1, day: 5)?.adding(days: day))
            for hour in [0, 12] {
                let time = CivilTime(date: date, hour: hour, minute: 30)!
                #expect(try ICalendarZones(component).instant(of: time, in: component) == ZonedTime(time, in: zone).instant, "\(name) \(time)")
            }
        }
    }

    // MARK: Changing

    private let full = """
        DTSTART;TZID=Europe/Berlin:20270602T090000
        DTEND;TZID=Europe/Berlin:20270602T100000
        SEQUENCE:3
        SUMMARY;LANGUAGE=en:Old
        LOCATION:Here
        X-UNKNOWN;A="b:c":d\\,e
        ORGANIZER:mailto:alex@example.com
        ATTENDEE;PARTSTAT=ACCEPTED:mailto:alex@example.com
        ATTENDEE;CN="Kim;K";PARTSTAT=ACCEPTED;X-Z=1:mailto:kim@example.com
        BEGIN:VALARM
        TRIGGER:-PT15M
        END:VALARM
        """

    private func changed(_ object: ICalendar, _ key: OccurrenceKey? = nil, _ body: (EventContent) throws -> EventContent) throws -> ICalendar {
        let event = try #require(try events(object).first { event in
            guard let key else { return event.id == id }
            return event.repetition == .changedDate(of: id, key)
        } ?? events(object).first)
        var old = try content(event), changed = object
        if let key, event.id == id { old = try EventContent(time: #require(event.time.starting(at: key)), title: old.title, place: old.place, notes: old.notes, guests: old.guests, visibility: old.visibility, isBusy: old.isBusy) }
        try changed.replace(key, old, with: body(old), owner: alex, reader: reader, at: now)
        return changed
    }

    /// Only what is different changes, and reading it again gives what was asked for.
    @Test func onlyWhatIsDifferent() throws {
        let object = try object(full), new = try changed(object) { try EventContent(time: $0.time, title: "New, \"title\"", place: $0.place, guests: $0.guests) }
        let before = text(object).split(separator: "\n"), after = text(new).split(separator: "\n")
        // The rules of the zone were missing.
        let rules = try #require(after.firstIndex(of: "END:VTIMEZONE")), event = after[(rules + 1)...]
        #expect(Set(event).subtracting(before) == ["DTSTAMP:20270602T013320Z", "SEQUENCE:4", "SUMMARY:New\\, \"title\"", "LAST-MODIFIED:20270602T013320Z"])
        #expect(Set(before).subtracting(after) == ["DTSTAMP:20270101T000000Z", "SEQUENCE:3", "SUMMARY;LANGUAGE=en:Old"])
        #expect(after.contains(#"X-UNKNOWN;A="b:c":d\,e"#) && after.contains("TRIGGER:-PT15M") && after.contains(#"ATTENDEE;CN="Kim;K";PARTSTAT=ACCEPTED;X-Z=1:mailto:kim@example.com"#))
        #expect(try events(new).first?.title?.text.untrustedValue == "New, \"title\"")
    }

    @Test func everythingDifferent() throws {
        let day = CivilDate(year: 2027, month: 6, day: 8)!
        let wanted = try [
            EventContent(time: time(3, 14, zone: newYork), repeats: Repeats(rule: RecurrenceRule("FREQ=WEEKLY;COUNT=4"), removed: [OccurrenceKey(time(10, 14, zone: newYork))]), title: "", place: "a;b", notes: "x\r\ny\\n",
                         guests: [.init(address: robin), .init(address: kim, isOptional: true)], visibility: .onlyOwner, isBusy: false),
            EventContent(time: .allDay(start: day, end: day.adding(days: 2)!)!, title: "Trip", visibility: .everyone),
            EventContent(time: time(3, 14, zone: .utc), title: "UTC", guests: [.init(address: kim)]),
        ]
        for new in wanted {
            let object = try changed(try object(full)) { _ in new }, read = try content(try #require(try events(object).first))
            #expect(read.time == new.time && read.repeats == new.repeats && read.title == new.title && read.place == new.place && read.visibility == new.visibility)
            #expect(read.notes == new.notes.replacing("\r\n", with: "\n") && read.isBusy == new.isBusy && read.guests == new.guests)
            #expect(try ICalendar(object.bytes) == object)
            // A new event with the same content is the same.
            let added = try ICalendar(adding: new, uid: "new", owner: alex, at: now), again = try content(try #require(try events(added).first))
            #expect(again == read)
        }
        // Guests that stay keep what is known about them.
        let optional = try changed(try object(full)) { try EventContent(time: $0.time, title: $0.title, guests: [.init(address: kim, isOptional: true)]) }
        #expect(text(optional).contains(#"ATTENDEE;CN="Kim;K";PARTSTAT=ACCEPTED;X-Z=1;ROLE=OPT-PARTICIPANT:mailto:kim@example.com"#))
        #expect(problem { try changed(try object(full)) { try EventContent(time: $0.time, title: "a\u{0}b") } } == .unsupported)
    }

    @Test func zonesComeWithTheirRules() throws {
        let new = try changed(try object(full)) { try EventContent(time: time(3, 14, zone: newYork), title: $0.title, guests: $0.guests) }
        #expect(text(new).contains("BEGIN:VTIMEZONE\nTZID:America/New_York\nBEGIN:DAYLIGHT\nDTSTART:20260308T020000\nTZOFFSETFROM:-0500\nTZOFFSETTO:-0400\nRRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU\nEND:DAYLIGHT\n"))
        #expect(new.root.components.count { $0.name == "VTIMEZONE" } == 1)
        // A time that comes twice.
        let night = ZonedTime(CivilTime(date: CivilDate(year: 2027, month: 10, day: 31)!, hour: 2, minute: 30)!, in: berlin, isSecond: true)
        let twice = try changed(try object(full)) { try EventContent(time: .timed(start: night, end: night)!, title: $0.title, guests: $0.guests) }
        #expect(try events(twice).first?.time.span(daysIn: .utc).start == night.instant)
    }

    private var series: ICalendar {
        get throws {
            try object(
                "DTSTART;TZID=W. Europe Standard Time:20270601T090000\nDURATION:PT1H\nRRULE:FREQ=DAILY;COUNT=5\nSUMMARY:Gym\nX-KEEP:1",
                "DTSTART;TZID=Europe/Berlin:20270602T110000\nRECURRENCE-ID;TZID=Europe/Berlin:20270602T090000\nSUMMARY:Later")
        }
    }

    @Test func oneDateOfASeries() throws {
        let third = try changed(try series, key(3, 9)) { try EventContent(time: time(3, 15), title: $0.title) }
        #expect(try events(third).map(\.repetition).suffix(2) == [.changedDate(of: id, key(2, 9)), .changedDate(of: id, key(3, 9))])
        #expect(try events(third).last?.time == time(3, 15) && text(third).contains("RECURRENCE-ID;TZID=W. Europe Standard Time:20270603T090000"))
        #expect(text(third).split(separator: "\n").count { $0 == "X-KEEP:1" } == 2)
        // One that is there already.
        let second = try changed(try series, key(2, 9)) { try EventContent(time: $0.time, title: "Run") }
        #expect(try events(second).map { $0.title?.text.untrustedValue } == ["Gym", "Run"])

        var removed = try series
        try removed.remove(key(2, 9), reader: reader, at: now)
        guard case .series(let repeats)? = try events(removed).first?.repetition else { Issue.record("No series"); return }
        #expect(repeats.removed == [key(2, 9)] && text(removed).contains("EXDATE;TZID=W. Europe Standard Time:20270602T090000"))
        #expect(try events(removed).count == 1)
    }

    /// Dates that the series doesn't have any more go too. Others stay.
    @Test func allDates() throws {
        let named = try changed(try series) { try EventContent(time: $0.time, repeats: $0.repeats, title: "New") }
        #expect(try events(named).map { $0.title?.text.untrustedValue } == ["New", "Later"])
        let moved = try changed(try series) { try EventContent(time: time(1, 10), repeats: $0.repeats, title: $0.title) }
        #expect(try events(moved).count == 1)
        let shorter = try changed(try series) { try EventContent(time: $0.time, repeats: Repeats(rule: RecurrenceRule("FREQ=DAILY;COUNT=2")), title: $0.title) }
        #expect(try events(shorter).count == 2)
        let once = try changed(try series) { try EventContent(time: $0.time, title: $0.title) }
        #expect(try events(once).map(\.repetition) == [.none])
    }

    @Test func answering() throws {
        let invitation = try object("""
            DTSTART;TZID=Europe/Berlin:20270601T090000
            RRULE:FREQ=DAILY;COUNT=5
            SEQUENCE:2
            ORGANIZER:mailto:kim@example.com
            ATTENDEE;CN="Alex: PARTSTAT=x;PARTSTAT=y";partstat=NEEDS-ACTION;RSVP=TRUE:mailto:alex@example.com
            ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:robin@example.com
            """)
        var all = invitation
        try all.answer(nil, .accepted, time: time(1, 9, 0), reader: reader, at: now)
        let before = text(invitation).split(separator: "\n"), after = text(all).split(separator: "\n")
        #expect(Set(after).subtracting(before) == [#"ATTENDEE;CN="Alex: PARTSTAT=x;PARTSTAT=y";PARTSTAT=ACCEPTED;RSVP=TRUE:mailto:alex@example.com"#, "DTSTAMP:20270602T013320Z"])
        var one = invitation
        try one.answer(key(2, 9), .declined, time: time(2, 9, 0), reader: reader, at: now)
        #expect(try events(one).map { $0.guests.items.first?.answer } == [Guest.Answer.none, .declined])
        var own = try object(full.replacing("ATTENDEE;PARTSTAT=ACCEPTED:mailto:alex@example.com\n", with: ""))
        #expect(problem { try own.answer(nil, .accepted, time: time(2, 9), reader: reader, at: now) } == .unsupported)
    }

    /// Bytes from anywhere never crash it, and what it reads it writes again with the same meaning.
    @Test func brokenBytes() throws {
        let original = try object(full).bytes
        var random = SystemRandomNumberGenerator(), readable = 0
        for _ in 0..<3000 {
            var bytes = original
            for _ in 0..<Int.random(in: 1...4, using: &random) {
                let index = Int.random(in: 0..<bytes.count, using: &random)
                switch Int.random(in: 0..<3, using: &random) {
                case 0: bytes[index] = [0x3A, 0x3B, 0x22, 0x3D, 0x0A, 0x5C, 0x30, 0x54, 0xFF].randomElement(using: &random)!
                case 1: bytes.remove(at: index)
                default: bytes.insert(contentsOf: bytes[index..<min(bytes.count, index + 30)], at: index)
                }
            }
            guard let object = try? ICalendar(bytes) else { continue }
            #expect(try ICalendar(object.bytes) == object)
            readable += (try? events(object)) == nil ? 0 : 1
        }
        #expect(readable > 100)
    }
}
