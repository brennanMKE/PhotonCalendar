/// How an event repeats: an `RRULE` of RFC 5545 section 3.3.10.
///
/// Rules for hours, minutes and seconds aren't supported. The event is then reported as unreadable, never as
/// free time.
package struct RecurrenceRule: Sendable, Hashable, CustomStringConvertible {
    package enum Frequency: String, Sendable { case daily = "DAILY", weekly = "WEEKLY", monthly = "MONTHLY", yearly = "YEARLY" }

    package enum End: Sendable, Hashable {
        case never
        /// Counts the first date too, and dates that were taken out later.
        case count(Int)
        /// The last possible date. A time that starts on it is part of the series.
        case date(CivilDate)
        /// The last possible moment.
        case instant(Instant)
    }

    /// A weekday. With an ordinal it's only the first (1), second (2) or last (-1) in the month or year.
    package struct Day: Sendable, Hashable {
        package let ordinal: Int?
        package let weekday: Weekday

        package init(_ weekday: Weekday, ordinal: Int? = nil) {
            self.weekday = weekday
            self.ordinal = ordinal
        }
    }

    package private(set) var frequency: Frequency
    package private(set) var interval = 1
    package internal(set) var end = End.never
    package private(set) var months: [Int] = []
    package private(set) var weekNumbers: [Int] = []
    package private(set) var yearDays: [Int] = []
    package private(set) var monthDays: [Int] = []
    package private(set) var days: [Day] = []
    package private(set) var positions: [Int] = []
    package private(set) var weekStart = Weekday.monday

    /// - Parameter text: with or without `RRULE:` in front.
    package init(_ text: String) throws(RepeatError) {
        guard text.utf8.count <= 4096 else { throw .tooLong }
        let upper = text.uppercased()
        let body = upper.hasPrefix("RRULE:") ? upper.dropFirst(6) : upper[...]
        var parts: [Substring: Substring] = [:]
        for part in body.split(separator: ";", omittingEmptySubsequences: false) {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, parts.updateValue(pair[1], forKey: pair[0]) == nil else { throw .malformed }
        }
        guard let frequency = parts.removeValue(forKey: "FREQ") else { throw .malformed }
        switch frequency {
        case "HOURLY", "MINUTELY", "SECONDLY": throw .unsupported
        default:
            guard let known = Frequency(rawValue: String(frequency)) else { throw .malformed }
            self.frequency = known
        }
        for (name, value) in parts {
            switch name {
            case "INTERVAL":
                guard let number = Self.number(value), 1...100_000 ~= number else { throw .malformed }
                interval = number
            case "COUNT":
                guard parts["UNTIL"] == nil, let number = Self.number(value), number >= 1 else { throw .malformed }
                end = .count(number)
            case "UNTIL":
                switch DateText(value) {
                case .date(let date): end = .date(date)
                case .utc(let instant): end = .instant(instant)
                // It would need the event's zone, and RFC 5545 doesn't allow it.
                case .clock: throw .unsupported
                case nil: throw .malformed
                }
            case "WKST":
                guard let day = Self.weekday(value) else { throw .malformed }
                weekStart = day
            case "BYMONTH": months = try Self.numbers(value, 1...12, negative: false)
            case "BYWEEKNO": weekNumbers = try Self.numbers(value, 1...53)
            case "BYYEARDAY": yearDays = try Self.numbers(value, 1...366)
            case "BYMONTHDAY": monthDays = try Self.numbers(value, 1...31)
            case "BYSETPOS": positions = try Self.numbers(value, 1...366)
            case "BYDAY":
                for item in value.split(separator: ",", omittingEmptySubsequences: false) {
                    guard let weekday = Self.weekday(item.suffix(2)) else { throw .malformed }
                    let ordinal = item.dropLast(2)
                    if ordinal.isEmpty {
                        days.append(Day(weekday))
                    } else {
                        guard let number = Self.number(ordinal, signed: true), 1...53 ~= abs(number) else { throw .malformed }
                        days.append(Day(weekday, ordinal: number))
                    }
                }
                guard Set(days).count == days.count else { throw .malformed }
            case "BYHOUR", "BYMINUTE", "BYSECOND", "RSCALE", "SKIP": throw .unsupported
            default: throw .malformed
            }
        }
        try checkCombination()
    }

    /// What section 3.3.10 rules out.
    private func checkCombination() throws(RepeatError) {
        if days.contains(where: { $0.ordinal != nil }) {
            guard frequency == .monthly || frequency == .yearly, weekNumbers.isEmpty else { throw .malformed }
        }
        guard weekNumbers.isEmpty || frequency == .yearly, yearDays.isEmpty || frequency == .yearly,
              monthDays.isEmpty || frequency != .weekly
        else { throw .malformed }
        if !positions.isEmpty {
            guard !(months.isEmpty && weekNumbers.isEmpty && yearDays.isEmpty && monthDays.isEmpty && days.isEmpty) else { throw .malformed }
        }
    }

    /// Whether it says itself on which days it falls, and doesn't only take that from the first date.
    var namesDays: Bool {
        !(months.isEmpty && weekNumbers.isEmpty && yearDays.isEmpty && monthDays.isEmpty && days.isEmpty)
    }

    /// Has more than a frequency, an interval, days of the week and an end.
    package var isUnusual: Bool {
        !(months.isEmpty && weekNumbers.isEmpty && yearDays.isEmpty && monthDays.isEmpty && positions.isEmpty) || days.contains { $0.ordinal != nil }
            || (!days.isEmpty && frequency != .weekly) || (weekStart != .monday && interval > 1)
    }

    func ending(_ end: End) -> RecurrenceRule {
        var copy = self
        copy.end = end
        return copy
    }

    /// As in RFC 5545, without `RRULE:`.
    package var description: String {
        var parts = ["FREQ=\(frequency.rawValue)"]
        switch end {
        case .never: break
        case .count(let count): parts.append("COUNT=\(count)")
        case .date(let date): parts.append("UNTIL=\(DateText.date(date))")
        case .instant(let instant): parts.append("UNTIL=\(DateText.utc(instant))")
        }
        if interval != 1 { parts.append("INTERVAL=\(interval)") }
        for (name, list) in [("BYMONTH", months), ("BYWEEKNO", weekNumbers), ("BYYEARDAY", yearDays), ("BYMONTHDAY", monthDays)]
        where !list.isEmpty {
            parts.append("\(name)=\(list.map(String.init).joined(separator: ","))")
        }
        if !days.isEmpty {
            parts.append("BYDAY=" + days.map { "\($0.ordinal.map(String.init) ?? "")\(Self.weekdays[$0.weekday.rawValue])" }.joined(separator: ","))
        }
        if !positions.isEmpty { parts.append("BYSETPOS=\(positions.map(String.init).joined(separator: ","))") }
        if weekStart != .monday { parts.append("WKST=\(Self.weekdays[weekStart.rawValue])") }
        return parts.joined(separator: ";")
    }

    private static let weekdays = ["MO", "TU", "WE", "TH", "FR", "SA", "SU"]

    private static func weekday(_ text: Substring) -> Weekday? {
        weekdays.firstIndex { $0 == text }.flatMap(Weekday.init)
    }

    /// At most nine digits.
    private static func number(_ text: Substring, signed: Bool = false) -> Int? {
        let digits = signed && (text.first == "-" || text.first == "+") ? text.dropFirst() : text
        guard 1...9 ~= digits.utf8.count, digits.utf8.allSatisfy({ 0x30...0x39 ~= $0 }) else { return nil }
        return Int(text)
    }

    private static func numbers(_ text: Substring, _ range: ClosedRange<Int>, negative: Bool = true) throws(RepeatError) -> [Int] {
        var found: [Int] = []
        for item in text.split(separator: ",", omittingEmptySubsequences: false) {
            guard let number = number(item, signed: negative), range ~= abs(number), !found.contains(number) else { throw .malformed }
            found.append(number)
        }
        return found.sorted()
    }
}

