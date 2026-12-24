import CalendarCore
import GoogleCalendar
import HTTPCore
import PhotonCalendar

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

struct Hello: HTTPHandler {
    func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        HTTPResponse(body: .bytes(ByteBuffer("hello")))
    }
}

/// Benchmarks. They print Markdown, for docs/benchmarks/.
@main
struct CalendarBench {
    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        #if DEBUG
        print("**This is a debug build, so the numbers mean nothing.** Use `swift run -c release CalendarBench`.\n")
        #endif
        print("Machine: \(System.description). Load average before: \(System.load.map { decimal($0) }.joined(separator: ", ")).")
        try await otherPaths()
        try await repeats()
        try await answers()
    }

    /// What PhotonCalendar costs for a request that isn't its own, without a network.
    static func otherPaths() async throws {
        print("\n### A request for another path, handled in memory\n")
        printMeasureHeader()
        let calendar = try PhotonCalendar()
        for path in ["/", "/index.html", "/calendars"] {
            let storage = HTTPRequestStorage(bufferCapacity: 256, fieldCapacity: 4)
            storage.buffer.append(contentsOf: Array(path.utf8))
            let view = ByteView(offset: 0, length: storage.buffer.writerIndex)
            let request = HTTPRequest(method: .get, path: view, headers: storage.fieldsView)
            let context = RequestContext()
            try await measure("`\(path)`, handler alone") { blackHole(try await Hello().handle(request, context: context)) }
            try await measure("`\(path)`, with PhotonCalendar before it") {
                blackHole(try await calendar.handle(request, context: context, next: Hello()))
            }
        }
    }

    static func repeats() async throws {
        print("\n### Working out the dates of repeating events\n")
        printMeasureHeader()
        guard let zone = Zone("Europe/Berlin"), let day = CivilDate(year: 2020, month: 1, day: 2), let from = CivilTime(date: day, hour: 9, minute: 30),
              let to = CivilTime(date: day, hour: 10, minute: 0), let time = EventTime.timed(start: ZonedTime(from, in: zone), end: ZonedTime(to, in: zone))
        else { return }
        // Seven years after they began.
        let start = ZonedTime(from, in: zone).instant.secondsSince1970 + 7 * 365 * 86_400
        for (name, rule, days) in [
            ("Every working day, for a week", "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR", 7), ("Every working day, for a year", "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR", 365),
            ("The last Friday of each month, for a year", "FREQ=MONTHLY;BYDAY=-1FR", 365), ("Every day, 3000 times, for a week", "FREQ=DAILY;COUNT=3000", 7),
        ] {
            let series = Series(time: time, repeats: try Repeats(lines: ["RRULE:\(rule)"], for: time))
            guard let range = TimeSpan(from: Instant(secondsSince1970: start), to: Instant(secondsSince1970: start + days * 86_400)) else { return }
            try await measure(name) { blackHole(try series.occurrences(in: range, daysIn: zone, limit: 1000)) }
        }
    }

    static func answers() async throws {
        print("\n### Reading what a provider answers\n")
        printMeasureHeader()
        guard let calendar = CalendarID("alex@example.com"), let owner = EmailAddress("alex@example.com") else { return }
        let person = #"{"email":"alex@example.com","self":true}"#
        let reader = GoogleEventReader(calendar: calendar, zone: .utc, owner: owner)
        for count in [10, 250] {
            let events = (0..<count).map { number in
                """
                {"kind":"calendar#event","id":"event\(number)","etag":"\\"1\\"","status":"confirmed","summary":"Meeting \(number)","description":"Please read the draft before.",
                 "location":"Room 3","creator":\(person),"organizer":\(person),"start":{"dateTime":"2027-06-02T14:00:00+02:00","timeZone":"Europe/Berlin"},
                 "end":{"dateTime":"2027-06-02T15:00:00+02:00","timeZone":"Europe/Berlin"},
                 "attendees":[{"email":"alex@example.com","self":true,"responseStatus":"accepted"},{"email":"robin@example.com","displayName":"Robin Example","responseStatus":"needsAction"}]}
                """
            }
            let body = ByteBuffer(bytes: #"{"items":[\#(events.joined(separator: ","))]}"#.utf8)
            try await measure("Google, \(count) events", bytes: body.readableBytes) { blackHole(try reader.events(in: body)) }
        }
        let file = Array(["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Example//EN", "BEGIN:VEVENT", "UID:event1@example.com", "DTSTAMP:20270601T000000Z",
            "DTSTART;TZID=Europe/Berlin:20270602T140000", "DTEND;TZID=Europe/Berlin:20270602T150000", "SUMMARY:Meeting", "DESCRIPTION:Please read the draft before.",
            "RRULE:FREQ=WEEKLY", "ORGANIZER:mailto:alex@example.com", "ATTENDEE;PARTSTAT=ACCEPTED:mailto:alex@example.com",
            "ATTENDEE;CN=Robin Example;PARTSTAT=NEEDS-ACTION:mailto:robin@example.com", "END:VEVENT", "END:VCALENDAR", ""].joined(separator: "\r\n").utf8)
        guard let id = EventID("event1"), let version = EventVersion("1") else { return }
        let objects = ICalendarReader(calendar: calendar, owners: [owner], zone: .utc)
        try await measure("CalDAV, one event as iCalendar", bytes: file.count) { blackHole(try objects.events(in: try ICalendar(file), id: id, version: version)) }
    }
}
