import CalendarCore
import HTTPCore
import JSON
import Policy

/// Everything in the ledger, and the decisions made from it. No I/O.
///
/// Its time is a number of milliseconds that only moves forward, and never faster than real time. Time while the machine
/// was off doesn't count, so limits last longer, never shorter. docs/CHANGE-LEDGER.md has the reasons.
struct LedgerBook: Sendable, Equatable {
    static let hour = 60 * 60 * 1000, day = 24 * hour
    /// How long a change is remembered, counted from its end.
    static let memory = 7 * day
    /// For all agents together, whatever the roles say.
    static let changesPerHour = Role.Limit.changesPerHour, changesPerDay = 500, guestsPerDay = Role.Limit.guestsPerDay
    /// This many requests over a limit within an hour, from all agents together, stop all changes.
    static let hitLimit = 10
    /// So many changes can be undone at most. Older ones lose their earlier version first.
    static let undoLimit = 100

    struct Entry: Sendable, Equatable {
        let id: Int
        /// Nil for the owner.
        let agent: String?
        let calendar: CalendarID
        let scope: ChangeScope?
        let hash: SIMD8<UInt32>
        let operation: ChangeOperation
        /// How many people hear of it.
        let people: Int
        /// Seconds since 1970, for showing only.
        let wall: Int
        /// From when on the windows are counted. While the change is open, it counts in all of them.
        var time: Int
        /// Nil while the change is open.
        var outcome: ChangeOutcome?
        /// With the earlier versions. Nil once it is too old to be undone.
        var steps: [PlannedChange.Step]?
        /// The version that each step gave the event, as far as it is known. Nil also for a removal.
        var versions: [EventVersion?]
        /// The change that this one undoes.
        let undoes: Int?

        func counts(within window: Int, at now: Int) -> Bool { outcome == nil || now - time <= window }
    }

    /// Goes up with each write, so that an older copy is noticed while the program runs.
    private(set) var revision = 1
    private(set) var boot: [UInt8]
    private(set) var elapsed: Int
    private(set) var time = 0
    private(set) var nextID = 1
    private(set) var entries: [Entry] = []
    private(set) var hits: [Int] = []
    private(set) var stop: StopReason?

    init(_ reading: LedgerClock.Reading) {
        boot = reading.boot
        elapsed = Int(max(0, reading.elapsed))
    }

    func now(_ reading: LedgerClock.Reading) -> Int { reading.boot == boot ? time + max(0, Int(reading.elapsed) - elapsed) : time }

    // MARK: Changing it

    /// Before anything else is changed or decided.
    mutating func advance(_ reading: LedgerClock.Reading) {
        time = now(reading)
        boot = reading.boot
        elapsed = Int(max(0, reading.elapsed))
        revision += 1
        entries.removeAll { !$0.counts(within: Self.memory, at: time) }
        hits.removeAll { time - $0 > Self.hour }
    }

    /// Opens a change that ``refusal(of:)`` allows.
    mutating func open(_ request: PermitRequest, wall: Int) -> Int {
        let id = nextID, change = request.change
        nextID += 1
        entries.append(Entry(
            id: id, agent: request.agent?.name, calendar: change.calendar, scope: change.scope, hash: change.hash, operation: request.operation,
            people: change.people.count, wall: wall, time: time, outcome: nil, steps: change.steps, versions: change.steps.map { _ in nil },
            undoes: request.undoes))
        forgetOldest(downTo: Self.undoLimit)
        return id
    }

    /// Whether the change was open, or nobody knew how it ended.
    mutating func end(_ id: Int, _ outcome: ChangeOutcome, _ versions: [EventVersion?]) -> Bool {
        guard let index = entries.lastIndex(where: { $0.id == id }), entries[index].outcome == nil || entries[index].outcome == .unknown,
              versions.count == entries[index].versions.count
        else { return false }
        entries[index].outcome = outcome
        entries[index].versions = versions
        entries[index].time = time
        // Nothing to undo.
        if outcome == .notDone { entries[index].steps = nil }
        return true
    }

