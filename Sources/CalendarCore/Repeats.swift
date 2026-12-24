/// Names one date of a repeating event by when the series says that it starts. It stays the same when that one
/// date is moved.
package enum OccurrenceKey: Sendable, Hashable, Comparable {
    case date(CivilDate)
    case instant(Instant)

    package init(_ time: EventTime) {
        switch time.kind {
        case .allDay(let start, _): self = .date(start)
        case .timed(let start, _): self = .instant(start.instant)
        }
    }

    /// A series has only one of the two kinds.
    package static func < (a: Self, b: Self) -> Bool {
        switch (a, b) {
        case (.date(let a), .date(let b)): a < b
        case (.instant(let a), .instant(let b)): a < b
        case (.date, .instant): true
        case (.instant, .date): false
        }
    }
}

/// How an event repeats, apart from dates that were changed one by one.
package struct Repeats: Sendable, Hashable {
    package enum Limit {
        /// Dates added or taken out.
        package static let dates = 2000
    }

    package let rule: RecurrenceRule?
    /// Dates that the rule doesn't give (`RDATE`).
    package let added: Set<OccurrenceKey>
    /// Dates taken out (`EXDATE`).
    package let removed: Set<OccurrenceKey>

    package init(rule: RecurrenceRule?, added: Set<OccurrenceKey> = [], removed: Set<OccurrenceKey> = []) {
        self.rule = rule
        self.added = added
        self.removed = removed
    }

    /// Reads the lines `RRULE`, `RDATE` and `EXDATE` of an event.
    /// - Parameter time: the event's own time, which says how to read them.
    package init(lines: [String], for time: EventTime) throws(RepeatError) {
        guard lines.count <= Limit.dates else { throw .tooLong }
        var rule: RecurrenceRule?
        var added: Set<OccurrenceKey> = [], removed: Set<OccurrenceKey> = []
        // Also those that are there already, because each is work.
        var dates = 0
        for line in lines {
            guard line.utf8.count <= 64 * 1024 else { throw .tooLong }
            guard let colon = line.firstIndex(of: ":") else { throw .malformed }
            let head = line[..<colon].split(separator: ";", omittingEmptySubsequences: false)
            let value = line[line.index(after: colon)...]
            dates += value.utf8.count { $0 == 0x2C } + 1
            guard dates <= 2 * Limit.dates else { throw .tooLong }
            switch head.first?.uppercased() {
            case "RRULE":
                // RFC 5545 advises against a second one, and nobody agrees on what it means.
                guard rule == nil, head.count == 1 else { throw .unsupported }
                rule = try RecurrenceRule(String(value))
            case "RDATE": added.formUnion(try Self.keys(value, parameters: head.dropFirst(), for: time))
            case "EXDATE": removed.formUnion(try Self.keys(value, parameters: head.dropFirst(), for: time))
            case "EXRULE": throw .unsupported
            default: throw .malformed
            }
            guard added.count <= Limit.dates, removed.count <= Limit.dates else { throw .tooLong }
        }
        self.init(rule: rule, added: added, removed: removed)
    }

    private static func keys(_ text: Substring, parameters: ArraySlice<Substring>, for time: EventTime) throws(RepeatError) -> [OccurrenceKey] {
        var zone: Zone?
        if case .timed(let start, _) = time.kind { zone = start.zone }
        for parameter in parameters {
            let pair = parameter.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { throw .malformed }
            switch pair[0].uppercased() {
            case "TZID":
                guard let named = Zone(String(pair[1])) else { throw .unsupported }
                zone = named
            case "VALUE": if pair[1].uppercased() == "PERIOD" { throw .unsupported }
            default: throw .unsupported
            }
        }
        var keys: [OccurrenceKey] = []
        for item in text.split(separator: ",", omittingEmptySubsequences: false) {
            switch (DateText(item), time.isAllDay) {
            case (.date(let date), true): keys.append(.date(date))
            case (.utc(let instant), false): keys.append(.instant(instant))
            case (.clock(let clock), false):
                guard let zone else { throw .malformed }
                keys.append(.instant(ZonedTime(clock, in: zone).instant))
            case (nil, _): throw .malformed
            default: throw .unsupported
            }
        }
        return keys
    }

    /// The lines for an event, always in the same order.
    package var lines: [String] {
        var lines = rule.map { ["RRULE:\($0)"] } ?? []
        for (name, keys) in [("RDATE", added), ("EXDATE", removed)] where !keys.isEmpty {
            var dates: [String] = [], moments: [String] = []
            for key in keys.sorted() {
                switch key {
                case .date(let date): dates.append("\(DateText.date(date))")
                case .instant(let instant): moments.append("\(DateText.utc(instant))")
                }
            }
            if !dates.isEmpty { lines.append("\(name);VALUE=DATE:\(dates.joined(separator: ","))") }
            if !moments.isEmpty { lines.append("\(name):\(moments.joined(separator: ","))") }
        }
        return lines
    }
}
