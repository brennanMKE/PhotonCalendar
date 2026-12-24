import CalendarCore
import Testing

@testable import Changes

private let calendar = CalendarID("alex@example.com")!
private let berlin = Zone("Europe/Berlin")!
private let newID = EventID("new1")!

private func time(_ day: Int, _ hour: Int, _ minutes: Int = 60, month: Int = 6, zone: Zone = berlin) -> EventTime {
    let start = ZonedTime(CivilTime(date: CivilDate(year: 2027, month: month, day: day)!, hour: hour, minute: 0)!, in: zone)
    return .timed(start: start, end: ZonedTime(Instant(secondsSince1970: start.instant.secondsSince1970 + minutes * 60), in: zone)!)!
}

private func event(
    _ id: String = "e", _ time: EventTime = time(1, 9), rule: String? = nil, repetition: Event.Repetition? = nil, title: String = "Gym",
    guests: LimitedList<Guest> = LimitedList([], limit: 10), link: String? = nil, attachments: [String] = []
) throws -> Event {
    let repeats = try rule.map { Event.Repetition.series(try Repeats(lines: [$0], for: time)) }
    return Event(
        id: EventID(id)!, calendar: calendar, version: EventVersion("v1")!, time: time, repetition: repetition ?? repeats ?? .none, organizer: .owner,
        title: title, place: "Hall", notes: "Shoes", meetingLink: link, guests: guests, attachmentNames: attachments)
}

/// The date of a series that begins on the given day, at the series' own time.
private func date(_ series: Event, _ time: EventTime) -> ChangedEvent {
    ChangedEvent(date: EventDate(event: series, time: time, key: OccurrenceKey(time)), changedDates: [])
}

private func edits(_ change: (inout EventEdits) -> Void) -> EventEdits {
    var edits = EventEdits()
    change(&edits)
    return edits
}

private func problem(_ body: () throws(PlannedChange.Problem) -> PlannedChange) -> PlannedChange.Problem? {
    do throws(PlannedChange.Problem) { _ = try body(); return nil } catch { return error }
}

@Suite struct PlannedChangeTests {
    private let weekly = "RRULE:FREQ=WEEKLY;COUNT=10"

    @Test func aSingleEvent() throws {
        let single = ChangedEvent(date: EventDate(event: try event(), time: time(1, 9), key: nil))
        let change = try PlannedChange.changing(single, edits { $0.title = "Run" }, scope: nil, newID: newID)
        let target = PlannedChange.Target(event: EventID("e")!, version: EventVersion("v1")!, date: nil)
        let old = try EventContent(time: time(1, 9), title: "Gym", place: "Hall", notes: "Shoes")
        #expect(change.steps == [.replace(target, old: old, new: try EventContent(time: time(1, 9), title: "Run", place: "Hall", notes: "Shoes"))])
        #expect(change.scope == nil && change.sideEffects.isEmpty)
        #expect(try PlannedChange.removing(single, scope: nil).steps == [.remove(target, old: old)])
        #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.changing(single, edits { $0.title = "Gym" }, scope: nil, newID: newID) } == .nothingChanges)
        #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.changing(single, edits { $0.title = "x" }, scope: .all, newID: newID) } == .notRepeating)
    }

    /// There is no default, for whatever the change is.
    @Test func theScopeMustBeSaid() throws {
        let series = date(try event(rule: weekly), time(8, 9))
        #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.changing(series, edits { $0.title = "x" }, scope: nil, newID: newID) } == .scopeNeeded)
        #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.removing(series, scope: nil) } == .scopeNeeded)
        let own = ChangedEvent(date: EventDate(event: try event("e_1", time(8, 11), repetition: .changedDate(of: EventID("e")!, OccurrenceKey(time(8, 9)))),
                                             time: time(8, 11), key: OccurrenceKey(time(8, 9))))
        #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.removing(own, scope: nil) } == .scopeNeeded)
        // Dates that were changed by themselves may have guests of their own.
        let unknown = ChangedEvent(date: series.date)
        #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.removing(unknown, scope: .all) } == .notComplete)
        // Without the series nothing can be said about its other dates.
        #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.removing(own, scope: .all) } == .notComplete)
    }