    /// Changes that were open when the program ended.
    mutating func endOpen() {
        for index in entries.indices where entries[index].outcome == nil {
            entries[index].outcome = .unknown
            entries[index].time = time
        }
    }

    /// A request over a limit. Enough of them turn the stop switch on.
    mutating func hit() {
        hits.append(time)
        if hits.count >= Self.hitLimit { setStop(.limits) }
    }

    mutating func setStop(_ reason: StopReason?) {
        if reason == nil { hits = [] }
        stop = reason == nil ? nil : stop ?? reason
    }

    /// Drops the earlier versions of the oldest changes. Open ones keep theirs.
    /// - Returns: whether there was one to drop.
    @discardableResult
    mutating func forgetOldest(downTo limit: Int) -> Bool {
        let kept = entries.indices.filter { entries[$0].steps != nil }
        var hasDropped = false
        for index in kept.dropLast(max(0, limit)) where entries[index].outcome != nil {
            entries[index].steps = nil
            hasDropped = true
        }
        return hasDropped
    }

    var undoCount: Int { entries.count { $0.steps != nil } }

    // MARK: Deciding

    func refusal(of request: PermitRequest) -> ChangeRefusal? {
        // First, because it says what became of the change, whatever else holds now.
        let earlier = entries.filter { $0.operation.id == request.operation.id }
        guard earlier.allSatisfy({ $0.operation.content == request.operation.content }) else { return .keyReused }
        if let entry = earlier.last(where: { $0.outcome != .notDone }) { return .repeated(entry.outcome, change: entry.id) }
        // The owner isn't limited, and undoes also while everything is stopped.
        guard let agent = request.agent else { return nil }
        if stop != nil { return .stopped }
        let people = request.change.people.count
        var (agentHour, hour, day) = (1, 1, 1), (agentPeople, allPeople) = (people, people)
        for entry in entries where entry.agent != nil && entry.counts(within: Self.day, at: time) {
            let isOwn = entry.agent == agent.name, isRecent = entry.counts(within: Self.hour, at: time)
            day += 1
            allPeople += entry.people
            if isRecent { hour += 1 }
            if isOwn { agentPeople += entry.people }
            if isOwn, isRecent { agentHour += 1 }
        }
        if agentHour > agent.changesPerHour { return .overLimit(.changesPerHour) }
        if people > 0, agentPeople > agent.guestsPerDay { return .overLimit(.guestsPerDay) }
        if hour > Self.changesPerHour || day > Self.changesPerDay || (people > 0 && allPeople > Self.guestsPerDay) { return .overLimit(.allAgents) }
        return nil
    }

    // MARK: The file

    static let header = "photoncalendar-ledger-1 "

    /// One line with the checksum of the next, which is JSON.
    var bytes: [UInt8] {
        let entries = entries.map { entry in
            [
                "id": .number(entry.id), "agent": .optional(entry.agent.map { .string($0) }), "calendar": .string(entry.calendar.value),
                "scope": .optional(entry.scope.map { .string($0.stored) }), "hash": .hash(entry.hash), "operation": .hash(entry.operation.id),
                "content": .hash(entry.operation.content), "people": .number(entry.people), "wall": .number(entry.wall), "time": .number(entry.time),
                "outcome": .optional(entry.outcome.map { .string($0.rawValue) }), "steps": .optional(entry.steps.map { .array($0.map(\.stored)) }),
                "versions": .array(entry.versions.map { .optional($0.map { .string($0.value) }) }), "undoes": .optional(entry.undoes.map { .number($0) }),
            ] as JSONOutput
        }
        let json: JSONOutput = [
            "revision": .number(revision), "boot": .string(boot.map { String($0, radix: 16) }.joined(separator: " ")), "elapsed": .number(elapsed),
            "time": .number(time), "nextID": .number(nextID), "stop": .optional(stop.map { .string($0.rawValue) }), "hits": .array(hits.map { .number($0) }),
            "changes": .array(entries),
        ]
        let text = json.bytes.withReadableSpan { span in span.indices.map { span[$0] } }
        return Array(Self.header.utf8) + Array(SHA256.hex(SHA256.digest(text)).utf8) + [0x0A] + text + [0x0A]
    }

