import CalendarCore

/// Times as agents write and read them.
enum TimeText {
    /// Reads `2027-06-02`, `2027-06-02T09:00`, or with seconds, and with `Z` or an offset such as `+02:00`.
    ///
    /// - Parameters:
    ///   - zone: for a text without an offset.
    ///   - isEnd: a day then means its end, so that a range from a day to the same day is that whole day.
    static func instant(_ text: String, in zone: Zone, isEnd: Bool) -> Instant? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
              let year = number(bytes[0..<4]), let month = number(bytes[5..<7]), let day = number(bytes[8..<10]),
              let date = CivilDate(year: year, month: month, day: day)
        else { return nil }
        if bytes.count == 10 {
            guard let date = isEnd ? date.adding(days: 1) : date else { return nil }
            return CivilTime(date: date, hour: 0, minute: 0).map { ZonedTime($0, in: zone).instant }
        }
        guard bytes[10] == UInt8(ascii: "T"), let clock = clock(bytes[11...]) else { return nil }
        guard let time = CivilTime(date: date, hour: clock.hour, minute: clock.minute, second: clock.second) else { return nil }
        switch clock.rest.first {
        case nil: return ZonedTime(time, in: zone).instant
        case UInt8(ascii: "Z") where clock.rest.count == 1: return ZonedTime(time, in: .utc).instant
        case let sign? where sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-"):
            guard let offset = self.clock(clock.rest.dropFirst()), offset.rest.isEmpty, offset.second == 0, offset.hour <= 14, offset.minute < 60
            else { return nil }
            let seconds = (offset.hour * 60 + offset.minute) * 60
            let utc = ZonedTime(time, in: .utc).instant.secondsSince1970
            return Instant(secondsSince1970: sign == UInt8(ascii: "+") ? utc - seconds : utc + seconds)
        default: return nil
        }
    }

    /// Minutes after midnight for `09:00`. Also `24:00`, the end of the day.
    static func minutes(_ text: String) -> Int? {
        let bytes = Array(text.utf8)
        guard bytes.count == 5, let clock = clock(bytes[...]), clock.rest.isEmpty, clock.minute < 60 else { return nil }
        let minutes = clock.hour * 60 + clock.minute
        return minutes <= 1440 ? minutes : nil
    }

    private static func clock(_ bytes: ArraySlice<UInt8>) -> (hour: Int, minute: Int, second: Int, rest: ArraySlice<UInt8>)? {
        let colon = UInt8(ascii: ":")
        guard bytes.count >= 5, bytes.dropFirst(2).first == colon, let hour = number(bytes.prefix(2)),
              let minute = number(bytes.dropFirst(3).prefix(2))
        else { return nil }
        let rest = bytes.dropFirst(5)
        guard rest.first == colon else { return (hour, minute, 0, rest) }
        guard rest.count >= 3, let second = number(rest.dropFirst().prefix(2)) else { return nil }
        return (hour, minute, second, rest.dropFirst(3))
    }

    private static func number(_ digits: ArraySlice<UInt8>) -> Int? {
        var value = 0
        for digit in digits {
            guard (0x30...0x39).contains(digit) else { return nil }
            value = value * 10 + Int(digit - 0x30)
        }
        return value
    }

    /// Such as `2027-06-02T09:00:00+02:00`.
    static func text(_ instant: Instant, in zone: Zone) -> String {
        guard let time = zone.civilTime(at: instant) else { return "unknown" }
        let offset = zone.secondsFromUTC(at: instant) / 60
        func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
        return "\(time)\(offset < 0 ? "-" : "+")\(two(abs(offset) / 60)):\(two(abs(offset) % 60))"
    }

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
