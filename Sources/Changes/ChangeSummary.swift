package import CalendarCore

/// A change in words, for the owner. Everything that would reach the provider is in it.
///
/// Texts of events are in it with hidden characters made visible, but it is still text that an agent or somebody else
/// wrote.
package struct ChangeSummary: Sendable, Equatable {
    package enum Part: String, Sendable, Hashable, CaseIterable {
        case time = "When", repeats = "Repeats", title = "Title", place = "Place", notes = "Notes", guests = "Guests", visibility = "Visible to"
        case busy = "Shown as"
        /// Only for an invitation.
        case organizer = "From", answer = "Your answer"

        fileprivate static let ofEvents: [Part] = [.time, .repeats, .title, .place, .notes, .guests, .visibility, .busy]
    }

    package struct Row: Sendable, Equatable {
        package let part: Part
        /// Nil for an event that is added.
        package let old: Untrusted<String>?
        /// Nil for one that is removed.
        package let new: Untrusted<String>?
        package var isDifferent: Bool { old != new }
    }

    package struct Section: Sendable, Equatable {
        /// What happens, such as "Change all dates of this event".
        package let title: String
        /// All parts of the event, also those that stay.
        package let rows: [Row]
    }

    package let sections: [Section]
    package let warnings: [String]

    package init(_ change: PlannedChange) {
        sections = change.steps.map { step in
            switch step {
            case .add(_, let new):
                Section(title: change.scope == .thisAndLater ? "Add a new event for this date and all later ones" : "Add an event", rows: Self.rows(nil, new))
            case .replace(let target, let old, let new):
                Section(title: Self.title("Change", change.scope, target, endsEarlier: change.scope == .thisAndLater), rows: Self.rows(old, new))
            case .remove(let target, let old): Section(title: Self.title("Remove", change.scope, target, endsEarlier: false), rows: Self.rows(old, nil))
            case .answer(_, let invitation, let old, let new):
                Section(title: Self.title("Answer the invitation to", change.scope), rows: Self.rows(invitation, old, new))
            }
        }
        var warnings: [String] = []
        for effect in PlannedChange.SideEffect.allCases where change.sideEffects.contains(effect) {
            let words = switch effect {
            case .datesChangedAlone: "Dates of this event that were changed one by one may be lost, or stay as they are."
            case .losesMeetingLink: "The new event doesn't have the link to join the meeting."
            case .losesAttachments: "The new event doesn't have the attachments."
            case .comesBackAsNew: "The event comes back as a new one, without attachments, a link to join the meeting, and the answers of guests."
            case .restUnknown: "Only a part is put back, because nobody knows what became of the rest. Look in your calendar afterwards."
            }
            warnings.append(words)
        }
        if !change.otherPeople.isEmpty {
            let people = change.otherPeople.map { Scripts.revealed($0.text.untrustedValue) }.sorted()
            warnings.append("Guests of single dates may be told too: \(people.joined(separator: ", ")).")
        }
        let news = change.steps.compactMap { step in
            switch step {
            case .add(_, let new), .replace(_, _, let new): new
            case .remove: nil
            // It says nothing that the organizer didn't write.
            case .answer: nil
            }
        }
        for (name, texts) in [("title", news.map(\.title)), ("place", news.map(\.place)), ("notes", news.map(\.notes))] {
            if texts.contains(where: { HiddenCharacters.areIn($0, lines: name == "title" ? .one : .many) }) {
                warnings.append("The \(name) \(name == "notes" ? "have" : "has") characters that can't be seen. They are shown by their numbers.")
            }
            let scripts = texts.reduce(into: Set<String>()) { $0.formUnion(Scripts.lookalikes(in: $1)) }
            if !scripts.isEmpty {
                warnings.append("The \(name) \(name == "notes" ? "have" : "has") letters that can look like others: \(scripts.sorted().joined(separator: ", ")).")
            }
        }
        let guests = news.flatMap(\.guests).map(\.address.text.untrustedValue)
        if guests.contains(where: { !$0.utf8.allSatisfy { $0 < 0x80 } }) {
            warnings.append("A guest's address has letters that can look like others. They are shown by their numbers.")
        }
        self.warnings = warnings
    }

    private static func title(_ verb: String, _ scope: ChangeScope?, _ target: PlannedChange.Target? = nil, endsEarlier: Bool = false) -> String {
        switch scope {
        case nil: "\(verb) this event"
        case .thisOne: "\(verb) only this date of an event that repeats"
        case .all: "\(verb) all dates of this event"
        // The only step of this kind that isn't an addition ends the series.
        case .thisAndLater: endsEarlier ? "End this event before this date" : "\(verb) this date and all later ones"
        }
    }

    private static func rows(_ old: EventContent?, _ new: EventContent?) -> [Row] {
        Part.ofEvents.map { part in Row(part: part, old: old.map { Untrusted(words(part, $0)) }, new: new.map { Untrusted(words(part, $0)) }) }
    }

    private static func rows(_ invitation: PlannedChange.Invitation, _ old: Guest.Answer, _ new: Guest.Answer) -> [Row] {
        func words(_ answer: Guest.Answer) -> String {
            switch answer { case .none: "none"; case .accepted: "yes"; case .tentative: "maybe"; case .declined: "no" }
        }
        let same: [(Part, String)] = [
            (.time, Self.words(invitation.time)), (.repeats, invitation.repeats.map { Self.words($0, invitation.time) } ?? "no"),
            (.title, shown(invitation.title, .one)), (.place, shown(invitation.place, .many)),
            (.organizer, invitation.organizer.map { Scripts.revealed($0.text.untrustedValue) } ?? "unknown"),
        ]
        return same.map { Row(part: $0, old: Untrusted($1), new: Untrusted($1)) } + [Row(part: .answer, old: Untrusted(words(old)), new: Untrusted(words(new)))]
    }

    private static func shown(_ text: String, _ lines: EventText.Lines) -> String { text.isEmpty ? "nothing" : HiddenCharacters.reveal(text, lines: lines) }

    private static func words(_ part: Part, _ content: EventContent) -> String {
        switch part {
        case .time: return words(content.time)
        case .repeats: return content.repeats.map { words($0, content.time) } ?? "no"
        case .title: return shown(content.title, .one)
        case .place: return shown(content.place, .many)
        case .notes: return shown(content.notes, .many)
        case .guests:
            guard !content.guests.isEmpty else { return "nobody" }
            return content.guests.map { Scripts.revealed($0.address.text.untrustedValue) + ($0.isOptional ? " (optional)" : "") }.joined(separator: ", ")
        case .visibility:
            return switch content.visibility {
            case .standard: "whoever can see the calendar"
            case .everyone: "everybody"
            case .onlyOwner: "only you"
            }
        case .busy: return content.isBusy ? "busy" : "free"
        case .organizer: return "you"
        case .answer: return "none"
        }
    }

    // MARK: Times

    private static let days = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    private static func words(_ date: CivilDate) -> String { "\(days[date.weekday.rawValue]) \(date)" }

    static func words(_ time: EventTime) -> String {
        switch time.kind {
        case .allDay(let start, let end):
            let last = end.adding(days: -1) ?? start
            return last == start ? "\(words(start)), all day" : "\(words(start)) to \(words(last)), all day"
        case .timed(let start, let end):
            let sameZone = start.zone == end.zone
            return "\(words(start, withZone: !sameZone)) to \(words(end, withZone: true, without: sameZone ? start.civil.date : nil))"
        }
    }

    private static func words(_ time: ZonedTime, withZone: Bool, without date: CivilDate? = nil) -> String {
        func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
        var text = time.civil.date == date ? "" : words(time.civil.date) + " "
        text += "\(two(time.civil.hour)):\(two(time.civil.minute))"
        if time.civil.second != 0 { text += ":\(two(time.civil.second))" }
        if time.isSecond { text += " (the second time, after the clocks are put back)" }
        return withZone ? text + " in \(time.zone.name)" : text
    }

    static func words(_ repeats: Repeats, _ time: EventTime) -> String {
        var text = "on the dates given"
        if let rule = repeats.rule {
            if rule.isUnusual {
                text = "by the rule \(rule)"
            } else {
                let unit = switch rule.frequency { case .daily: "day"; case .weekly: "week"; case .monthly: "month"; case .yearly: "year" }
                text = rule.interval == 1 ? "every \(unit)" : "every \(rule.interval) \(unit)s"
                if !rule.days.isEmpty { text += " on " + rule.days.map { days[$0.weekday.rawValue] }.joined(separator: ", ") }
                switch rule.end {
                case .never: text += ", without an end"
                case .count(let count): text += ", \(count) time\(count == 1 ? "" : "s")"
                case .date(let date): text += ", until \(words(date))"
                case .instant(let instant):
                    let zone = if case .timed(let start, _) = time.kind { start.zone } else { Zone.utc }
                    text += ", until " + (ZonedTime(instant, in: zone).map { words($0, withZone: true) } ?? "\(OccurrenceKey.instant(instant))")
                }
            }
        }
        for (name, keys) in [("also", repeats.added), ("not", repeats.removed)] where !keys.isEmpty {
            let shown = keys.sorted().prefix(10).map { key in time.starting(at: key).map { words($0.startDate) } ?? "\(key)" }
            text += "; \(name) on " + shown.joined(separator: ", ") + (keys.count > 10 ? " and \(keys.count - 10) more" : "")
        }
        return text
    }
}

