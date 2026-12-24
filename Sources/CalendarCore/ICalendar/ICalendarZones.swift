/// Which zone the `TZID`s in an iCalendar object mean.
///
/// 1. A name from the IANA database, also at the end of a longer one such as `/mozilla.org/20070129_1/Europe/Berlin`.
/// 2. A name that Windows uses.
/// 3. Otherwise the object's own `VTIMEZONE` says what the offset is at a time. Then the moment is right, but the zone isn't
///    known, so the dates of a series can't be worked out.
struct ICalendarZones {
    enum Found {
        case zone(Zone)
        /// Only described in the object itself.
        case described(ICalendar.Component)
    }

    private let components: [ICalendar.Component]
    private let work: WorkLimit

    init(_ root: ICalendar.Component, work: WorkLimit = WorkLimit()) {
        components = root.components.filter { $0.name == "VTIMEZONE" }
        self.work = work
    }

    func zone(_ name: String) throws(ICalendarError) -> Found {
        if let zone = Self.known(name) { return .zone(zone) }
        for component in components {
            do { try work.spend(1 + component.properties.count) } catch { throw .unsupported }
            guard try component.value("TZID") == name else { continue }
            if let place = try component.value("X-LIC-LOCATION"), let zone = Self.known(place) { return .zone(zone) }
            return .described(component)
        }
        throw .malformed
    }

    static func known(_ name: String) -> Zone? {
        if ["UTC", "GMT", "Z", "Etc/UTC"].contains(name) { return .utc }
        if let zone = Zone(name) { return zone }
        if let windows = windowsNames[name] { return Zone(windows) }
        guard name.hasPrefix("/") else { return nil }
        let parts = name.split(separator: "/")
        for count in [3, 2] where parts.count > count {
            if let zone = Zone(parts.suffix(count).joined(separator: "/")) { return zone }
        }
        return nil
    }

    /// The moment at which a clock shows `time`, by the rules in a `VTIMEZONE`.
    func instant(of time: CivilTime, in component: ICalendar.Component) throws(ICalendarError) -> Instant {
        // Each part says when its offset begins, on the clock before it.
        var latest: (start: Int, offset: Int)?, earliest: (start: Int, offset: Int)?
        let seconds = time.secondsAsUTC
        for part in component.components {
            // Everything is read again for each time, whether it means something or not. A date has at least eight characters.
            do { try work.spend(10 + part.properties.reduce(0) { $0 + 1 + $1.line.utf8.count / 8 }) } catch { throw .unsupported }
            guard part.name == "STANDARD" || part.name == "DAYLIGHT" else { continue }
            guard case .clock(let start)? = try part.value("DTSTART").flatMap({ DateText($0) }), let before = try part.value("TZOFFSETFROM").flatMap(Self.offset),
                  let after = try part.value("TZOFFSETTO").flatMap(Self.offset)
            else { throw .malformed }
            if earliest.map({ start.secondsAsUTC < $0.start }) ?? true { earliest = (start.secondsAsUTC, before) }
            // As if the clock showed UTC, because only times on the clock are compared.
            let first = ZonedTime(start, in: .utc)
            guard let moment = EventTime.timed(start: first, end: first), let range = TimeSpan(
                from: Instant(secondsSince1970: seconds - 800 * 86_400), to: Instant(secondsSince1970: seconds + 1))
            else { throw .malformed }
            var starts = [start.secondsAsUTC]
            do {
                let lines = part.all("RRULE").map(\.line) + part.all("RDATE").map(\.line)
                starts += try Series(time: moment, repeats: Repeats(lines: lines, for: moment)).occurrences(in: range, daysIn: .utc, limit: 100, work: work).items
                    .map { $0.time.span(daysIn: .utc).start.secondsSince1970 }
            } catch { throw .unsupported }
            // A time that is skipped still has the offset before (RFC 5545 section 3.3.5).
            let skipped = max(0, after - before)
            for start in starts where start + skipped <= seconds && start > latest?.start ?? .min { latest = (start, after) }
        }
        guard let offset = latest?.offset ?? earliest?.offset else { throw .malformed }
        return Instant(secondsSince1970: seconds - offset)
    }

