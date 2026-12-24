import CalendarCore
import HTTPCore
import JSON
import Testing

@testable import GoogleCalendar

private let berlin = Zone("Europe/Berlin")!

private func json(_ text: String) throws(SourceError) -> JSONValue { try GoogleJSON.read(ByteBuffer(bytes: text.utf8)) }

/// An event like Google's, with some members replaced or added. `nil` takes one out.
private func made(_ changes: KeyValuePairs<String, String?> = [:], in calendar: String = "alex@example.com") throws -> Event? {
    var members: [(String, String)] = [
        ("kind", #""calendar#event""#), ("id", #""abc123""#), ("etag", #""\"3181161784712000\"""#), ("status", #""confirmed""#),
        ("htmlLink", #""https://calendar.example.com/x""#), ("summary", #""Lunch""#), ("creator", #"{"email":"alex@example.com","self":true}"#),
        ("organizer", #"{"email":"alex@example.com","self":true}"#), ("start", #"{"dateTime":"2027-06-02T12:00:00+02:00","timeZone":"Europe/Berlin"}"#),
        ("end", #"{"dateTime":"2027-06-02T13:00:00+02:00","timeZone":"Europe/Berlin"}"#), ("reminders", #"{"useDefault":true}"#),
    ]
    for (key, value) in changes {
        members.removeAll { $0.0 == key }
        if let value { members.append((key, value)) }
    }
    let text = "{" + members.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}"
    let reader = GoogleEventReader(calendar: CalendarID(calendar)!, zone: berlin, owner: EmailAddress("alex@example.com"))
    return try reader.event(json(text))
}

@Suite struct GoogleEventTests {
    @Test func aPlainEvent() throws {
        let event = try #require(try made())
        #expect(event.id.value == "abc123" && event.version.value == "\"3181161784712000\"" && event.organizer == .owner)
        #expect(event.title?.text.untrustedValue == "Lunch" && event.isBusy && event.status == .confirmed && event.visibility == .standard)
        #expect(event.repetition == .none && !event.involvesOthers && !event.isCut)
        guard case .timed(let start, let end) = event.time.kind else { return #expect(Bool(false)) }
        #expect(start.civil.description == "2027-06-02T12:00:00" && start.zone == berlin && end.instant.secondsSince1970 - start.instant.secondsSince1970 == 3600)
    }

    @Test func wholeDays() throws {
        let event = try #require(try made(["start": #"{"date":"2027-06-02"}"#, "end": #"{"date":"2027-06-04"}"#]))
        #expect(event.time == .allDay(start: CivilDate(year: 2027, month: 6, day: 2)!, end: CivilDate(year: 2027, month: 6, day: 4)!))
    }

    @Test func zones() throws {
        func start(_ text: String) throws -> ZonedTime? {
            guard case .timed(let start, _)? = try made(["start": text, "end": #"{"dateTime":"2027-06-03T13:00:00Z"}"#])?.time.kind else { return nil }
            return start
        }
        let expected = ZonedTime(Instant(secondsSince1970: 1_811_930_400), in: berlin)
        #expect(try start(#"{"dateTime":"2027-06-02T10:00:00.000Z"}"#) == expected)
        #expect(try start(#"{"dateTime":"2027-06-02T10:00:00Z","timeZone":"Nowhere/None"}"#) == expected)
        #expect(try start(#"{"dateTime":"2027-06-02T12:00:00","timeZone":"Europe/Berlin"}"#) == expected)
        #expect(try start(#"{"dateTime":"2027-06-02T10:00:00Z","timeZone":"Asia/Tokyo"}"#)?.civil.hour == 19)
    }

    @Test func repeats() throws {
        let weekly = try #require(try made(["recurrence": #"["EXDATE;TZID=Europe/Berlin:20270609T120000","RRULE:FREQ=WEEKLY;COUNT=3"]"#]))
        let range = TimeSpan(from: Instant(secondsSince1970: 1_811_000_000), to: Instant(secondsSince1970: 1_820_000_000))!
        #expect(Expansion([weekly], in: range, daysIn: berlin, limit: 10).dates.count == 2)
        #expect(try made(["recurrence": #"["RRULE:FREQ=SECONDLY"]"#])?.repetition == .unreadable(.unsupported))
        #expect(try made(["recurrence": #"["EXRULE:FREQ=WEEKLY"]"#])?.repetition == .unreadable(.unsupported))
        #expect(try made(["recurrence": "[]"])?.repetition == Event.Repetition.none)
        // The dates of a series depend on the zone.
        let elsewhere = try made(["recurrence": #"["RRULE:FREQ=WEEKLY"]"#, "start": #"{"dateTime":"2027-06-02T12:00:00+02:00","timeZone":"Custom"}"#])
        #expect(elsewhere?.repetition == .unreadable(.unsupported))
    }

    @Test func changedAndCancelledDates() throws {
        let changes: KeyValuePairs<String, String?> = [
            "recurringEventId": #""series""#, "originalStartTime": #"{"dateTime":"2027-06-01T12:00:00+02:00","timeZone":"Europe/Berlin"}"#,
        ]
        let key = OccurrenceKey.instant(Instant(secondsSince1970: 1_811_844_000))
        #expect(try made(changes)?.repetition == .changedDate(of: EventID("series")!, key))
        // Google promises no other fields.
        let reader = GoogleEventReader(calendar: CalendarID("c")!, zone: berlin, owner: nil)
        let cancelled = try #require(try reader.event(json(
            #"{"id":"series_1","status":"cancelled","recurringEventId":"series","originalStartTime":{"dateTime":"2027-06-01T10:00:00Z"}}"#)))
        #expect(cancelled.status == .cancelled && cancelled.repetition == .changedDate(of: EventID("series")!, key))
        let day = try #require(try reader.event(json(
            #"{"id":"series_1","status":"cancelled","recurringEventId":"series","originalStartTime":{"date":"2027-06-01"}}"#)))
        #expect(day.repetition == .changedDate(of: EventID("series")!, .date(CivilDate(year: 2027, month: 6, day: 1)!)))
        #expect(try reader.event(json(#"{"id":"gone","status":"cancelled"}"#)) == nil)
    }

    @Test func unknownValuesAreTakenStrictly() throws {
        #expect(try made(["visibility": #""secret""#])?.visibility == .onlyOwner)
        #expect(try made(["visibility": #""confidential""#])?.visibility == .onlyOwner)
        #expect(try made(["visibility": "null"])?.visibility == .onlyOwner)
        #expect(try made(["visibility": #""public""#])?.visibility == .everyone)
        #expect(try made(["transparency": #""glass""#])?.isBusy == true)
        #expect(try made(["transparency": #""transparent""#])?.isBusy == false)
        #expect(try made(["status": #""maybe""#])?.status == .confirmed)
        #expect(try made(["organizer": nil])?.organizer == .unknown)
        #expect(try made(["creator": nil])?.organizer == .unknown)
        #expect(try made(["attendeesOmitted": "true"])?.involvesOthers == true)
    }

    @Test func whoMadeIt() throws {
        let robin = #"{"email":"robin@example.com","displayName":"Alex Example"}"#
        let other = Organizer.other(Person(name: "Alex Example", address: "robin@example.com"))
        #expect(try made(["organizer": robin])?.organizer == other)
        // Robin added it to a calendar that Alex shares.
        #expect(try made(["creator": robin])?.organizer == other)
        // In a second calendar, the owner isn't "self" as creator.
        #expect(try made(["creator": #"{"email":"Alex@example.com"}"#])?.organizer == .owner)
        // The address of an organizer can be forged in an invitation, so only "self" counts there.
        let forged = try made(["organizer": #"{"email":"alex@example.com"}"#])?.organizer
        #expect(forged != .owner)
    }

    /// There, "self" is that person, not the owner.
    @Test func inACalendarThatSomebodyElseShares() throws {
        let robin = #"{"email":"robin@example.com","self":true}"#, alex = #"{"email":"alex@example.com"}"#
        func event(_ answer: String) throws -> Event {
            let guests = #"[{"email":"robin@example.com","self":true,"responseStatus":"\#(answer)"},{"email":"alex@example.com"}]"#
            return try #require(try made(["organizer": robin, "creator": robin, "attendees": guests], in: "robin@example.com"))
        }
        let theirs = try event("accepted")
        #expect(theirs.organizer == .other(Person(name: nil, address: "robin@example.com")))
        #expect(!theirs.guests.items.contains(where: \.isOwner) && theirs.involvesOthers && theirs.isBusy)
        // In Robin's calendar, that time is free.
        let declined = try event("declined")
        #expect(!declined.isBusy)
        // Alex added it for Robin.
        #expect(try made(["organizer": robin, "creator": alex], in: "robin@example.com")?.organizer == .owner)
        // Without a known login, nothing is the owner's.
        let unknown = GoogleEventReader(calendar: CalendarID("alex@example.com")!, zone: berlin, owner: nil)
        #expect(!unknown.isMain)
    }

    @Test func guests() throws {
        let event = try #require(try made(["attendees": #"""
            [{"email":"alex@example.com","self":true,"responseStatus":"declined"},
             {"email":"sam@example.com","displayName":"Sam","optional":true,"responseStatus":"accepted"},
             {"email":"room@example.com","resource":true,"responseStatus":"new"},{"displayName":"No address"}]
            """#]))
        #expect(event.guests.items.map(\.answer) == [.declined, .accepted, .none, .none])
        #expect(event.guests.items.map(\.isOwner) == [true, false, false, false] && event.guests.items[1].isOptional && event.guests.items[2].isRoom)
        #expect(event.involvesOthers && !event.isBusy)
        let many = "[" + Array(repeating: #"{"email":"sam@example.com"}"#, count: 501).joined(separator: ",") + "]"
        #expect(try made(["attendees": many])?.guests.isCut == true)
    }

    @Test func linksAndAttachments() throws {
        let conference = #"{"entryPoints":[{"entryPointType":"phone","uri":"tel:+1"},{"entryPointType":"video","uri":"https://meet.example.com/a"}]}"#
        let event = try #require(try made(["conferenceData": conference, "attachments": #"[{"title":"Plan","fileUrl":"https://example.com/f"},{}]"#]))
        #expect(event.meetingLink?.text.untrustedValue == "https://meet.example.com/a")
        #expect(event.attachmentNames.items.map(\.text.untrustedValue) == ["Plan", ""])
    }

    @Test(arguments: [
        ("id", nil), ("id", "7"), ("etag", nil), ("start", nil), ("end", nil), ("start", #"{"date":"2027-06-02"}"#), ("start", #"{"dateTime":"noon"}"#),
        ("start", #"{"dateTime":"2027-06-02T12:00:00"}"#), ("end", #"{"dateTime":"2027-06-02T11:00:00+02:00"}"#), ("recurrence", "7"), ("recurrence", "[7]"),
        ("attendees", "{}"), ("recurringEventId", #""series""#),
    ] as [(String, String?)])
    func damagedEventsAreRefused(key: String, value: String?) throws {
        #expect(throws: SourceError.unreadable) { _ = try made([key: value]) }
    }

    @Test func answersWithinLimits() throws {
        #expect(throws: SourceError.unreadable) { try json(String(repeating: #"{"a":"#, count: 13) + "1" + String(repeating: "}", count: 13)) }
        for text in ["", "[]", "{", "null", #"{"a":1,"a":2}"#, "<html>"] { #expect(throws: SourceError.unreadable) { try json(text) } }
        #expect(throws: SourceError.unreadable) { try json(#"{"a":""# + String(repeating: "x", count: 8 * 1024 * 1024) + #""}"#) }
    }
}

@Suite struct GoogleListTests {
    @Test func pages() throws {
        let page = try GooglePage(json(#"{"items":[{"id":"a","accessRole":"owner"},{"id":"b","deleted":true},{"id":"c","accessRole":"reader"}],"nextPageToken":"n"}"#)) {
            value throws(SourceError) in try CalendarEntry(google: value)
        }
        #expect(page.items.map(\.id.value) == ["a", "c"] && page.items.map(\.isWritable) == [true, false] && page.items.allSatisfy(\.isShared))
        #expect(page.nextPage == "n" && page.syncToken == nil)
        let empty = try GooglePage(json(#"{"nextSyncToken":"s"}"#)) { value throws(SourceError) in try CalendarEntry(google: value) }
        #expect(empty.items.isEmpty && empty.syncToken == "s")
        #expect(throws: SourceError.unreadable) {
            try GooglePage(json(#"{"items":{}}"#)) { value throws(SourceError) in try CalendarEntry(google: value) }
        }
    }

    @Test func busyTimes() throws {
        let a = CalendarID("a@example.com")!, b = CalendarID("b")!
        let good = #"{"calendars":{"a@example.com":{"busy":[{"start":"2027-06-02T10:00:00Z","end":"2027-06-02T12:00:00+01:00"}]},"b":{"busy":[]}}}"#
        #expect(try GoogleFreeBusy.spans(json(good), of: [a, b]).map { $0.end.secondsSince1970 - $0.start.secondsSince1970 } == [3600])
        // Silence never means free.
        for (text, error) in [
            (#"{"calendars":{"b":{"busy":[]}}}"#, SourceError.unreadable), (#"{"calendars":{"a@example.com":{}}}"#, .unreadable), ("{}", .unreadable),
            (#"{"calendars":{"a@example.com":{"errors":[{"domain":"global","reason":"notFound"}],"busy":[]}}}"#, .refused),
            (#"{"calendars":{"a@example.com":{"errors":[{"reason":"internalError"}],"busy":[]}}}"#, .unavailable),
            (#"{"calendars":{"a@example.com":{"busy":[{"start":"2027-06-02T10:00:00Z"}]}}}"#, .unreadable),
        ] {
            #expect(throws: error) { try GoogleFreeBusy.spans(json(text), of: [a]) }
        }
    }
}