/// Letters that look like Latin ones, but aren't.
enum Scripts {
    private static let alike: Set<String> = [
        "CYRILLIC", "GREEK", "COPTIC", "ARMENIAN", "CHEROKEE", "LISU", "FULLWIDTH", "MATHEMATICAL", "GEORGIAN", "OSAGE", "DESERET", "SCRIPT", "DOUBLE-STRUCK",
        "BLACK-LETTER", "CIRCLED", "SQUARED", "PARENTHESIZED", "MODIFIER", "SMALL", "ROMAN",
    ]

    /// Their scripts in words that also have Latin letters, and in single words between Latin ones. A text that is all
    /// in another script isn't meant to look like something else.
    static func lookalikes(in text: String) -> Set<String> {
        var found: Set<String> = [], hasLatin = false
        for scalar in text.unicodeScalars {
            // Digits and signs such as "¹" aren't letters. Roman numerals and circled letters are.
            guard scalar.properties.isAlphabetic else { continue }
            if scalar.isASCII {
                hasLatin = true
            } else if let script = scalar.properties.name?.prefix(while: { $0 != " " }).description {
                if script == "LATIN" { hasLatin = true } else if alike.contains(script) { found.insert(script.capitalizedFirst) }
            }
        }
        return hasLatin ? found : []
    }

    /// An address, in which everything but ASCII is shown by its number.
    static func revealed(_ address: String) -> String {
        var shown = ""
        for scalar in address.unicodeScalars {
            if scalar.isASCII { shown.unicodeScalars.append(scalar) } else { shown += "⟨U+\(String(scalar.value, radix: 16, uppercase: true))⟩" }
        }
        return shown
    }
}

extension String {
    fileprivate var capitalizedFirst: String { prefix(1).uppercased() + dropFirst().lowercased() }
}