/// Why a repeating event can't be worked out. Whoever gets it must not take the time for free.
package enum RepeatError: Error, Sendable, Equatable {
    case malformed
    /// Allowed by RFC 5545, but not supported here.
    case unsupported
    case tooLong
    /// The rule needs more work than allowed.
    case tooMuchWork
    /// The date isn't part of the series.
    case noSuchDate
    /// The rule doesn't fit the new date, so a new rule has to be given.
    case needsNewRule
}

/// A date or time as iCalendar writes it.
enum DateText: Equatable, CustomStringConvertible {
    case date(CivilDate)
    case clock(CivilTime)
    case utc(Instant)

    init?(_ text: some StringProtocol) {
        var bytes = Array(text.utf8.prefix(17))
        let isUTC = bytes.last == UInt8(ascii: "Z")
        if isUTC { bytes.removeLast() }
        func number(_ range: Range<Int>) -> Int? {
            bytes[range].reduce(0) { sum, byte in 0x30...0x39 ~= byte ? sum.map { $0 * 10 + Int(byte - 0x30) } : nil }
        }
        guard bytes.count == 8 || bytes.count == 15,
              let year = number(0..<4), let month = number(4..<6), let day = number(6..<8),
              let date = CivilDate(year: year, month: month, day: day)
        else { return nil }
        if bytes.count == 8 {
            guard !isUTC else { return nil }
            self = .date(date)
            return
        }
        guard bytes[8] == UInt8(ascii: "T"), let hour = number(9..<11), let minute = number(11..<13), let second = number(13..<15),
              let time = CivilTime(date: date, hour: hour, minute: minute, second: second)
        else { return nil }
        self = isUTC ? .utc(Instant(secondsSince1970: time.secondsAsUTC)) : .clock(time)
    }

    var description: String {
        switch self {
        case .date(let date): Self.compact(date.description)
        case .clock(let time): Self.compact(time.description)
        case .utc(let instant): (CivilTime(secondsAsUTC: instant.secondsSince1970).map { Self.compact($0.description) } ?? "99991231T235959") + "Z"
        }
    }

    private static func compact(_ text: String) -> String { text.filter { $0 != "-" && $0 != ":" } }
}
