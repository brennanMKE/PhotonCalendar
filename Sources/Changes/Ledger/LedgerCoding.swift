import CalendarCore
import HTTPCore
import JSON

/// How changes are written in the ledger. Reading is strict: anything that isn't exactly as it is written here makes the
/// whole ledger damaged.
struct LedgerDamage: Error {}

extension JSONValue {
    func required(_ key: StaticString) throws(LedgerDamage) -> JSONValue {
        guard let value = member(key) else { throw LedgerDamage() }
        return value
    }
    func string(_ key: StaticString) throws(LedgerDamage) -> String {
        guard let text = text(key) else { throw LedgerDamage() }
        return text
    }
    func number(_ key: StaticString) throws(LedgerDamage) -> Int {
        guard case .integer(let number) = self[key], number >= 0 else { throw LedgerDamage() }
        return number
    }
    func bool(_ key: StaticString) throws(LedgerDamage) -> Bool {
        guard let flag = flag(key) else { throw LedgerDamage() }
        return flag
    }
    func items<Item>(_ key: StaticString, _ read: (JSONValue) throws(LedgerDamage) -> Item) throws(LedgerDamage) -> [Item] {
        guard let list = list(key) else { throw LedgerDamage() }
        var items: [Item] = []
        for value in list { items.append(try read(value)) }
        return items
    }
    /// Nil if it is `null`. A missing key is damage.
    func optional<Value>(_ key: StaticString, _ read: (JSONValue) throws(LedgerDamage) -> Value) throws(LedgerDamage) -> Value? {
        let value = try required(key)
        return value.content == .null ? nil : try read(value)
    }
    var asText: String {
        get throws(LedgerDamage) {
            guard case .string(let bytes) = content else { throw LedgerDamage() }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
    func hash(_ key: StaticString) throws(LedgerDamage) -> SIMD8<UInt32> {
        guard let words = SHA256.words(hex: try string(key).utf8) else { throw LedgerDamage() }
        return words
    }
}

func required<Value>(_ value: Value?) throws(LedgerDamage) -> Value {
    guard let value else { throw LedgerDamage() }
    return value
}

extension JSONOutput {
    static func optional(_ value: JSONOutput?) -> JSONOutput { value ?? .null }
    static func number(_ value: Int) -> JSONOutput { .integer(Int64(value)) }
    static func hash(_ words: SIMD8<UInt32>) -> JSONOutput { .string(SHA256.hex(words)) }
}

extension EventTime {
    var stored: JSONOutput {
        switch kind {
        case .allDay(let start, let end): return ["days": [.string(start.description), .string(end.description)]]
        case .timed(let start, let end):
            func time(_ time: ZonedTime) -> JSONOutput {
                ["clock": .string(time.civil.description), "zone": .string(time.zone.name), "second": .boolean(time.isSecond)]
            }
            return ["from": time(start), "to": time(end)]
        }
    }

    init(stored value: JSONValue) throws(LedgerDamage) {
        if value.member("days") != nil {
            let days = try value.items("days") { value throws(LedgerDamage) in try required(InternetTime(try value.asText)).date }
            guard days.count == 2 else { throw LedgerDamage() }
            self = try required(.allDay(start: days[0], end: days[1]))
        } else {
            func time(_ value: JSONValue) throws(LedgerDamage) -> ZonedTime {
                let clock = try required(InternetTime(try value.string("clock"))?.time), zone = try required(Zone(try value.string("zone")))
                return ZonedTime(clock, in: zone, isSecond: try value.bool("second"))
            }
            self = try required(.timed(start: try time(try value.required("from")), end: try time(try value.required("to"))))
        }
    }
}

extension EventContent {
    var stored: JSONOutput {
        [
            "time": time.stored, "repeats": .optional(repeats.map { .array($0.lines.map { .string($0) }) }), "title": .string(title), "place": .string(place),
            "notes": .string(notes), "guests": .array(guests.map { ["address": .string($0.address.text.untrustedValue), "optional": .boolean($0.isOptional)] }),
            "visibility": .string(Self.words.first { $0.1 == visibility }!.0), "busy": .boolean(isBusy),
        ]
    }

    private static let words: [(String, Event.Visibility)] = [("standard", .standard), ("everyone", .everyone), ("onlyOwner", .onlyOwner)]

    init(stored value: JSONValue) throws(LedgerDamage) {
        let time = try EventTime(stored: try value.required("time")), word = try value.string("visibility")
        let repeats = try Repeats.stored(in: value, time)
        let guests = try value.items("guests") { value throws(LedgerDamage) in
            Invitee(address: try required(EmailAddress(try value.string("address"))), isOptional: try value.bool("optional"))
        }
        do {
            try self.init(
                time: time, repeats: repeats, title: value.string("title"), place: value.string("place"), notes: value.string("notes"), guests: guests,
                visibility: required(Self.words.first { $0.0 == word }?.1), isBusy: value.bool("busy"))
        } catch { throw LedgerDamage() }
    }
}

extension Repeats {
    static func stored(in value: JSONValue, _ time: EventTime) throws(LedgerDamage) -> Repeats? {
        try value.optional("repeats") { list throws(LedgerDamage) in
            guard case .array(let values) = list.content else { throw LedgerDamage() }
            var lines: [String] = []
            for value in values { lines.append(try value.asText) }
            do { return try Repeats(lines: lines, for: time) } catch { throw LedgerDamage() }
        }
    }
}

extension PlannedChange.Invitation {
    var stored: JSONOutput {
        [
            "time": time.stored, "repeats": .optional(repeats.map { .array($0.lines.map { .string($0) }) }), "title": .string(title), "place": .string(place),
            "organizer": .optional(organizer.map { .string($0.text.untrustedValue) }),
        ]
    }

    init(stored value: JSONValue) throws(LedgerDamage) {
        let time = try EventTime(stored: try value.required("time"))
        self.init(
            time: time, repeats: try Repeats.stored(in: value, time), title: try value.string("title"), place: try value.string("place"),
            organizer: try value.optional("organizer") { value throws(LedgerDamage) in try required(EmailAddress(try value.asText)) })
    }
}

extension Guest.Answer {
    var stored: String { switch self { case .none: "none"; case .accepted: "accepted"; case .tentative: "tentative"; case .declined: "declined" } }
    init(stored text: String) throws(LedgerDamage) {
        self = try required([Self.none, .accepted, .tentative, .declined].first { $0.stored == text })
    }
}

extension PlannedChange.Target {
    var stored: JSONOutput {
        ["event": .string(event.value), "version": .string(version.value), "date": .optional(date.map { .string($0.description) })]
    }

    init(stored value: JSONValue) throws(LedgerDamage) {
        self.init(
            event: try required(EventID(try value.string("event"))), version: try required(EventVersion(try value.string("version"))),
            date: try value.optional("date") { value throws(LedgerDamage) in try required(OccurrenceKey(try value.asText)) })
    }
}

extension PlannedChange.Step {
    var stored: JSONOutput {
        switch self {
        case .add(let id, let new): ["kind": "add", "event": .string(id.value), "new": new.stored]
        case .replace(let target, let old, let new): ["kind": "replace", "target": target.stored, "old": old.stored, "new": new.stored]
        case .remove(let target, let old): ["kind": "remove", "target": target.stored, "old": old.stored]
        case .answer(let target, let invitation, let old, let new):
            ["kind": "answer", "target": target.stored, "invitation": invitation.stored, "old": .string(old.stored), "new": .string(new.stored)]
        }
    }

    init(stored value: JSONValue) throws(LedgerDamage) {
        func target() throws(LedgerDamage) -> PlannedChange.Target { try .init(stored: try value.required("target")) }
        func content(_ key: StaticString) throws(LedgerDamage) -> EventContent { try EventContent(stored: try value.required(key)) }
        switch try value.string("kind") {
        case "add": self = .add(try required(EventID(try value.string("event"))), try content("new"))
        case "replace": self = .replace(try target(), old: try content("old"), new: try content("new"))
        case "remove": self = .remove(try target(), old: try content("old"))
        case "answer":
            self = .answer(
                try target(), try .init(stored: try value.required("invitation")), old: try .init(stored: try value.string("old")),
                new: try .init(stored: try value.string("new")))
        default: throw LedgerDamage()
        }
    }
}

extension ChangeScope {
    var stored: String { switch self { case .thisOne: "thisOne"; case .thisAndLater: "thisAndLater"; case .all: "all" } }
    init(stored text: String) throws(LedgerDamage) { self = try required(Self.allCases.first { $0.stored == text }) }
}