    @Test func oneDate() throws {
        let series = date(try event(rule: weekly), time(8, 9))
        let change = try PlannedChange.changing(series, edits { $0.time = time(9, 10) }, scope: .thisOne, newID: newID)
        guard case .replace(let target, let old, let new)? = change.steps.first else { Issue.record("\(change.steps)"); return }
        #expect(target.date == OccurrenceKey(time(8, 9)) && old.time == time(8, 9) && new.time == time(9, 10) && new.repeats == nil && change.steps.count == 1)
        #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.changing(series, edits { $0.repeating = .once }, scope: .thisOne, newID: newID) } == .repeatsOfOneDate)
        // Google gives such a date an id of its own.
        let own = try event("e_1", time(8, 9), repetition: .changedDate(of: EventID("e")!, OccurrenceKey(time(8, 9))))
        let removal = try PlannedChange.removing(ChangedEvent(date: EventDate(event: own, time: own.time, key: OccurrenceKey(own.time))), scope: .thisOne)
        guard case .remove(let ownTarget, _)? = removal.steps.first else { Issue.record("\(removal.steps)"); return }
        #expect(ownTarget.event == EventID("e_1") && ownTarget.date == nil)
    }

    /// The agent names one date, and all move by as much.
    @Test func allDates() throws {
        let series = date(try event(rule: weekly), time(15, 9))
        let change = try PlannedChange.changing(series, edits { $0.time = time(16, 10, 30) }, scope: .all, newID: newID)
        guard case .replace(let target, _, let new)? = change.steps.first else { Issue.record("\(change.steps)"); return }
        #expect(target.date == nil && new.time == time(2, 10, 30) && new.repeats?.rule?.end == .count(10) && change.steps.count == 1)
        #expect(change.sideEffects == [.datesChangedAlone])
        guard case .remove(_, let old)? = try PlannedChange.removing(series, scope: .all).steps.first else { Issue.record("No removal"); return }
        #expect(old.time == time(1, 9) && old.repeats != nil)
        // Every Tuesday can't become every Wednesday by moving a date, but a new rule says what is meant.
        let named = date(try event(rule: "RRULE:FREQ=WEEKLY;BYDAY=TU"), time(8, 9))
        #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.changing(named, edits { $0.time = time(9, 9) }, scope: .all, newID: newID) } == .repeats(.needsNewRule))
        let rule = try RecurrenceRule("FREQ=WEEKLY;BYDAY=WE")
        let moved = try PlannedChange.changing(named, edits { $0.time = time(9, 9); $0.repeating = .rule(rule) }, scope: .all, newID: newID)
        guard case .replace(_, _, let both)? = moved.steps.first else { Issue.record("\(moved.steps)"); return }
        #expect(both.time == time(2, 9) && both.repeats == Repeats(rule: rule))
    }

    @Test func thisAndLater() throws {
        let series = date(try event(rule: weekly, link: "https://meet.example.com/x", attachments: ["a.pdf"]), time(15, 9))
        let change = try PlannedChange.changing(series, edits { $0.title = "Run" }, scope: .thisAndLater, newID: newID)
        guard change.steps.count == 2, case .replace(_, let old, let shorter) = change.steps[0], case .add(newID, let later) = change.steps[1] else {
            Issue.record("\(change.steps)")
            return
        }
        #expect(shorter.title == "Gym" && shorter.time == old.time && later.title == "Run" && later.time == time(15, 9) && later.repeats?.rule?.end == .count(8))
        #expect(change.sideEffects == [.datesChangedAlone, .losesMeetingLink, .losesAttachments])
        let day = Instant(secondsSince1970: time(15, 9).span(daysIn: .utc).start.secondsSince1970)
        let range = TimeSpan(from: day, to: .max)!
        #expect(try Series(time: shorter.time, repeats: #require(shorter.repeats)).occurrences(in: range, daysIn: .utc, limit: 1).items.isEmpty)
        let removal = try PlannedChange.removing(series, scope: .thisAndLater)
        #expect(removal.steps == [change.steps[0]] && removal.hash != change.hash)
        // From the first date on, it is all of them.
        #expect(try PlannedChange.removing(date(event(rule: weekly), time(1, 9)), scope: .thisAndLater).scope == .all)
        #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.changing(series, edits { $0.title = "Gym" }, scope: .thisAndLater, newID: newID) } == .nothingChanges)
    }

    /// What wasn't read completely is never written back.
    // MARK: Invitations

    private func invitation(_ rule: String? = nil, answer: Guest.Answer = .none, title: String = "Party") throws -> Event {
        let time = time(1, 9), kim = Person(name: "Kim", address: "kim@example.com")
        return Event(
            id: EventID("i")!, calendar: calendar, version: EventVersion("v1")!, time: time, repetition: try rule.map { .series(try Repeats(lines: [$0], for: time)) } ?? .none,
            organizer: .other(kim), title: title, place: "Lake",
            guests: LimitedList([Guest(person: Person(name: nil, address: "alex@example.com"), answer: answer, isOwner: true), Guest(person: kim)], limit: 10))
    }

