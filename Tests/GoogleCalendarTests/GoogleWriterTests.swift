import AuditLog
import CalendarCore
import CalendarTestSupport
import Foundation
import JSON
import Testing

@testable import Changes
@testable import GoogleCalendar

private let main = CalendarID("alex@example.com")!
private let now = Instant(secondsSince1970: 1_811_900_000)
private let berlin = Zone("Europe/Berlin")!
private func time(_ hours: Int, zone: Zone = berlin) -> EventTime {
    let start = ZonedTime(Instant(secondsSince1970: now.secondsSince1970 + hours * 3600), in: zone)!
    return .timed(start: start, end: ZonedTime(Instant(secondsSince1970: start.instant.secondsSince1970 + 3600), in: zone)!)!
}

private func json(_ id: String, _ hours: Int, _ more: String = "") -> ScriptedGoogle.Item {
    guard case .timed(let start, let end) = time(hours).kind else { fatalError() }
    func point(_ time: ZonedTime) -> String { #"{"dateTime":"\#(InternetTime.text(time.instant, in: berlin)!)","timeZone":"Europe/Berlin"}"# }
    let owner = #"{"email":"alex@example.com","self":true}"#
    return .init(id: id, start: start.instant, end: end.instant, json:
        #"{"id":"\#(id)","etag":"\"1\"","iCalUID":"\#(id.prefix { $0 != "_" })@google.com","status":"confirmed","summary":"\#(id)","creator":\#(owner),"organizer":\#(owner),"start":\#(point(start)),"end":\#(point(end))\#(more)}"#)
}

private func edits(_ change: (inout EventEdits) -> Void) -> EventEdits {
    var edits = EventEdits()
    change(&edits)
    return edits
}

@Suite(.timeLimit(.minutes(1))) struct GoogleWriterTests {
    private let setup = GoogleSetup()
    private var google: ScriptedGoogle { setup.google }
    private let known = #","colorId":"5","attachments":[{"title":"plan.pdf","fileUrl":"https://example.com/1"}],"conferenceData":{"conferenceId":"abc"}"#
        + #","attendees":[{"email":"alex@example.com","self":true,"responseStatus":"accepted"},{"email":"kim@example.com","responseStatus":"accepted","comment":"Yes"},{"email":"sam@example.com"}]"#

    init() {
        google.add(calendar: "alex@example.com", isMain: true, [
            json("lunch", 5), json("meeting", 10, known), json("gym", 2, #","recurrence":["RRULE:FREQ=DAILY;COUNT=5"]"#),
            json("gym_2", 27, #","recurringEventId":"gym","originalStartTime":{"dateTime":"\#(InternetTime.text(Instant(secondsSince1970: now.secondsSince1970 + 26 * 3600), in: .utc)!)"}"#),
        ])
    }

    /// Makes changes as the desk does, with a ledger of its own.
    private final class Maker: Sendable {
        let path = FileManager.default.temporaryDirectory.path + "/writer-\(UUID().uuidString)"
        let ledger: ChangeLedger
        let source: GoogleSource
        let writer: GoogleWriter

        init(_ source: GoogleSource, _ clock: ManualClock) async throws {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            ledger = ChangeLedger(folder: path)
            self.source = source
            writer = GoogleWriter(source, clock: clock)
            try await ledger.create()
            try await ledger.open()
        }
        deinit { try? FileManager.default.removeItem(atPath: path) }

        func make(_ change: PlannedChange, isAllowed: @escaping @Sendable () -> Bool = { true }) async throws -> WriteResult {
            let operation = ChangeOperation(id: SHA256.digest(Array(UUID().uuidString.utf8)), content: change.hash)
            let permit = try await ledger.permit(for: PermitRequest(agent: nil, change: change, operation: operation))
            let approved = ApprovedChange(change, permit: permit, isAllowed: isAllowed), result = await writer.make(approved)
            try await approved.finish(result.outcome, versions: change.steps.indices.map { $0 < result.versions.count ? result.versions[$0] : nil })
            return result
        }

        /// What puts back the version before the last change.
        func undoing() async throws -> PlannedChange { try PlannedUndo(try #require(try await ledger.status().changes.last)).change }

        func event(_ id: String, series: Bool = false) async throws -> ChangedEvent {
            let list = try await source.event(EventID(id)!, in: main), event = try #require(list.events.first)
            let key: OccurrenceKey? = if case .series = event.repetition { OccurrenceKey(event.time) } else { nil }
            return ChangedEvent(date: try #require(try list.date(of: event.id, key: key)), changedDates: Array(list.events.dropFirst()))
        }
    }

    private func run(_ body: @escaping @Sendable (Maker) async throws -> Void) async throws {
        try await setup.run { client in
            let maker = try await Maker(setup.source(client), setup.clock)
            try await setup.skippingPauses { try await body(maker) }
        }
    }

    private func new(_ id: String = "pc123", guests: [String] = []) throws -> PlannedChange {
        .adding(try EventContent(time: time(8), repeats: Repeats(rule: try RecurrenceRule("FREQ=WEEKLY;COUNT=3")), title: "New \"one\"\n", place: "Here", notes: "a\nb",
                                 guests: guests.map { .init(address: EmailAddress($0)!) }, visibility: .onlyOwner, isBusy: false), as: EventID(id)!, to: main)
    }
    private func value(_ id: String) throws -> JSONValue {
        let text = try #require(google.event(id, in: "alex@example.com"))
        return try GoogleJSON.read(.init(bytes: text.utf8))
    }
    private var changes: [ScriptedGoogle.Seen] { google.calendarRequests.filter { !$0.isReading } }

    // MARK: Making them

    @Test func adding() async throws {
        try await run { maker in
            let change = try new(guests: ["kim@example.com"]), result = try await maker.make(change)
            #expect(result.outcome == .done && result.versions.count == 1 && result.versions[0] != nil)
            #expect(changes.map(\.query) == ["sendUpdates=all"])
            // Read again, it is what was asked for.
            let event = try await maker.event("pc123")
            guard case .remove(_, let old)? = try PlannedChange.removing(event, scope: .all).steps.first, case .add(_, let wanted)? = change.steps.first else { return }
            #expect(old == wanted && event.date.event.organizer == .owner)
        }
    }

    /// What isn't changed stays, also what PhotonCalendar doesn't know.
    @Test func changing() async throws {
        try await run { maker in
            let event = try await maker.event("meeting")
            let change = try PlannedChange.changing(event, edits {
                $0.title = "Later"
                $0.time = time(12)
                $0.guests = [.init(address: EmailAddress("kim@example.com")!, isOptional: true), .init(address: EmailAddress("robin@example.com")!)]
            }, scope: nil, newID: EventID("n")!)
            let result = try await maker.make(change)
            #expect(result.outcome == .done && changes.map(\.ifMatch) == ["\"1\""] && changes.map(\.method) == ["PUT"])
            let stored = try value("meeting")
            #expect(stored.text("summary") == "Later" && stored.text("colorId") == "5" && stored.list("attachments")?.count == 1)
            #expect(stored.member("conferenceData")?.text("conferenceId") == "abc" && stored["description"] == nil)
            let people = stored.list("attendees") ?? []
            #expect(people.map { $0.text("email") } == ["alex@example.com", "kim@example.com", "robin@example.com"])
            #expect(people[0].text("responseStatus") == "accepted" && people[1].text("comment") == "Yes" && people[1].flag("optional") == true)
            #expect(result.versions == [EventVersion(stored.text("etag") ?? "")])
        }
    }

    @Test func wholeDaysAndBack() async throws {
        try await run { maker in
            let day = CivilDate(year: 2027, month: 6, day: 8)!
            let days = try PlannedChange.changing(try await maker.event("lunch"), edits { $0.time = .allDay(start: day, end: day.adding(days: 2)!) }, scope: nil, newID: EventID("n")!)
            #expect(try await maker.make(days).outcome == .done)
            let first = try value("lunch")
            #expect(first.member("start")?.text("date") == "2027-06-08" && first.member("start")?["dateTime"] == nil && first.member("end")?.text("date") == "2027-06-10")
            let back = try PlannedChange.changing(try await maker.event("lunch"), edits { $0.time = time(5) }, scope: nil, newID: EventID("n")!)
            #expect(try await maker.make(back).outcome == .done)
            let start = try #require(try value("lunch").member("start"))
            #expect(start["date"] == nil && start.text("timeZone") == "Europe/Berlin")
        }
    }

    @Test func removing() async throws {
        try await run { maker in
            let made1 = try await maker.make(try .removing(try await maker.event("lunch"), scope: nil))
            #expect(made1.outcome == .done)
            #expect(changes.map(\.method) == ["DELETE"] && changes.map(\.ifMatch) == ["\"1\""])
            #expect(try await maker.source.event(EventID("lunch")!, in: main).events.isEmpty)
        }
    }

    @Test func aSeries() async throws {
        try await run { maker in
            let series = try await maker.event("gym")
            // The date that was changed by itself comes with it.
            #expect(series.changedDates?.map(\.id.value) == ["gym_2"])
            let third = EventDate(event: series.date.event, time: time(50), key: OccurrenceKey(time(50)))
            let change = try PlannedChange.changing(
                ChangedEvent(date: third, changedDates: series.changedDates), edits { $0.title = "Run" }, scope: .thisAndLater, newID: EventID("pc9")!)
            let result = try await maker.make(change)
            #expect(result.outcome == .done && result.versions.count == 2 && changes.map(\.method) == ["PUT", "POST"])
            #expect(try value("gym").text("summary") == "gym" && value("pc9").text("summary") == "Run")
            // One date by itself.
            let one = try PlannedChange.changing(try await maker.event("gym_2"), edits { $0.title = "Swim" }, scope: .thisOne, newID: EventID("n")!)
            #expect(try await maker.make(one).outcome == .done)
            #expect(try value("gym_2").text("summary") == "Swim" && value("gym_2").text("recurringEventId") == "gym")
        }
    }

    /// The answer, and nothing else.
    @Test func answering() async throws {
        let kim = #"{"email":"kim@example.com"}"#
        google.add(calendar: "alex@example.com", isMain: true, [json("party", 9, known.replacing(#""self":true,"responseStatus":"accepted""#, with: #""self":true,"responseStatus":"needsAction","comment":"c""#))])
        google.edit("party", in: "alex@example.com", replacing: #""organizer":{"email":"alex@example.com","self":true}"#, with: #""organizer":\#(kim)"#)
        try await run { maker in
            let before = try #require(google.event("party", in: "alex@example.com"))
            let change = try PlannedChange.answering(try await maker.event("party"), .tentative, scope: nil)
            #expect(try await maker.make(change).outcome == .done)
            #expect(changes.map(\.method) == ["PUT"] && changes[0].query.contains("sendUpdates=all") && changes[0].ifMatch != nil)
            func members(_ json: String) throws -> [String: String] {
                let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
                return try object.mapValues { String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .fragmentsAllowed]), as: UTF8.self) }
            }
            let old = try members(before), new = try members(try #require(google.event("party", in: "alex@example.com")))
            #expect(Set(old.keys) == Set(new.keys) && Set(old.keys.filter { old[$0] != new[$0] }) == ["etag", "attendees"])
            #expect(new["attendees"] == old["attendees"]?.replacing(#""needsAction""#, with: #""tentative""#))
            // Undone, there is no answer again.
            #expect(try await maker.make(try await maker.undoing()).outcome == .done)
            #expect(try members(try #require(google.event("party", in: "alex@example.com")))["attendees"] == old["attendees"])
            // Lost before and after.
            for (failure, outcome) in [(ScriptedGoogle.Failure.hangUp, ChangeOutcome.unknown), (.hangUpAfterwards, .done)] {
                google.forgetSeen()
                google.failChanges(failure)
                let result = try await maker.make(try .answering(try await maker.event("party"), .declined, scope: nil))
                #expect(result.outcome == outcome && changes.count == 1)
            }
            // The organizer changed it meanwhile, so the owner answers something else.
            let late = try PlannedChange.answering(try await maker.event("party"), .accepted, scope: nil)
            google.edit("party", in: "alex@example.com", title: "Another party")
            #expect(try await maker.make(late) == WriteResult(.notDone, problem: .changedMeanwhile))
        }
    }

    /// "self" is Robin there, so an answer would be Robin's.
    @Test func neverAnswersForSomebodyElse() async throws {
        let robin = #"{"email":"robin@example.com","self":true}"#, kim = #"{"email":"kim@example.com"}"#
        google.add(calendar: "robin@example.com", isMain: false, [json("party", 9, #","attendees":[\#(robin),\#(kim)]"#)])
        google.edit("party", in: "robin@example.com", replacing: #""organizer":{"email":"alex@example.com","self":true}"#, with: #""organizer":\#(kim)"#)
        try await run { maker in
            let id = EventID("party")!, calendar = CalendarID("robin@example.com")!
            let list = try await maker.source.event(id, in: calendar), date = try #require(try list.date(of: id, key: nil))
            #expect(date.event.guests.items.map(\.isOwner) == [false, false])
            let change = try PlannedChange.answering(ChangedEvent(date: date, changedDates: []), .accepted, scope: nil)
            let result = try await maker.make(change)
            #expect(result.outcome == .notDone && changes.isEmpty)
        }
    }

    // MARK: Somebody else was faster

    @Test func aChangeInBetweenIsNeverOverwritten() async throws {
        try await run { maker in
            let event = try await maker.event("lunch")
            let plans = try [PlannedChange.changing(event, edits { $0.title = "Mine" }, scope: nil, newID: EventID("n")!), .removing(event, scope: nil)]
            google.edit("lunch", in: "alex@example.com", title: "By the owner")
            for plan in plans {
                #expect(try await maker.make(plan) == WriteResult(.notDone, problem: .changedMeanwhile))
            }
            #expect(changes.isEmpty)
            // In the last moment, after it was looked at: Google itself refuses.
            let again = try await maker.event("lunch")
            for plan in try [PlannedChange.changing(again, edits { $0.title = "Mine" }, scope: nil, newID: EventID("n")!), .removing(again, scope: nil)] {
                let current = try await maker.event("lunch").date.event.version
                let result = try await maker.make(plan, isAllowed: { [google] in
                    google.edit("lunch", in: "alex@example.com", title: "By the owner again")
                    return true
                })
                #expect(result == WriteResult(.notDone, problem: .changedMeanwhile), "\(current == again.date.event.version)")
            }
            #expect(try value("lunch").text("summary") == "By the owner again")
        }
    }

    // MARK: Undoing

    @Test func undoing() async throws {
        try await run { maker in
            func read(_ id: String) throws -> String { try #require(google.event(id, in: "alex@example.com")) }
            func withoutVersion(_ json: String) -> String { json.replacing(/"etag":"[^,]*",?/, with: "") }
            // An addition.
            _ = try await maker.make(try new())
            let removed = try await maker.make(try await maker.undoing())
            #expect(removed.outcome == .done)
            #expect(try value("pc123").text("status") == "cancelled")
            // A change, also of the parts that PhotonCalendar doesn't know.
            let before = try value("meeting")
            _ = try await maker.make(try .changing(try await maker.event("meeting"), edits { $0.title = "x"; $0.notes = "y"; $0.time = time(30) }, scope: nil, newID: EventID("n")!))
            let undone = try await maker.make(try await maker.undoing()), after = try value("meeting")
            #expect(undone.outcome == .done && after.text("summary") == "meeting" && after.text("colorId") == "5")
            #expect(after.member("start")?.text("dateTime") == before.member("start")?.text("dateTime"))
            #expect(after.member("start")?.text("timeZone") == before.member("start")?.text("timeZone"))
            #expect(after.list("attendees")?.count == 3 && after.text("description") == "")
            // A removal: it comes back as another event with the same content.
            let lunch = try await maker.event("lunch").date.event
            _ = try await maker.make(try .removing(try await maker.event("lunch"), scope: nil))
            let undo = try await maker.undoing()
            guard case .add(let id, _)? = undo.steps.first else { Issue.record("\(undo)"); return }
            let back = try await maker.make(undo), again = try await maker.event(id.value).date.event
            #expect(back.outcome == .done && again.title == lunch.title && again.time == lunch.time)
        }
    }

    @Test func undoingASplitSeries() async throws {
        try await run { maker in
            let series = try await maker.event("gym"), third = EventDate(event: series.date.event, time: time(50), key: OccurrenceKey(time(50)))
            let change = try PlannedChange.changing(ChangedEvent(date: third, changedDates: []), edits { $0.title = "Run" }, scope: .thisAndLater, newID: EventID("pc9")!)
            _ = try await maker.make(change)
            let undone = try await maker.make(try await maker.undoing())
            #expect(undone.outcome == .done)
            #expect(try value("pc9").text("status") == "cancelled")
            #expect(try await maker.event("gym").date.event.repetition == series.date.event.repetition)
        }
    }

    @Test func undoingNeverOverwrites() async throws {
        try await run { maker in
            _ = try await maker.make(try .changing(try await maker.event("lunch"), edits { $0.title = "Mine" }, scope: nil, newID: EventID("n")!))
            let undo = try await maker.undoing()
            google.edit("lunch", in: "alex@example.com", title: "By the owner")
            #expect(try await maker.make(undo) == WriteResult(.notDone, problem: .changedMeanwhile))
            #expect(try value("lunch").text("summary") == "By the owner")
        }
    }

    /// A date of a series can get guests without the series getting a new version.
    @Test func newGuestsOfASingleDate() async throws {
        try await run { maker in
            let series = try await maker.event("gym")
            let plans = try [PlannedChange.changing(series, edits { $0.title = "Mine" }, scope: .all, newID: EventID("n")!), .removing(series, scope: .all)]
            google.edit("gym_2", in: "alex@example.com", replacing: #""summary":"gym_2""#, with: #""summary":"gym_2","attendees":[{"email":"kim@example.com"}]"#)
            #expect(try await maker.event("gym").date.event.version == series.date.event.version)
            for plan in plans {
                #expect(try await maker.make(plan) == WriteResult(.notDone, problem: .changedMeanwhile))
            }
            #expect(changes.isEmpty && google.told.isEmpty)
            // Planned now, the owner sees who hears of it.
            let new = try PlannedChange.changing(try await maker.event("gym"), edits { $0.title = "Mine" }, scope: .all, newID: EventID("n")!)
            #expect(ChangeSummary(new).warnings.contains("Guests of other dates may be told too: kim@example.com."))
            #expect(try await maker.make(new).outcome == .done)
            #expect(google.told.map(\.people) == [["kim@example.com"]])
        }
    }

    // MARK: Without an answer

    private func plan(_ kind: Int, _ maker: Maker) async throws -> PlannedChange {
        switch kind {
        case 0: try new()
        case 1: try .changing(try await maker.event("meeting"), edits { $0.title = "Changed" }, scope: nil, newID: EventID("n")!)
        default: try .removing(try await maker.event("lunch"), scope: nil)
        }
    }

    /// The connection breaks before or after Google did it. The change is sent once, and the result is right or says that
    /// it isn't known.
    @Test(arguments: 0..<3) func aBrokenConnection(kind: Int) async throws {
        try await run { maker in
            google.failChanges(.hangUp)
            let lost = try await maker.make(try await plan(kind, maker))
            #expect(lost.outcome == .unknown && changes.count == 1)
            google.forgetSeen()
            google.failChanges(.hangUpAfterwards)
            let made = try await maker.make(try await plan(kind, maker))
            #expect(made.outcome == .done && changes.count == 1)
        }
    }

    /// Without the event as it is now, nothing is sent.
    @Test func aBrokenConnectionBefore() async throws {
        try await run { maker in
            for kind in 1..<3 {
                let change = try await plan(kind, maker)
                google.fail(.hangUp, .hangUp, .hangUp, .hangUp, .hangUp, .hangUp)
                let result = try await maker.make(change)
                #expect(result == WriteResult(.notDone, problem: .source(.unavailable)) && changes.isEmpty)
                google.forgetFailures()
            }
        }
    }

    /// Two requests, and either gets lost, before or after Google did it. Nothing is sent after a loss that isn't cleared up.
    @Test(arguments: [0, 1], [false, true]) func aBrokenConnectionInASeries(lost: Int, isMade: Bool) async throws {
        try await run { maker in
            let series = try await maker.event("gym"), third = EventDate(event: series.date.event, time: time(50), key: OccurrenceKey(time(50)))
            let change = try PlannedChange.changing(ChangedEvent(date: third, changedDates: []), edits { $0.title = "Run" }, scope: .thisAndLater, newID: EventID("pc9")!)
            let count = ManualClock()
            let result = try await maker.make(change, isAllowed: { [google] in
                if count.now.offset == .seconds(lost) { google.failChanges(isMade ? .hangUpAfterwards : .hangUp) }
                count.advance(by: .seconds(1))
                return true
            })
            #expect(result.outcome == (isMade ? .done : .unknown) && changes.count == (isMade ? 2 : lost + 1))
            #expect((google.event("pc9", in: "alex@example.com") != nil) == isMade)
        }
    }

    /// Google refuses the second of two requests. The first was made, so nobody may take it for nothing.
    @Test func halfOfIt() async throws {
        try await run { maker in
            let series = try await maker.event("gym"), third = EventDate(event: series.date.event, time: time(50), key: OccurrenceKey(time(50)))
            let change = try PlannedChange.changing(ChangedEvent(date: third, changedDates: []), edits { $0.title = "Run" }, scope: .thisAndLater, newID: EventID("pc9")!)
            let calls = ManualClock()
            let result = try await maker.make(change, isAllowed: { [google] in
                calls.advance(by: .seconds(1))
                if calls.now.offset == .seconds(2) { google.failChanges(.status(400)) }
                return true
            })
            #expect(result.outcome == .unknown && result.versions.count == 1 && result.problem == .source(.refused))
        }
    }

    @Test func whatGoogleRefuses() async throws {
        try await run { maker in
            for (failure, problem) in [
                (ScriptedGoogle.Failure.status(400), SourceError.refused), (.status(403, reason: "forbidden"), .refused), (.status(429), .tooManyRequests),
                (.status(403, reason: "rateLimitExceeded"), .tooManyRequests),
            ] {
                google.forgetSeen()
                google.failChanges(failure)
                let made2 = try await maker.make(try new())
                #expect(made2 == WriteResult(.notDone, problem: .source(problem)))
                #expect(changes.count == 1)
            }
            // It may have done it all the same.
            google.failChanges(.status(503))
            let made3 = try await maker.make(try new())
            #expect(made3.outcome == .unknown)
            // A token that ended is replaced: nothing was done with the old one.
            google.forgetSeen()
            google.failChanges(.status(401))
            let made4 = try await maker.make(try new())
            #expect(made4.outcome == .done && changes.count == 2)
            // The same event again is already there, another one with its id isn't touched.
            let made5 = try await maker.make(try new())
            #expect(made5.outcome == .done)
            let made6 = try await maker.make(try new(guests: ["kim@example.com"]))
            #expect(made6 == WriteResult(.notDone, problem: .source(.refused)))
        }
    }

    @Test func heldBack() async throws {
        try await run { maker in
            for kind in 0..<3 {
                let made7 = try await maker.make(try await plan(kind, maker), isAllowed: { false })
                #expect(made7 == WriteResult(.notDone, problem: .heldBack))
            }
            #expect(changes.isEmpty)
            // They would stand for the whole calendar.
            for id in [".", ".."] {
                let target = PlannedChange.Target(event: EventID(id)!, version: EventVersion("\"1\"")!, date: nil)
                let old = try EventContent(time: time(1), title: "x")
                #expect(try await maker.make(PlannedChange(testing: main, nil, [.remove(target, old: old)])).outcome == .notDone)
            }
            #expect(changes.isEmpty)
        }
    }
}
