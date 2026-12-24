/// A day or a time as RFC 3339 and ISO 8601 write it: `2027-06-02`, `2027-06-02T09:00`, `2027-06-02T09:00:00.000+02:00`.
package struct InternetTime: Sendable, Equatable {
    package let date: CivilDate
    /// Nil for a day. Parts of a second are left out.
    package let time: CivilTime?
    /// Seconds ahead of UTC. Nil if the text doesn't say.
    package let offset: Int?

    /// Nil unless all of the text is one day or time.
    package init?(_ text: String) {
        guard text.utf8.count <= 40 else { return nil }
        let bytes = Array(text.utf8)
        guard bytes.count >= 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
              let year = Self.number(bytes[0..<4]), let month = Self.number(bytes[5..<7]), let day = Self.number(bytes[8..<10]),
              let date = CivilDate(year: year, month: month, day: day)
        else { return nil }
        self.date = date
        if bytes.count == 10 {
            (time, offset) = (nil, nil)
            return
        }
        guard bytes[10] == UInt8(ascii: "T"), let clock = Self.clock(bytes[11...]) else { return nil }
        guard let time = CivilTime(date: date, hour: clock.hour, minute: clock.minute, second: clock.second) else { return nil }
        self.time = time
        switch clock.rest.first {
        case nil: offset = nil
        case UInt8(ascii: "Z") where clock.rest.count == 1: offset = 0
        case let sign? where sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-"):
            let digits = clock.rest.dropFirst()
            guard digits.count == 5, let offset = Self.clock(digits), offset.hour <= 14, offset.minute < 60 else { return nil }
            let seconds = (offset.hour * 60 + offset.minute) * 60
            self.offset = sign == UInt8(ascii: "+") ? seconds : -seconds
        default: return nil
        }
    }

    /// The moment, if the text has a time and an offset.
    package var instant: Instant? {
        guard let time, let offset else { return nil }
        return Instant(secondsSince1970: time.secondsAsUTC - offset)
    }

    /// `09:00` as minutes after midnight. Also `24:00`, the end of the day.
    package static func minutes(_ text: String) -> Int? {
        let bytes = Array(text.utf8.prefix(6))
        guard bytes.count == 5, let clock = clock(bytes[...]), clock.minute < 60 else { return nil }
        let minutes = clock.hour * 60 + clock.minute
        return minutes <= 1440 ? minutes : nil
    }

    private static func clock(_ bytes: ArraySlice<UInt8>) -> (hour: Int, minute: Int, second: Int, rest: ArraySlice<UInt8>)? {
        let colon = UInt8(ascii: ":")
        guard bytes.count >= 5, bytes.dropFirst(2).first == colon, let hour = number(bytes.prefix(2)),
              let minute = number(bytes.dropFirst(3).prefix(2))
        else { return nil }
        var rest = bytes.dropFirst(5)
        guard rest.first == colon else { return (hour, minute, 0, rest) }
        guard rest.count >= 3, let second = number(rest.dropFirst().prefix(2)) else { return nil }
        rest = rest.dropFirst(3)
        if rest.first == UInt8(ascii: ".") {
            let digits = rest.dropFirst().prefix { 0x30...0x39 ~= $0 }
            guard !digits.isEmpty else { return nil }
            rest = rest.dropFirst(1 + digits.count)
        }
        return (hour, minute, second, rest)
    }

    private static func number(_ digits: ArraySlice<UInt8>) -> Int? {
        var value = 0
        for digit in digits {
            guard 0x30...0x39 ~= digit else { return nil }
            value = value * 10 + Int(digit - 0x30)
        }
        return value
    }

    /// Such as `2027-06-02T09:00:00+02:00`. Nil outside the years 1 to 9999.
    package static func text(_ instant: Instant, in zone: Zone) -> String? {
        guard let time = zone.civilTime(at: instant) else { return nil }
        // Until 1900 or so, offsets had seconds too. They are left out.
        let offset = zone.secondsFromUTC(at: instant) / 60
        func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
        return "\(time)\(offset < 0 ? "-" : "+")\(two(abs(offset) / 60)):\(two(abs(offset) % 60))"
    }
}
