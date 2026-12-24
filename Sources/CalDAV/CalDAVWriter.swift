package import CalendarCore
package import Changes
import HTTPCore
import ProviderHTTP

/// Makes approved changes at a CalDAV server. The only code that sends it anything but questions.
///
/// - **Each request that changes something is sent once.** If its answer is missing, the event is looked up. If that doesn't show the
///   change, nobody knows whether it still arrives, and the result says so.
/// - **Never over somebody else's change** (`If-Match`). An event and all dates of it are one object with one version, so nothing in it can
///   have changed since the agent saw it.
/// - **The whole object is sent back** with only the changed lines different. Before that it is read again here: it must say what was
///   approved, and nothing else in it may be different.
/// - **Nobody hears of it whom the change doesn't name.** The server tells the guests of everything that is different (RFC 6638). So
///   nothing is sent if one of them isn't named. If the server doesn't tell guests by itself, a change with guests is refused.
package struct CalDAVWriter: StepWriter {
    /// When to look for a change whose answer is missing, after the time before.
    static let lookups = [Duration.seconds(1), .seconds(3), .seconds(6)]

    private let source: CalDAVSource
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Instant

    /// - Parameters:
    ///   - clock: for the pauses before an event is looked up.
    ///   - now: for the time of the change, which the server and guests get.
    package init(_ source: CalDAVSource, clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Instant) {
        self.source = source
        self.clock = clock
        self.now = now
    }

    package nonisolated(nonsending) func make(_ step: PlannedChange.Step, _ change: borrowing ApprovedChange) async throws(SourceError) -> StepResult {
        let owner = source.login.account, named = step.people.union(change.otherPeople)
        // The owner approved that they hear of it, so it isn't done if they wouldn't.
        if !step.people.isEmpty { guard try await source.tellsGuests(in: change.calendar) else { throw .refused } }
        switch step {
        case .add(let id, let new):
            let folder = try await source.folder(of: change.calendar)
            guard let name = CalDAVNames.ownName(of: id), let path = folder.path.file(name),
                  let object = try? ICalendar(adding: new, uid: id.value, owner: owner, at: now()), named.isSuperset(of: new.guests.map(\.address))
            else { throw .refused }
            let reader = ICalendarReader(calendar: change.calendar, owners: try await source.account().owners, zone: .utc)
            guard let read = try? reader.events(in: object, id: id, version: EventVersion("new")!), read.count == 1, new.matches(read[0]) else { throw .refused }
            var request = ProviderRequest(.put, path.target)
            request.isForNew = true
            return try await send(request, object, to: folder.host, for: id, change) { stored in stored?.events.first.map { new.matches($0) } ?? false }
        case .replace(let target, let old, let new):
            guard let (stored, key) = try await current(target, change) else { return .not(.changedMeanwhile) }
            return try await replace(stored, key, change, named: named, isRight: { new.matches($0) }) { object throws(ICalendarError) in
                try object.replace(key, old, with: new, owner: owner, reader: stored.reader, at: now())
            }
        case .remove(let target, _):
            guard let (stored, key) = try await current(target, change) else { return .not(.changedMeanwhile) }
            guard let key else {
                guard let people = PlannedChange.guests(of: stored.events), people.isSubset(of: named) else { throw .refused }
                var request = ProviderRequest(.delete, stored.place.path.target)
                request.ifMatch = stored.version.value
                return try await send(request, nil, to: stored.place.host, for: target.event, change) { $0 == nil }
            }
            // The last date of an invitation to single dates.
            if stored.events.allSatisfy({ $0.repetition == .changedDate(of: stored.events[0].seriesID, key) }) { throw .refused }
            return try await replace(stored, key, change, named: named, isRight: nil) { object throws(ICalendarError) in
                try object.remove(key, reader: stored.reader, at: now())
            }
        case .answer(let target, let invitation, _, let new):
            guard let (stored, key) = try await current(target, change) else { return .not(.changedMeanwhile) }
            // Only the organizer hears of an answer, not the other guests.
            return try await replace(stored, key, change, named: nil, isRight: { $0.guests.items.first(where: \.isOwner)?.answer == new }) { object throws(ICalendarError) in
                try object.answer(key, new, time: invitation.time, reader: stored.reader, at: now())
            }
        }
    }

    /// The object with the event, and the date of it that is meant. Nil if it isn't the version that the change is for.
    private nonisolated(nonsending) func current(
        _ target: PlannedChange.Target, _ change: borrowing ApprovedChange
    ) async throws(SourceError) -> (CalDAVSource.Stored, OccurrenceKey?)? {
        guard let (series, key) = ICalendarReader.parts(of: target.event), key == nil || target.date == nil else { throw .refused }
        guard let stored = try await source.stored(series, in: change.calendar), stored.version == target.version,
              let event = stored.events.first(where: { $0.id == target.event }), event.status != .cancelled
        else { return nil }
        // Nobody could be sure that such a version is still the same (RFC 9110 section 13.1.1).
        guard !stored.version.value.hasPrefix("W/") else { throw .refused }
        return (stored, key ?? target.date)
    }

    /// - Parameters:
    ///   - named: who may hear of it. Nil if the guests don't.
    ///   - isRight: whether the event, or the date, is as it was approved. Nil if there must be none any more.
    private nonisolated(nonsending) func replace(
        _ stored: CalDAVSource.Stored, _ key: OccurrenceKey?, _ change: borrowing ApprovedChange, named: Set<EmailAddress>?, isRight: ((Event) -> Bool)?,
        _ edit: (inout ICalendar) throws(ICalendarError) -> Void
    ) async throws(SourceError) -> StepResult {
        let series = stored.id
        var object = stored.calendar
        do { try edit(&object) } catch { throw .refused }
        guard let id = key.map({ ICalendarReader.id(of: $0, in: series) }) ?? series, let after = try? stored.reader.events(in: object, id: series, version: stored.version)
        else { throw .refused }
        // What the approval was for, and nothing else.
        let found = after.first { $0.id == id }
        guard isRight.map({ isRight in found.map(isRight) ?? false }) ?? (found == nil) else { throw .refused }
        let isOther = { (event: Event) in event.id != id }
        if key == nil {
            // Dates that the series doesn't have any more are gone.
            guard after.filter(isOther).allSatisfy(stored.events.contains) else { throw .refused }
        } else {
            let before = stored.events.filter(isOther), rest = after.filter(isOther)
            guard before.count == rest.count, zip(before, rest).allSatisfy({ $0 == $1 || (isRight == nil && $0.isSame(as: $1, without: key!)) }) else { throw .refused }
        }
        if let named {
            let different = stored.events.filter { !after.contains($0) } + after.filter { !stored.events.contains($0) }
            guard let people = PlannedChange.guests(of: different), people.isSubset(of: named) else { throw .refused }
        }
        var request = ProviderRequest(.put, stored.place.path.target)
        request.ifMatch = stored.version.value
        return try await send(request, object, to: stored.place.host, for: series, change) { [version = stored.version] new in
            guard let new, new.version != version else { return false }
            let event = new.events.first { $0.id == id }
            return isRight.map { isRight in event.map(isRight) ?? false } ?? (event == nil && !new.has(key))
        }
    }

    /// - Parameter isMade: whether the object, looked up later, shows that the change was made. It gets `nil` if there is none.
    private nonisolated(nonsending) func send(
        _ request: ProviderRequest, _ object: ICalendar?, to host: ProviderHost, for id: EventID, _ change: borrowing ApprovedChange,
        isMade: (CalDAVSource.Stored?) -> Bool
    ) async throws(SourceError) -> StepResult {
        var request = request
        (request.token, request.scheme) = (source.login.secret, "Basic")
        if let object {
            request.contentType = "text/calendar; charset=utf-8"
            request.body = ByteBuffer(bytes: object.bytes)
        }
        guard change.mayChange else { return .not(.heldBack) }
        let answer: ProviderAnswer
        do {
            answer = try await source.connection.send(request, to: host)
        } catch {
            if error == .notSent { return .not(.source(.unavailable)) }
            return await lookUp(id, in: change.calendar, isMade)
        }
        switch answer.status {
        case 200, 201, 204:
            if let version = answer.version.flatMap(EventVersion.init) { return .done(version) }
            // A server that stored something else than it got gives no version. Whoever undoes the change needs it.
            guard object != nil else { return .done(nil) }
            return .done((try? await source.stored(id, in: change.calendar)).flatMap { isMade($0) ? $0.version : nil })
        case 401: return .not(.source(.loginRefused))
        case 404, 410: return .not(request.isForNew ? .source(.refused) : .changedMeanwhile)
        case 412:
            guard request.isForNew else { return .not(.changedMeanwhile) }
            // There is an event with this name. It may be from the same command.
            guard let stored = try? await source.stored(id, in: change.calendar), isMade(stored) else { return .not(.source(.refused)) }
            return .done(stored.version)
        case 429: return .not(.source(.tooManyRequests))
        case 300..<500 where answer.status != 408: return .not(.source(.refused))
        default: return await lookUp(id, in: change.calendar, isMade)
        }
    }

    /// After a request that may or may not have arrived. It is never sent again.
    private nonisolated(nonsending) func lookUp(_ id: EventID, in calendar: CalendarID, _ isMade: (CalDAVSource.Stored?) -> Bool) async -> StepResult {
        for pause in Self.lookups {
            do { try await clock.sleep(for: pause) } catch { break }
            do throws(SourceError) {
                let stored = try await source.stored(id, in: calendar)
                if isMade(stored) { return .done(stored?.version) }
            } catch {}
        }
        return .unknown(.source(.unavailable))
    }
}

extension CalDAVSource.Stored {
    /// Whether the series still has this date.
    fileprivate func has(_ key: OccurrenceKey?) -> Bool {
        guard let key, let master = events.first(where: { $0.id == id }), case .series(let repeats) = master.repetition else { return false }
        return (try? Series(time: master.time, repeats: repeats).contains(key)) ?? true
    }
}

extension Event {
    fileprivate var seriesID: EventID { if case .changedDate(let series, _) = repetition { series } else { id } }

    /// Whether the only difference is that a date was taken out.
    fileprivate func isSame(as new: Event, without key: OccurrenceKey) -> Bool {
        guard case .series(let old) = repetition, case .series(let repeats) = new.repetition else { return false }
        return repeats.rule == old.rule && repeats.added.subtracting([key]) == old.added.subtracting([key]) && repeats.removed == old.removed.union([key])
            && time == new.time && title == new.title && place == new.place && notes == new.notes && guests == new.guests && organizer == new.organizer
            && visibility == new.visibility && isBusy == new.isBusy && status == new.status
    }
}