    /// Such as `+0200` or `-033000`, in seconds.
    private static func offset(_ text: String) -> Int? {
        let digits = text.utf8.dropFirst().map { Int($0) - 0x30 }
        guard text.first == "+" || text.first == "-", digits.count == 4 || digits.count == 6, digits.allSatisfy({ 0...9 ~= $0 }) else { return nil }
        let hours = digits[0] * 10 + digits[1], minutes = digits[2] * 10 + digits[3], seconds = digits.count == 6 ? digits[4] * 10 + digits[5] : 0
        guard hours < 24, minutes < 60, seconds < 60 else { return nil }
        return (text.first == "-" ? -1 : 1) * (hours * 3600 + minutes * 60 + seconds)
    }

    // MARK: Writing

    /// A change of a zone's offset.
    private struct Change {
        /// On the clock before it.
        let start: CivilTime
        let before: Int, after: Int

        /// Such as the last Sunday (-1) or the second one (2) of a month.
        var ordinals: Set<Int> {
            let day = start.date.day, last = CivilDate.days(inMonth: start.date.month, of: start.date.year)
            return day + 7 > last ? [(day - 1) / 7 + 1, -1] : [(day - 1) / 7 + 1]
        }
        func isLike(_ other: Change) -> Bool {
            before == other.before && after == other.after && start.date.month == other.start.date.month && start.date.weekday == other.start.date.weekday
                && (start.hour, start.minute, start.second) == (other.start.hour, other.start.minute, other.start.second)
        }
    }

    /// The `VTIMEZONE` that has to come with times in a zone. RFC 5545 wants the rules in the object itself.
    ///
    /// It is right from the year before `year` on. If the zone has no simple rule, for eleven years.
    static func component(for zone: Zone, from year: Int) -> ICalendar.Component {
        // It comes from a server, so it can be any number.
        let year = min(max(year, 1), 9999), years = max(1, year - 1)...min(9999, year + 10)
        var changes: [Change] = []
        var instant = ZonedTime(CivilTime(date: CivilDate(uncheckedYear: years.lowerBound, month: 1, day: 1), hour: 0, minute: 0)!, in: zone).instant.secondsSince1970
        let end = ZonedTime(CivilTime(date: CivilDate(uncheckedYear: years.upperBound, month: 12, day: 31), hour: 0, minute: 0)!, in: zone).instant.secondsSince1970
        func offset(_ instant: Int) -> Int { zone.secondsFromUTC(at: Instant(secondsSince1970: instant)) }
        let first = offset(instant)
        while instant < end {
            let next = instant + 86_400, before = offset(instant), after = offset(next)
            if before != after {
                var (low, high) = (instant, next)
                while high - low > 1 {
                    let middle = (low + high) / 2
                    if offset(middle) == before { low = middle } else { high = middle }
                }
                if let start = CivilTime(secondsAsUTC: high + before) { changes.append(Change(start: start, before: before, after: after)) }
            }
            instant = next
        }

        var component = ICalendar.Component(name: "VTIMEZONE", properties: [.init("TZID", zone.name)])
        func add(_ change: Change, rule: String? = nil) {
            component.components.append(.init(name: change.after > change.before ? "DAYLIGHT" : "STANDARD", properties: [
                .init("DTSTART", "\(DateText.clock(change.start))"), .init("TZOFFSETFROM", text(change.before)), .init("TZOFFSETTO", text(change.after)),
            ] + (rule.map { [.init("RRULE", $0)] } ?? [])))
        }
        // The same two changes each year.
        if changes.count == 2 * years.count, let (a, b) = Optional((changes[0], changes[1])),
           let ordinalA = ordinal(of: a, in: stride(from: 0, to: changes.count, by: 2).map { changes[$0] }),
           let ordinalB = ordinal(of: b, in: stride(from: 1, to: changes.count, by: 2).map { changes[$0] }) {
            for (change, ordinal) in [(a, ordinalA), (b, ordinalB)] {
                let day = ["MO", "TU", "WE", "TH", "FR", "SA", "SU"][change.start.date.weekday.rawValue]
                add(change, rule: "FREQ=YEARLY;BYMONTH=\(change.start.date.month);BYDAY=\(ordinal)\(day)")
            }
        } else {
            let long = CivilTime(date: CivilDate(uncheckedYear: 1, month: 1, day: 1), hour: 0, minute: 0)!
            add(Change(start: changes.isEmpty ? long : min(long, changes[0].start), before: first, after: first))
            for change in changes { add(change) }
        }
        return component
    }