    @Test func answering() throws {
        let single = ChangedEvent(date: EventDate(event: try invitation(), time: time(1, 9), key: nil))
        let change = try PlannedChange.answering(single, .accepted, scope: nil)
        guard case .answer(let target, let shown, .none, .accepted)? = change.steps.first, change.steps.count == 1 else { Issue.record("\(change.steps)"); return }
        #expect(target == .init(event: EventID("i")!, version: EventVersion("v1")!, date: nil))
        #expect(shown.title == "Party" && shown.place == "Lake" && shown.organizer == EmailAddress("kim@example.com"))
        // The organizer hears of it.
        #expect(change.people == [EmailAddress("kim@example.com")!])
        let section = try #require(ChangeSummary(change).sections.first)
        #expect(section.title == "Answer the invitation to this event")
        #expect(section.rows.filter(\.isDifferent).map(\.part) == [.answer] && section.rows.last?.new?.untrustedValue == "yes")
        #expect(section.rows.contains { $0.part == .organizer && $0.new?.untrustedValue == "kim@example.com" })
        // Every difference gives another hash.
        let other = ChangedEvent(date: EventDate(event: try invitation(title: "Other"), time: time(1, 9), key: nil))
        let hashes = try Set([
            change.hash, PlannedChange.answering(single, .declined, scope: nil).hash, PlannedChange.answering(single, .tentative, scope: nil).hash,
            PlannedChange.answering(other, .accepted, scope: nil).hash,
        ])
        #expect(hashes.count == 4)
        let answered = ChangedEvent(date: EventDate(event: try invitation(answer: .accepted), time: time(1, 9), key: nil))
        #expect(problem { () throws(PlannedChange.Problem) in try .answering(answered, .accepted, scope: nil) } == .nothingChanges)
    }

    @Test func answeringASeries() throws {
        let series = try invitation(weekly), second = date(series, time(8, 9))
        #expect(problem { () throws(PlannedChange.Problem) in try .answering(second, .accepted, scope: nil) } == .scopeNeeded)
        #expect(problem { () throws(PlannedChange.Problem) in try .answering(second, .accepted, scope: .thisAndLater) } == .answerForLaterDates)
        guard case .answer(let all, let shown, _, _)? = try PlannedChange.answering(second, .accepted, scope: .all).steps.first,
              case .answer(let one, let shownOne, _, _)? = try PlannedChange.answering(second, .accepted, scope: .thisOne).steps.first
        else { Issue.record("No answer"); return }
        #expect(all.date == nil && shown.repeats != nil && shown.time == time(1, 9))
        #expect(one.date == OccurrenceKey(time(8, 9)) && shownOne.repeats == nil && shownOne.time == time(8, 9))
    }

    @Test func incompleteEvents() throws {
        let nameless = Guest(person: Person(name: "Kim", address: nil))
        for broken in [
            try event(title: String(repeating: "x", count: 2000)), try event(guests: LimitedList([nameless], limit: 10)), try event(guests: LimitedList([], limit: 0, isCut: true)),
            try event(repetition: .unreadable(.unsupported)),
        ] {
            let changed = ChangedEvent(date: EventDate(event: broken, time: broken.time, key: nil))
            let repeats = if case .unreadable = broken.repetition { ChangeScope.thisOne } else { nil as ChangeScope? }
            #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.changing(changed, edits { $0.place = "x" }, scope: repeats, newID: newID) } == .notComplete)
            #expect(problem { () throws(PlannedChange.Problem) in try PlannedChange.removing(changed, scope: repeats) } == .notComplete)
        }
    }

