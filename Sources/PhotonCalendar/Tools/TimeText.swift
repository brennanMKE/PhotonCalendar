import CalendarCore

/// Times as agents write and read them.
enum TimeText {
    /// Reads `2027-06-02`, `2027-06-02T09:00`, or with seconds, and with `Z` or an offset such as `+02:00`.
    ///
    /// - Parameters:
    ///   - zone: for a text without an offset.
    ///   - isEnd: a day then means its end, so that a range from a day to the same day is that whole day.
    static func instant(_ text: String, in zone: Zone, isEnd: Bool) -> Instant? {
        guard let written = InternetTime(text) else { return nil }
        if let instant = written.instant { return instant }
        if let time = written.time { return ZonedTime(time, in: zone).instant }
        guard let date = isEnd ? written.date.adding(days: 1) : written.date else { return nil }
        return CivilTime(date: date, hour: 0, minute: 0).map { ZonedTime($0, in: zone).instant }
    }

    static func text(_ instant: Instant, in zone: Zone) -> String { InternetTime.text(instant, in: zone) ?? "unknown" }

    static func name(_ day: Weekday) -> StaticString {
        switch day {
        case .monday: "Monday"
        case .tuesday: "Tuesday"
        case .wednesday: "Wednesday"
        case .thursday: "Thursday"
        case .friday: "Friday"
        case .saturday: "Saturday"
        case .sunday: "Sunday"
        }
    }
}
