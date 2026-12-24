import CalendarCore
import Testing

@testable import AuditLog

@Suite struct AuditLineTests {
    private let time = Instant(secondsSince1970: 1_798_072_080)

    private func line(_ record: AuditRecord) -> String { String(decoding: record.line(), as: UTF8.self) }

    @Test func fields() throws {
        let refused = try AuditRecord(
            time: time, who: .agent(.init("planner")), action: .add, calendar: .init("home"), result: .refused(.init("tooManyGuests", limit: 5)))
        #expect(line(refused) == """
            {"time":"2026-12-24T00:28:00Z","who":"planner","action":"add","calendar":"home","event":null,"change":null,"guests":null,\
            "result":"refused","reason":"tooManyGuests:5"}

            """)
        let done = AuditRecord(time: time, who: .owner, action: .approve, change: SHA256.digest([]), guests: 2, result: .done)
        #expect(line(done) == """
            {"time":"2026-12-24T00:28:00Z","who":null,"action":"approve","calendar":null,"event":null,\
            "change":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855","guests":2,"result":"done","reason":null}

            """)
        #expect(AuditRecord.Reason("actionNotGranted", detail: "read").description == "actionNotGranted:read")
    }

    /// An id can hold words, and a calendar's id is often an address.
    @Test func theIDOfAnEventIsNotWritten() throws {
        let record = AuditRecord(time: time, who: .owner, action: .undo, event: EventID("secret-words@example.com"), result: .allowed)
        #expect(!line(record).contains("secret") && !line(record).contains("example"))
        #expect(record.event?.count == 32)
    }

    @Test func namesCannotBreakTheLine() throws {
        let record = try AuditRecord(time: time, who: .agent(.init("a\"\n\u{202E}b")), action: .read, result: .allowed)
        #expect(line(record).contains(#""who":"a\"\u000a\u202eb""#))
        #expect(line(record).utf8.filter { $0 == 0x0A }.count == 1)
        #expect(throws: AuditLogError.tooLong(limit: 128)) { try AuditRecord.Name(String(repeating: "x", count: 129)) }
    }

    @Test func changesReachTheDisk() {
        for action in AuditRecord.Action.allCases {
            let record = AuditRecord(time: time, who: .owner, action: action, result: .allowed)
            #expect(record.mustReachDisk == [.approve, .write, .undo].contains(action))
        }
    }
}
