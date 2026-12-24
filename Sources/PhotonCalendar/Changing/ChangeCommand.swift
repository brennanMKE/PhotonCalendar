import AgentInterface
package import CalendarCore
package import Changes
import JSON
package import Policy

/// What an agent wants to change.
package struct ChangeCommand: Sendable {
    package enum Work: Sendable {
        case add(EventContent)
        case change(EventID, key: OccurrenceKey?, EventEdits, NewTime, ChangeScope?)
        case remove(EventID, key: OccurrenceKey?, ChangeScope?)
    }

    package enum Kind: Sendable {
        case change(CalendarName, Work, asProposal: Bool, ChangeOperation)
        /// What became of an earlier one.
        case status(ChangeID)
    }

    package let kind: Kind
    package var id: ChangeID {
        switch kind {
        case .change(_, _, _, let operation): ChangeID(operation)
        case .status(let id): id
        }
    }
}

/// When an event should take place. For an event that exists, only one of both can be given.
package struct NewTime: Sendable, Equatable {
    enum Moment: Sendable, Equatable {
        case day(CivilDate)
        case time(Instant)
    }

    var start: Moment?
    /// A day is the last one of the event.
    var end: Moment?
    /// If it was given.
    var zone: Zone?

    var isGiven: Bool { start != nil || end != nil || zone != nil }

    /// Nil if it doesn't make a time, such as with an end before the start.
    /// - Parameters:
    ///   - old: the time of the event now. What isn't given stays: with only a start, the event is as long as before.
    ///   - usual: the zone if none was given and there is no old one.
    func time(from old: EventTime?, in usual: Zone) -> EventTime? {
        switch (start, end, old?.kind) {
        case (.day(let start), .day(let last), _): return last.adding(days: 1).flatMap { .allDay(start: start, end: $0) }
        case (.day(let start), nil, .allDay(let from, let to)):
            return start.adding(days: to.dayNumber - from.dayNumber).flatMap { .allDay(start: start, end: $0) }
        case (nil, .day(let last), .allDay(let from, _)): return last.adding(days: 1).flatMap { .allDay(start: from, end: $0) }
        case (.time(let start), .time(let end), let old):
            guard case .timed(let from, let to) = old else { return timed(start, end, usual, usual) }
            return timed(start, end, from.zone, to.zone)
        case (.time(let start), nil, .timed(let from, let to)):
            let length = to.instant.secondsSince1970 - from.instant.secondsSince1970
            return timed(start, Instant(secondsSince1970: start.secondsSince1970 + length), from.zone, to.zone)
        case (nil, .time(let end), .timed(let from, let to)): return timed(from.instant, end, from.zone, to.zone)
        default: return nil
        }
    }

    private func timed(_ start: Instant, _ end: Instant, _ from: Zone, _ to: Zone) -> EventTime? {
        guard let start = ZonedTime(start, in: zone ?? from), let end = ZonedTime(end, in: zone ?? to) else { return nil }
        return .timed(start: start, end: end)
    }
}

extension ChangeOperation {
    /// - Parameters:
    ///   - key: from the agent, new for each change and the same when it tries again.
    ///   - arguments: all of them, so that another command with the same key is noticed.
    init(agent: String, key: String, tool: String, arguments: JSONValue?) {
        var id = Array("photoncalendar-operation-1".utf8), content = Array("photoncalendar-command-1".utf8)
        for text in [agent, key] { Self.add(Array(text.utf8), to: &id) }
        Self.add(Array(tool.utf8), to: &content)
        if let arguments { Self.add(arguments, to: &content) }
        self.init(id: SHA256.digest(id), content: SHA256.digest(content))
    }

    /// The id of the event that the command adds. Always the same, so that a provider that has it already refuses it.
    var newEventID: EventID {
        // Google allows the letters a to v and digits.
        let hash = SHA256.digest(Array("photoncalendar-event-1".utf8) + SHA256.bytes(id))
        return EventID("pc" + SHA256.hex(hash).prefix(40))!
    }

    private static func add(count: Int, to all: inout [UInt8]) {
        for shift in stride(from: 24, through: 0, by: -8) { all.append(UInt8(truncatingIfNeeded: count >> shift)) }
    }

    private static func add(_ bytes: [UInt8], to all: inout [UInt8]) {
        add(count: bytes.count, to: &all)
        all += bytes
    }

    /// The order of members doesn't matter.
    private static func add(_ value: JSONValue, to all: inout [UInt8]) {
        switch value.content {
        case .object(let members):
            all.append(1)
            add(count: members.count, to: &all)
            for member in members.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
                add(member.key, to: &all)
                add(member.value, to: &all)
            }
        case .array(let values):
            all.append(2)
            add(count: values.count, to: &all)
            for value in values { add(value, to: &all) }
        case .string(let bytes):
            all.append(3)
            add(bytes, to: &all)
        case let other:
            all.append(4)
            add(Array("\(other)".utf8), to: &all)
        }
    }
}

package enum ChangeReply: Sendable, Equatable {
    /// - Parameter event: the new event, if one was added.
    case status(ChangeDesk.Status, event: EventID?)
    case refused(Refusal.Answer)
    case desk(DeskRefusal)
    /// The change can't be made out of the event as it is.
    case impossible(PlannedChange.Problem)
    /// The new start and end don't fit together, or not to the event.
    case badTime
    case failed(SourceError)
    case notRecorded
}
