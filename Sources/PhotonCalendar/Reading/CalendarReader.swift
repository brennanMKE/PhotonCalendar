package import AgentInterface
package import AuditLog
package import CalendarCore
import Changes
package import Policy

/// Carries out what agents want to read: looks up the role, asks the provider, hides what the role can't see, and
/// writes a record before the answer goes out.
package struct CalendarReader: Sendable {
    package enum Limit {
        static let events = 100, freeTimes = 50
        /// Dates of one calendar, before the role hides some.
        static let dates = 5000
    }

    package let setup: CalendarSetup
    private let source: any CalendarSource
    private let roles: @Sendable (AgentID) -> Role?
    private let record: @Sendable (AuditRecord) async throws(AuditLogError) -> Void
    private let now: @Sendable () -> Instant

    /// - Parameter roles: asked when a command begins, so that a role that was narrowed meanwhile counts.
    package init(
        setup: CalendarSetup, source: any CalendarSource, now: @escaping @Sendable () -> Instant,
        roles: @escaping @Sendable (AgentID) -> Role?, record: @escaping @Sendable (AuditRecord) async throws(AuditLogError) -> Void
    ) {
        self.setup = setup
        self.source = source
        self.roles = roles
        self.record = record
        self.now = now
    }

    package var currentTime: Instant { now() }

    /// Why there is no answer. `refusal` is for the record; the agent gets less.
    private enum Problem: Error { case refused(Refusal), source(SourceError) }

    package func perform(_ command: ReadingCommand, for agent: Agent) async -> ReadingReply {
        // The same for an agent without a role as for one that may not see anything.
        guard let role = roles(agent.id) else {
            let isRecorded = await note(command, agent, [], .refused(AuditRecord.Reason("noRole")))
            return isRecorded ? .refused(.notFound) : .notRecorded
        }
        let now = now()
        var entries: [CalendarSetup.Entry] = []
        do throws(Problem) {
            entries = try chosen(by: command, role)
            let reply = try await reply(to: command, in: entries, role, now)
            return await note(command, agent, entries, .done) ? reply : .notRecorded
        } catch {
            let (result, reply): (AuditRecord.Result, ReadingReply) = switch error {
            case .refused(let refusal): (.refused(AuditRecord.Reason(refusal)), .refused(refusal.answer(for: role)))
            case .source(let error): (.failed(AuditRecord.Reason(error)), .failed(error))
            }
            return await note(command, agent, entries, result) ? reply : .notRecorded
        }
    }

    // MARK: The answers

    private func reply(
        to command: ReadingCommand, in entries: [CalendarSetup.Entry], _ role: Role, _ now: Instant
    ) async throws(Problem) -> ReadingReply {
        let names = entries.map(\.name)
        switch command {
        case .calendars:
            let found = try await ask { () async throws(SourceError) in try await source.calendars() }
            let facts = entries.compactMap { entry in
                found.first { $0.id == entry.id }.map { CalendarFacts(name: entry.name, isShared: $0.isShared, isWritable: $0.isWritable) }
            }
            return .calendars(role.visible(facts))

        case .freeTimes(_, let range, let seconds, let hours):
            let allowed = try permitted(role.decideAvailability(of: names, in: range, now: now))
            // Time that has passed is no use to anybody.
            let nextMinute = Instant(secondsSince1970: (now.secondsSince1970 + 59) / 60 * 60)
            guard let range = TimeSpan(from: max(allowed.start, nextMinute), to: allowed.end) else {
                return .freeTimes(LimitedList([], limit: 0), in: names, range: allowed)
            }
            let ids = entries.map(\.id)
            let times = try await ask { () async throws(SourceError) in try await source.busyTimes(in: ids, range: range, daysIn: setup.zone) }
            guard let times else { return .uncertain }
            return .freeTimes(times.freeTimes(of: seconds, within: hours, limit: Limit.freeTimes), in: names, range: range)

        case .events(_, let range):
            let range = try permitted(role.decideList(of: names, in: range, now: now))
            return try await events(in: entries, range, role, now)

        case .event(_, let id, let key):
            let entry = entries[0]
            // Before the provider is asked, so that the time it takes tells nothing.
            _ = try permitted(role.decideList(of: names, in: role.window(now: now), now: now))
            let list = try await ask { () async throws(SourceError) in try await source.event(id, in: entry.id) }
            let date: EventDate?
            do throws(RepeatError) {
                date = try list.date(of: id, key: key)
            } catch {
                // Only an agent that can see the event may know that there is something wrong with it.
                guard let event = list.events.first(where: { $0.id == id }), canSee(event, in: entry.name, role, now) else {
                    throw .refused(.notFound)
                }
                throw .source(.unreadable)
            }
            return .event(ListedEvent(calendar: entry.name, view: try permitted(view(of: date, in: entry.name, role, now))))
        }
    }

    private func events(in entries: [CalendarSetup.Entry], _ range: TimeSpan, _ role: Role, _ now: Instant) async throws(Problem) -> ReadingReply {
        var found: [(start: Instant, event: ListedEvent)] = [], isCut = false, unclear = 0
        for entry in entries {
            let list = try await ask { () async throws(SourceError) in try await source.events(in: entry.id, overlapping: range) }
            let expansion = Expansion(list.events, in: range, daysIn: setup.zone, limit: Limit.dates)
            isCut = isCut || list.isCut || expansion.isCut
            // Hidden events are left out before anything is counted.
            for date in expansion.dates {
                guard case .success(let view) = view(of: date, in: entry.name, role, now) else { continue }
                found.append((date.time.span(daysIn: setup.zone).start, ListedEvent(calendar: entry.name, view: view)))
            }
            unclear += expansion.unclear.count { canSee($0, in: entry.name, role, now) }
        }
        found.sort { $0.start < $1.start }
        return .events(LimitedList(found.map(\.event), limit: Limit.events, isCut: isCut), in: entries.map(\.name), range: range, unclear: unclear)
    }

    // MARK: The role

    private func permitted<Value>(_ result: Result<Value, Refusal>) throws(Problem) -> Value {
        switch result {
        case .success(let value): return value
        case .failure(let refusal): throw .refused(refusal)
        }
    }

    /// The calendars that a command is about. One that isn't in the config is refused like one that the role doesn't
    /// name.
    private func chosen(by command: ReadingCommand, _ role: Role) throws(Problem) -> [CalendarSetup.Entry] {
        let names: [CalendarName]? = switch command {
        case .calendars: nil
        case .freeTimes(let names, _, _, _), .events(let names, _): names
        case .event(let name, _, _): [name]
        }
        guard let names else {
            let allowed = setup.calendars.filter { role.allows($0.name) }
            guard !allowed.isEmpty else { throw .refused(.calendarNotAllowed) }
            return allowed
        }
        var entries: [CalendarSetup.Entry] = []
        for name in names {
            guard let entry = setup.calendars.first(where: { $0.name == name }) else { throw .refused(.calendarNotAllowed) }
            if !entries.contains(where: { $0.name == name }) { entries.append(entry) }
        }
        guard !entries.isEmpty else { throw .refused(.calendarNotAllowed) }
        return entries
    }

    private func view(of date: EventDate?, in name: CalendarName, _ role: Role, _ now: Instant) -> Result<EventView, Refusal> {
        // Whether it is shared or writable doesn't matter for reading.
        role.view(of: date, in: CalendarFacts(name: name, isShared: true, isWritable: false), known: setup.known, now: now)
    }

    /// Whether the role would see an event with unknown dates if it took place now.
    private func canSee(_ event: Event, in name: CalendarName, _ role: Role, _ now: Instant) -> Bool {
        guard let time = ZonedTime(now, in: setup.zone).flatMap({ EventTime.timed(start: $0, end: $0) }) else { return false }
        if case .success(.event) = view(of: EventDate(event: event, time: time, key: nil), in: name, role, now) { return true }
        return false
    }

    // MARK: The provider and the record

    private func ask<Value>(_ body: () async throws(SourceError) -> Value) async throws(Problem) -> Value {
        do { return try await body() } catch { throw .source(error) }
    }

    /// Writes one record for each calendar. Returns whether that worked.
    private func note(
        _ command: ReadingCommand, _ agent: Agent, _ entries: [CalendarSetup.Entry], _ result: AuditRecord.Result
    ) async -> Bool {
        let time = now()
        let (action, event): (AuditRecord.Action, EventID?) = switch command {
        case .calendars: (.calendars, nil)
        case .freeTimes: (.availability, nil)
        case .events: (.list, nil)
        case .event(_, let id, _): (.read, id)
        }
        // A list of all calendars isn't about one of them.
        let isOne = if case .calendars = command { true } else { entries.isEmpty }
        do throws(AuditLogError) {
            let who = AuditRecord.Who.agent(try AuditRecord.Name(agent.id.name))
            guard !isOne else {
                try await record(AuditRecord(time: time, who: who, action: action, event: event, result: result))
                return true
            }
            for entry in entries {
                let name = try AuditRecord.Name(entry.name.description)
                try await record(AuditRecord(time: time, who: who, action: action, calendar: name, event: event, result: result))
            }
            return true
        } catch {
            return false
        }
    }
}
