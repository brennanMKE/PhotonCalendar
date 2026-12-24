/// Works out the dates of a rule, period by period: a day, week, month or year.
struct RuleDates {
    let rule: RecurrenceRule
    let first: CivilDate
    /// Days that may still be looked at. A rule that never matches would otherwise go on for millennia.
    private(set) var budget: Int

    private let work: WorkLimit?
    private var period: Int
    private var waiting: ArraySlice<CivilDate> = []
    private let last: Int

    static let defaultBudget = 150_000

    /// The dates after `first`, in order. `first` itself is always part of a series, so it isn't given.
    /// - Parameters:
    ///   - lower: dates before it may be left out. Ignored if the rule counts, because then they matter.
    ///   - upper: dates after it are left out.
    ///   - work: a limit for more than this rule.
    init(_ rule: RecurrenceRule, first: CivilDate, from lower: CivilDate, through upper: CivilDate, budget: Int = defaultBudget, work: WorkLimit? = nil) {
        self.rule = rule
        self.first = first
        self.budget = budget
        self.work = work
        last = upper.dayNumber
        period = 0
        if case .count = rule.end { return }
        // One period less than needed, since a period may begin after the first date's day.
        let days = lower.dayNumber - first.dayNumber
        let longest = switch rule.frequency { case .daily: 1; case .weekly: 7; case .monthly: 31; case .yearly: 366 }
        period = max(0, days / (longest * rule.interval) - 1)
    }

    mutating func next() throws(RepeatError) -> CivilDate? {
        while waiting.isEmpty {
            guard let days = daysOfPeriod(period) else { return nil }
            period += 1
            budget -= max(1, days.count)
            guard budget >= 0 else { throw .tooMuchWork }
            try work?.spend(max(1, days.count))
            var found = days.isEmpty ? [] : days.filter(matches)
            if found.isEmpty { continue }
            if !rule.positions.isEmpty {
                let chosen = Set(rule.positions.map { $0 > 0 ? $0 - 1 : found.count + $0 })
                found = found.enumerated().filter { chosen.contains($0.offset) }.map(\.element)
            }
            waiting = found.filter { $0 > first && $0.dayNumber <= last }[...]
        }
        return waiting.removeFirst()
    }

    /// Nil when the period starts after the last date.
    private func daysOfPeriod(_ index: Int) -> [CivilDate]? {
        let steps = index * rule.interval
        switch rule.frequency {
        case .daily:
            let number = first.dayNumber + steps
            return number > last ? nil : CivilDate(dayNumber: number).map { [$0] }
        case .weekly:
            let start = Self.startOfWeek(first, rule.weekStart) + steps * 7
            return start > last ? nil : (0..<7).compactMap { CivilDate(dayNumber: start + $0) }
        case .monthly:
            let month = first.year * 12 + first.month - 1 + steps
            guard let start = CivilDate(year: month / 12, month: month % 12 + 1, day: 1), start.dayNumber <= last else { return nil }
            if !rule.months.isEmpty, !rule.months.contains(start.month) { return [] }
            return days(ofMonth: start.month, year: start.year)
        case .yearly:
            let year = first.year + steps
            guard let start = CivilDate(year: year, month: 1, day: 1), start.dayNumber <= last else { return nil }
            // Without these two, whole months can be left out.
            let months = rule.namesDays && rule.weekNumbers.isEmpty && rule.yearDays.isEmpty && !rule.months.isEmpty ? rule.months
                : rule.namesDays ? Array(1...12) : [first.month]
            // Also those after the last date: BYSETPOS counts in the whole year.
            return months.flatMap { days(ofMonth: $0, year: year) }
        }
    }

    private func days(ofMonth month: Int, year: Int) -> [CivilDate] {
        (1...CivilDate.days(inMonth: month, of: year)).map { CivilDate(uncheckedYear: year, month: month, day: $0) }
    }

    private func matches(_ date: CivilDate) -> Bool {
        if !rule.months.isEmpty, !rule.months.contains(date.month) { return false }
        let namesDay = !(rule.weekNumbers.isEmpty && rule.yearDays.isEmpty && rule.monthDays.isEmpty && rule.days.isEmpty)
        guard namesDay else {
            // The first date says what is missing.
            switch rule.frequency {
            case .daily: return true
            case .weekly: return date.weekday == first.weekday
            case .monthly: return date.day == first.day
            case .yearly: return date.day == first.day && (!rule.months.isEmpty || date.month == first.month)
            }
        }
        if !rule.monthDays.isEmpty {
            let fromEnd = date.day - CivilDate.days(inMonth: date.month, of: date.year) - 1
            guard rule.monthDays.contains(date.day) || rule.monthDays.contains(fromEnd) else { return false }
        }
        if !rule.yearDays.isEmpty {
            let day = Self.dayOfYear(date)
            guard rule.yearDays.contains(day) || rule.yearDays.contains(day - Self.length(ofYear: date.year) - 1) else { return false }
        }
        if !rule.weekNumbers.isEmpty {
            let (week, count) = Self.week(of: date, startingOn: rule.weekStart)
            guard rule.weekNumbers.contains(week) || rule.weekNumbers.contains(week - count - 1) else { return false }
            if rule.days.isEmpty, rule.yearDays.isEmpty, rule.monthDays.isEmpty { return date.weekday == first.weekday }
        }
        return rule.days.isEmpty || rule.days.contains { matches(date, $0) }
    }

    private func matches(_ date: CivilDate, _ day: RecurrenceRule.Day) -> Bool {
        guard day.weekday == date.weekday else { return false }
        guard let ordinal = day.ordinal else { return true }
        let inMonth = rule.frequency == .monthly || !rule.months.isEmpty
        let position = inMonth ? date.day : Self.dayOfYear(date)
        let length = inMonth ? CivilDate.days(inMonth: date.month, of: date.year) : Self.length(ofYear: date.year)
        return ordinal > 0 ? (position - 1) / 7 + 1 == ordinal : (length - position) / 7 + 1 == -ordinal
    }

    private static func length(ofYear year: Int) -> Int { CivilDate.isLeap(year) ? 366 : 365 }

    private static func dayOfYear(_ date: CivilDate) -> Int { date.dayNumber - firstDay(of: date.year) + 1 }

    /// The number of 1 January, also for the years just outside the range.
    private static func firstDay(of year: Int) -> Int {
        let y = year - 1
        return y * 365 + y / 4 - y / 100 + y / 400 - 719_162
    }

    /// The number of the day on which the week of `date` starts.
    private static func startOfWeek(_ date: CivilDate, _ weekStart: Weekday) -> Int { startOfWeek(date.dayNumber, weekStart) }

    private static func startOfWeek(_ day: Int, _ weekStart: Weekday) -> Int {
        day - (((day + 3 - weekStart.rawValue) % 7) + 7) % 7
    }

    /// Week 1 is the first with at least four days in the year. The week can belong to the year before or after.
    private static func week(of date: CivilDate, startingOn weekStart: Weekday) -> (number: Int, count: Int) {
        // The week that has 4 January in it.
        func firstWeek(_ year: Int) -> Int { startOfWeek(firstDay(of: year) + 3, weekStart) }
        var year = date.year
        if date.dayNumber < firstWeek(year) { year -= 1 } else if date.dayNumber >= firstWeek(year + 1) { year += 1 }
        let start = firstWeek(year)
        return ((date.dayNumber - start) / 7 + 1, (firstWeek(year + 1) - start) / 7)
    }
}