    /// Any difference in what reaches the provider gives another hash.
    @Test func theHash() throws {
        let kim = EventContent.Invitee(address: EmailAddress("kim@example.com")!), optional = EventContent.Invitee(address: kim.address, isOptional: true)
        let rule = Repeats(rule: try RecurrenceRule("FREQ=DAILY")), key = OccurrenceKey(time(3, 9))
        func content(
            _ time: EventTime = time(1, 9), _ repeats: Repeats? = nil, _ title: String = "a", _ place: String = "b", _ notes: String = "c",
            _ guests: [EventContent.Invitee] = [], _ visibility: Event.Visibility = .standard, _ isBusy: Bool = true
        ) throws -> EventContent {
            try EventContent(time: time, repeats: repeats, title: title, place: place, notes: notes, guests: guests, visibility: visibility, isBusy: isBusy)
        }
        let twice = CivilTime(date: CivilDate(year: 2027, month: 10, day: 31)!, hour: 2, minute: 30)!
        let ends = ZonedTime(CivilTime(date: twice.date, hour: 4, minute: 0)!, in: berlin)
        let day = CivilDate(year: 2027, month: 6, day: 1)!
        let contents = try [
            content(), content(time(1, 10)), content(time(1, 9, 30)), content(time(1, 9, zone: Zone("Europe/Paris")!)), content(.allDay(start: day, end: day.adding(days: 1)!)!),
            content(.allDay(start: day, end: day.adding(days: 2)!)!), content(.timed(start: ZonedTime(twice, in: berlin), end: ends)!),
            content(.timed(start: ZonedTime(twice, in: berlin, isSecond: true), end: ends)!), content(time(1, 9), rule), content(time(1, 9), Repeats(rule: nil)),
            content(time(1, 9), Repeats(rule: rule.rule, removed: [key])), content(time(1, 9), Repeats(rule: rule.rule, added: [key])),
            // The same letters, divided in another way.
            content(time(1, 9), nil, "ab", "", "c"), content(time(1, 9), nil, "", "ab", "c"), content(time(1, 9), nil, "a", "b", "\u{E9}"), content(time(1, 9), nil, "a", "b", "e\u{301}"),
            content(time(1, 9), nil, "a", "b", "c", [kim]), content(time(1, 9), nil, "a", "b", "c", [optional]), content(time(1, 9), nil, "a", "b", "c", [], .everyone),
            content(time(1, 9), nil, "a", "b", "c", [], .onlyOwner), content(time(1, 9), nil, "a", "b", "c", [], .standard, false),
        ]
        var changes = contents.map { PlannedChange.adding($0, as: newID, to: calendar) }
        changes += [.adding(contents[0], as: EventID("new2")!, to: calendar), .adding(contents[0], as: newID, to: CalendarID("work")!)]
        for version in ["v1", "v2"] {
            let base = Event(id: newID, calendar: calendar, version: EventVersion(version)!, time: time(1, 9), organizer: .owner, title: "a")
            let changed = ChangedEvent(date: EventDate(event: base, time: base.time, key: nil))
            changes.append(try .removing(changed, scope: nil))
            changes.append(try .changing(changed, edits { $0.title = "b" }, scope: nil, newID: newID))
        }
        let series = try event(rule: weekly)
        for scope in ChangeScope.allCases { changes.append(try .removing(date(series, time(8, 9)), scope: scope)) }
        changes.append(try .removing(date(series, time(15, 9)), scope: .thisOne))
        #expect(Set(changes.map(\.hash)).count == changes.count)
        #expect(PlannedChange.adding(contents[0], as: newID, to: calendar).hash == changes[0].hash)
    }
}

@Suite struct ChangeSummaryTests {
    private func rows(_ summary: ChangeSummary, _ section: Int = 0) -> [String: String] {
        Dictionary(uniqueKeysWithValues: summary.sections[section].rows.map {
            ($0.part.rawValue, [$0.old, $0.new].map { $0?.untrustedValue ?? "-" }.joined(separator: " → "))
        })
    }