    private static func ordinal(of change: Change, in all: [Change]) -> Int? {
        guard all.allSatisfy({ $0.isLike(change) }) else { return nil }
        let common = all.reduce(change.ordinals) { $0.intersection($1.ordinals) }
        return common.contains(-1) ? -1 : common.min()
    }

    private static func text(_ offset: Int) -> String {
        func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
        let seconds = abs(offset)
        return (offset < 0 ? "-" : "+") + two(seconds / 3600) + two(seconds / 60 % 60) + (seconds % 60 == 0 ? "" : two(seconds % 60))
    }

    // MARK: Windows

    /// From Unicode's CLDR, `windowsZones.xml`, for the world as a whole.
    private static let windowsNames: [String: String] = [
        // New in 2026.
        "Alberta Standard Time": "America/Edmonton", "British Columbia Standard Time": "America/Vancouver", "Manitoba Standard Time": "America/Winnipeg",
        "Yukon Standard Time": "America/Whitehorse",
        "Dateline Standard Time": "Etc/GMT+12", "UTC-11": "Etc/GMT+11", "Aleutian Standard Time": "America/Adak", "Hawaiian Standard Time": "Pacific/Honolulu",
        "Marquesas Standard Time": "Pacific/Marquesas", "Alaskan Standard Time": "America/Anchorage", "UTC-09": "Etc/GMT+9",
        "Pacific Standard Time (Mexico)": "America/Tijuana", "UTC-08": "Etc/GMT+8", "Pacific Standard Time": "America/Los_Angeles",
        "US Mountain Standard Time": "America/Phoenix", "Mountain Standard Time (Mexico)": "America/Mazatlan", "Mountain Standard Time": "America/Denver",
        "Central America Standard Time": "America/Guatemala", "Central Standard Time": "America/Chicago", "Easter Island Standard Time": "Pacific/Easter",
        "Central Standard Time (Mexico)": "America/Mexico_City", "Canada Central Standard Time": "America/Regina", "SA Pacific Standard Time": "America/Bogota",
        "Eastern Standard Time (Mexico)": "America/Cancun", "Eastern Standard Time": "America/New_York", "Haiti Standard Time": "America/Port-au-Prince",
        "Cuba Standard Time": "America/Havana", "US Eastern Standard Time": "America/Indiana/Indianapolis", "Turks And Caicos Standard Time": "America/Grand_Turk",
        "Paraguay Standard Time": "America/Asuncion", "Atlantic Standard Time": "America/Halifax", "Venezuela Standard Time": "America/Caracas",
        "Central Brazilian Standard Time": "America/Cuiaba", "SA Western Standard Time": "America/La_Paz", "Pacific SA Standard Time": "America/Santiago",
        "Newfoundland Standard Time": "America/St_Johns", "Tocantins Standard Time": "America/Araguaina", "E. South America Standard Time": "America/Sao_Paulo",
        "SA Eastern Standard Time": "America/Cayenne", "Argentina Standard Time": "America/Argentina/Buenos_Aires", "Montevideo Standard Time": "America/Montevideo",
        "Magallanes Standard Time": "America/Punta_Arenas", "Saint Pierre Standard Time": "America/Miquelon", "Bahia Standard Time": "America/Bahia",
        "UTC-02": "Etc/GMT+2", "Greenland Standard Time": "America/Godthab", "Azores Standard Time": "Atlantic/Azores", "Cape Verde Standard Time": "Atlantic/Cape_Verde",
        "GMT Standard Time": "Europe/London", "Greenwich Standard Time": "Atlantic/Reykjavik", "Sao Tome Standard Time": "Africa/Sao_Tome",
        "Morocco Standard Time": "Africa/Casablanca", "W. Europe Standard Time": "Europe/Berlin", "Central Europe Standard Time": "Europe/Budapest",
        "Romance Standard Time": "Europe/Paris", "Central European Standard Time": "Europe/Warsaw", "W. Central Africa Standard Time": "Africa/Lagos",
        "Jordan Standard Time": "Asia/Amman", "GTB Standard Time": "Europe/Bucharest", "Middle East Standard Time": "Asia/Beirut", "Egypt Standard Time": "Africa/Cairo",
        "E. Europe Standard Time": "Europe/Chisinau", "Syria Standard Time": "Asia/Damascus", "West Bank Standard Time": "Asia/Hebron",
        "South Africa Standard Time": "Africa/Johannesburg", "FLE Standard Time": "Europe/Kiev", "Israel Standard Time": "Asia/Jerusalem",
        "South Sudan Standard Time": "Africa/Juba", "Kaliningrad Standard Time": "Europe/Kaliningrad", "Sudan Standard Time": "Africa/Khartoum",
        "Libya Standard Time": "Africa/Tripoli", "Namibia Standard Time": "Africa/Windhoek", "Arabic Standard Time": "Asia/Baghdad", "Turkey Standard Time": "Europe/Istanbul",
        "Arab Standard Time": "Asia/Riyadh", "Belarus Standard Time": "Europe/Minsk", "Russian Standard Time": "Europe/Moscow", "E. Africa Standard Time": "Africa/Nairobi",
        "Iran Standard Time": "Asia/Tehran", "Arabian Standard Time": "Asia/Dubai", "Astrakhan Standard Time": "Europe/Astrakhan", "Azerbaijan Standard Time": "Asia/Baku",
        "Russia Time Zone 3": "Europe/Samara", "Mauritius Standard Time": "Indian/Mauritius", "Saratov Standard Time": "Europe/Saratov",
        "Georgian Standard Time": "Asia/Tbilisi", "Volgograd Standard Time": "Europe/Volgograd", "Caucasus Standard Time": "Asia/Yerevan",
        "Afghanistan Standard Time": "Asia/Kabul", "West Asia Standard Time": "Asia/Tashkent", "Ekaterinburg Standard Time": "Asia/Yekaterinburg",
        "Pakistan Standard Time": "Asia/Karachi", "Qyzylorda Standard Time": "Asia/Qyzylorda", "India Standard Time": "Asia/Calcutta",
        "Sri Lanka Standard Time": "Asia/Colombo", "Nepal Standard Time": "Asia/Katmandu", "Central Asia Standard Time": "Asia/Bishkek",
        "Bangladesh Standard Time": "Asia/Dhaka", "Omsk Standard Time": "Asia/Omsk", "Myanmar Standard Time": "Asia/Rangoon", "SE Asia Standard Time": "Asia/Bangkok",
        "Altai Standard Time": "Asia/Barnaul", "W. Mongolia Standard Time": "Asia/Hovd", "North Asia Standard Time": "Asia/Krasnoyarsk",
        "N. Central Asia Standard Time": "Asia/Novosibirsk", "Tomsk Standard Time": "Asia/Tomsk", "China Standard Time": "Asia/Shanghai",
        "North Asia East Standard Time": "Asia/Irkutsk", "Singapore Standard Time": "Asia/Singapore", "W. Australia Standard Time": "Australia/Perth",
        "Taipei Standard Time": "Asia/Taipei", "Ulaanbaatar Standard Time": "Asia/Ulaanbaatar", "Aus Central W. Standard Time": "Australia/Eucla",
        "Transbaikal Standard Time": "Asia/Chita", "Tokyo Standard Time": "Asia/Tokyo", "North Korea Standard Time": "Asia/Pyongyang", "Korea Standard Time": "Asia/Seoul",
        "Yakutsk Standard Time": "Asia/Yakutsk", "Cen. Australia Standard Time": "Australia/Adelaide", "AUS Central Standard Time": "Australia/Darwin",
        "E. Australia Standard Time": "Australia/Brisbane", "AUS Eastern Standard Time": "Australia/Sydney", "West Pacific Standard Time": "Pacific/Port_Moresby",
        "Tasmania Standard Time": "Australia/Hobart", "Vladivostok Standard Time": "Asia/Vladivostok", "Lord Howe Standard Time": "Australia/Lord_Howe",
        "Bougainville Standard Time": "Pacific/Bougainville", "Russia Time Zone 10": "Asia/Srednekolymsk", "Magadan Standard Time": "Asia/Magadan",
        "Norfolk Standard Time": "Pacific/Norfolk", "Sakhalin Standard Time": "Asia/Sakhalin", "Central Pacific Standard Time": "Pacific/Guadalcanal",
        "Russia Time Zone 11": "Asia/Kamchatka", "New Zealand Standard Time": "Pacific/Auckland", "UTC+12": "Etc/GMT-12", "Fiji Standard Time": "Pacific/Fiji",
        "Chatham Islands Standard Time": "Pacific/Chatham", "UTC+13": "Etc/GMT-13", "Tonga Standard Time": "Pacific/Tongatapu", "Samoa Standard Time": "Pacific/Apia",
        "Line Islands Standard Time": "Pacific/Kiritimati",
    ]
}
