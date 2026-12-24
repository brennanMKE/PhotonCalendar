// The only file here that may import Foundation, for its time zone data (scripts/check_rules.py).
import Foundation

/// A time zone from the IANA database, such as `Europe/Berlin`.
package struct Zone: Sendable, Hashable, CustomStringConvertible {
    package let name: String
    private let data: TimeZone

    package static let utc = Zone("UTC")!
    /// The one that this computer uses.
    package static var current: Zone { Zone(TimeZone.current.identifier) ?? .utc }

    /// Nil if the system doesn't know the zone. Abbreviations such as `PST` and offsets such as `GMT+2` are
    /// refused, because they don't say when summer time starts.
    package init?(_ name: String) {
        guard name.utf8.count <= 64, name == "UTC" || name.utf8.contains(UInt8(ascii: "/")),
              name.utf8.allSatisfy({ byte in
                  switch byte {
                  case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2B, 0x2D, 0x2F, 0x5F: true
                  default: false
                  }
              }),
              let data = TimeZone(identifier: name)
        else { return nil }
        self.name = name
        self.data = data
    }

    /// Whether the system has data about time zones, by a few dates that are known. Without it a zone may be missing, or
    /// be taken for UTC, and then every time would be wrong.
    package static func hasData(offset: (_ zone: String, Instant) -> Int? = { Zone($0)?.secondsFromUTC(at: $1) }) -> Bool {
        // 2026-01-15 and 2026-07-15, noon in UTC.
        let winter = Instant(secondsSince1970: 1_768_478_400), summer = Instant(secondsSince1970: 1_784_116_800)
        return [("Europe/Berlin", 3600, 7200), ("America/Los_Angeles", -28_800, -25_200), ("Asia/Kolkata", 19_800, 19_800)].allSatisfy { zone, one, other in
            offset(zone, winter) == one && offset(zone, summer) == other
        }
    }

    package func secondsFromUTC(at instant: Instant) -> Int {
        data.secondsFromGMT(for: Date(timeIntervalSince1970: Double(instant.secondsSince1970)))
    }

    /// What a clock there shows. Nil outside the years 1 to 9999.
    package func civilTime(at instant: Instant) -> CivilTime? {
        // Far away from those years, adding the offset could overflow.
        guard abs(instant.secondsSince1970 / 86_400) < 4_000_000 else { return nil }
        return CivilTime(secondsAsUTC: instant.secondsSince1970 + secondsFromUTC(at: instant))
    }

    /// When a clock there shows `time`.
    package func reading(of time: CivilTime) -> Reading {
        let seconds = time.secondsAsUTC
        // Offsets are between -12 and +14 hours, so these two lie before and after any change that matters.
        let before = secondsFromUTC(at: Instant(secondsSince1970: seconds - 86_400))
        let after = secondsFromUTC(at: Instant(secondsSince1970: seconds + 86_400))
        var found: [Instant] = []
        for offset in before == after ? [before] : [before, after] {
            let instant = Instant(secondsSince1970: seconds - offset)
            if secondsFromUTC(at: instant) == offset { found.append(instant) }
        }
        found.sort()
        switch found.count {
        case 0: return .skipped(Instant(secondsSince1970: seconds - before))
        case 1: return .once(found[0])
        default: return .twice(found[0], found[1])
        }
    }

    package enum Reading: Sendable, Hashable {
        case once(Instant)
        /// The clocks were put back, so the time comes twice.
        case twice(Instant, Instant)
        /// The clocks were put forward, so the time doesn't exist. This is when it would have been without the
        /// change, as in RFC 5545 section 3.3.5.
        case skipped(Instant)
    }

    package static func == (a: Self, b: Self) -> Bool { a.name == b.name }
    package func hash(into hasher: inout Hasher) { hasher.combine(name) }
    package var description: String { name }
}