    @Test func everythingIsShown() throws {
        let base = ChangedEvent(date: EventDate(event: try event(), time: time(1, 9), key: nil))
        let guests = [EventContent.Invitee(address: EmailAddress("kim@example.com")!), .init(address: EmailAddress("sam@example.com")!, isOptional: true)]
        let change = try PlannedChange.changing(base, edits {
            $0.time = time(2, 10, 30)
            $0.repeating = .rule(try! RecurrenceRule("FREQ=WEEKLY;INTERVAL=2;BYDAY=WE,FR;COUNT=5"))
            $0.guests = guests
            $0.visibility = .onlyOwner
            $0.isBusy = false
        }, scope: nil, newID: newID)
        let summary = ChangeSummary(change)
        #expect(summary.sections.map(\.title) == ["Change this event"] && summary.warnings.isEmpty)
        #expect(rows(summary) == [
            "When": "Tuesday 2027-06-01 09:00 to 10:00 in Europe/Berlin → Wednesday 2027-06-02 10:00 to 10:30 in Europe/Berlin",
            "Repeats": "no → every 2 weeks on Wednesday, Friday, 5 times", "Title": "Gym → Gym", "Place": "Hall → Hall", "Notes": "Shoes → Shoes",
            "Guests": "nobody → kim@example.com, sam@example.com (optional)", "Visible to": "whoever can see the calendar → only you", "Shown as": "busy → free",
        ])
        #expect(summary.sections[0].rows.filter(\.isDifferent).map(\.part) == [.time, .repeats, .guests, .visibility, .busy])
        #expect(!"\(summary)".contains("Gym"))
    }

    @Test func theScopeIsNamed() throws {
        let series = date(try event(rule: "RRULE:FREQ=WEEKLY"), time(15, 9))
        func titles(_ scope: ChangeScope) throws -> [[String]] {
            try [PlannedChange.changing(series, edits { $0.title = "x" }, scope: scope, newID: newID), .removing(series, scope: scope)].map { ChangeSummary($0).sections.map(\.title) }
        }
        #expect(try titles(.thisOne) == [["Change only this date of an event that repeats"], ["Remove only this date of an event that repeats"]])
        #expect(try titles(.all) == [["Change all dates of this event"], ["Remove all dates of this event"]])
        #expect(try titles(.thisAndLater) == [["End this event before this date", "Add a new event for this date and all later ones"], ["End this event before this date"]])
        let split = ChangeSummary(try .changing(series, edits { $0.title = "x" }, scope: .thisAndLater, newID: newID))
        #expect(rows(split)["Repeats"] == "every week, without an end → every week, until Tuesday 2027-06-15 08:59:59 in Europe/Berlin")
        #expect(split.warnings.contains { $0.contains("changed one by one") })
    }

    @Test func timesAndRules() throws {
        let day = CivilDate(year: 2027, month: 6, day: 1)!, tokyo = Zone("Asia/Tokyo")!
        #expect(ChangeSummary.words(.allDay(start: day, end: day.adding(days: 1)!)!) == "Tuesday 2027-06-01, all day")
        #expect(ChangeSummary.words(.allDay(start: day, end: day.adding(days: 3)!)!) == "Tuesday 2027-06-01 to Thursday 2027-06-03, all day")
        guard case .timed(let start, let end) = time(1, 23, 120).kind else { return }
        #expect(ChangeSummary.words(time(1, 23, 120)) == "Tuesday 2027-06-01 23:00 to Wednesday 2027-06-02 01:00 in Europe/Berlin")
        #expect(ChangeSummary.words(.timed(start: start, end: ZonedTime(end.instant, in: tokyo)!)!)
            == "Tuesday 2027-06-01 23:00 in Europe/Berlin to Wednesday 2027-06-02 08:00 in Asia/Tokyo")
        let twice = ZonedTime(CivilTime(date: CivilDate(year: 2027, month: 10, day: 31)!, hour: 2, minute: 30)!, in: berlin, isSecond: true)
        #expect(ChangeSummary.words(.timed(start: twice, end: twice)!).contains("02:30 (the second time"))
        // What has no words here is shown as it is, never left out.
        #expect(ChangeSummary.words(Repeats(rule: try RecurrenceRule("FREQ=MONTHLY;BYDAY=2TU")), time(8, 9)) == "by the rule FREQ=MONTHLY;BYDAY=2TU")
        let dates = Repeats(rule: try RecurrenceRule("FREQ=DAILY;UNTIL=20270610T070000Z"), added: [OccurrenceKey(time(20, 9))], removed: [OccurrenceKey(time(3, 9))])
        #expect(ChangeSummary.words(dates, time(1, 9))
            == "every day, until Thursday 2027-06-10 09:00 in Europe/Berlin; also on Sunday 2027-06-20; not on Thursday 2027-06-03")
    }

    @Test func charactersThatDeceive() throws {
        func summary(_ title: String, _ guest: String = "kim@example.com") throws -> ChangeSummary {
            ChangeSummary(.adding(try EventContent(time: time(1, 9), title: title, guests: [.init(address: EmailAddress(guest)!)]), as: newID, to: calendar))
        }
        let hidden = try summary("Lunch\u{202E}")
        #expect(rows(hidden)["Title"] == "- → Lunch⟨U+202E⟩" && hidden.warnings == ["The title has characters that can't be seen. They are shown by their numbers."])
        #expect(try summary("P\u{430}ypal").warnings == ["The title has letters that can look like others: Cyrillic."])
        #expect(try summary("Meet \u{3BF}n Monday").warnings.count == 1)
        for usual in ["Café with Zoë", "\u{41E}\u{431}\u{435}\u{434}", "打ち合わせ with Kim", "Lunch 🥗 №1", "10 m²"] { #expect(try summary(usual).warnings.isEmpty, "\(usual)") }
        let guest = try summary("x", "k\u{456}m@example.com")
        #expect(rows(guest)["Guests"] == "- → k⟨U+456⟩m@example.com" && guest.warnings.count == 1)
    }
}