    init(bytes: [UInt8]) throws(LedgerDamage) {
        let start = Self.header.utf8.count, body = start + 65
        guard bytes.count > body + 1, bytes.starts(with: Self.header.utf8), bytes[body - 1] == 0x0A, bytes.last == 0x0A else { throw LedgerDamage() }
        let text = Array(bytes[body..<bytes.count - 1])
        guard let sum = SHA256.words(hex: bytes[start..<body - 1]), sum == SHA256.digest(text) else { throw LedgerDamage() }
        let value: JSONValue
        do throws(JSONReader.Failure) {
            let limits = JSONReader.Limits(size: bytes.count, depth: 16, values: 2_000_000)
            let (found, repeatedKeys) = try ByteBuffer(bytes: text).withReadableSpan { span throws(JSONReader.Failure) in try JSONReader.read(span, limits: limits) }
            guard repeatedKeys.isEmpty else { throw repeatedKeys[0] }
            value = found
        } catch { throw LedgerDamage() }

        revision = try value.number("revision")
        boot = []
        for part in try value.string("boot").split(separator: " ") { boot.append(try required(UInt8(part, radix: 16))) }
        elapsed = try value.number("elapsed")
        time = try value.number("time")
        nextID = try value.number("nextID")
        stop = try value.optional("stop") { value throws(LedgerDamage) in try required(StopReason(rawValue: try value.asText)) }
        hits = try value.items("hits") { value throws(LedgerDamage) in
            guard case .integer(let number) = value.content else { throw LedgerDamage() }
            return number
        }
        entries = try value.items("changes") { value throws(LedgerDamage) in try Entry(stored: value) }
        // What can't have been written, even with a right checksum.
        guard entries.allSatisfy({ $0.id < nextID && $0.time <= time }), zip(entries, entries.dropFirst()).allSatisfy({ $0.id < $1.id }),
              hits.allSatisfy({ 0...time ~= $0 })
        else { throw LedgerDamage() }
    }
}

extension LedgerBook.Entry {
    fileprivate init(stored value: JSONValue) throws(LedgerDamage) {
        id = try value.number("id")
        agent = try value.optional("agent") { value throws(LedgerDamage) in try value.asText }
        calendar = try required(CalendarID(try value.string("calendar")))
        scope = try value.optional("scope") { value throws(LedgerDamage) in try ChangeScope(stored: try value.asText) }
        hash = try value.hash("hash")
        operation = ChangeOperation(id: try value.hash("operation"), content: try value.hash("content"))
        people = try value.number("people")
        wall = try value.number("wall")
        time = try value.number("time")
        outcome = try value.optional("outcome") { value throws(LedgerDamage) in try required(ChangeOutcome(rawValue: try value.asText)) }
        steps = try value.optional("steps") { list throws(LedgerDamage) in
            guard case .array(let values) = list.content else { throw LedgerDamage() }
            var steps: [PlannedChange.Step] = []
            for value in values { steps.append(try .init(stored: value)) }
            return steps
        }
        versions = try value.items("versions") { value throws(LedgerDamage) in
            value.content == .null ? nil : try required(EventVersion(try value.asText))
        }
        undoes = try value.optional("undoes") { value throws(LedgerDamage) in
            guard case .integer(let number) = value.content else { throw LedgerDamage() }
            return number
        }
        guard steps == nil || steps?.count == versions.count, steps != nil || outcome != nil else { throw LedgerDamage() }
    }
}
