package import CalendarCore
package import Changes
import HTTPCore
import JSON

/// Makes approved changes through Google's Calendar API. The only code that sends Google anything but questions.
///
/// - **Each request that changes something is sent once.** If its answer is missing, the event is looked up. If that
///   doesn't show the change, nobody knows whether it still arrives, and the result says so.
/// - **Never over somebody else's change.** Google gets the version that the change is for (`If-Match`), and refuses if the
///   event has another one by then. A new event has an id that is always the same for the same command.
/// - **The whole event is sent back** as Google had it, with only the changed parts different. So what PhotonCalendar doesn't
///   know stays.
/// - **Nobody hears of it whom the change doesn't name.** A single date of a series can get guests while a change of the series waits,
///   and that doesn't give the series a new version. So the dates are looked at again right before.
/// - **Guests always hear of it** (`sendUpdates=all`), because Google warns that events can get lost for some otherwise.
package struct GoogleWriter: CalendarWriter {
    /// When to look for a change whose answer is missing, after the time before.
    static let lookups = [Duration.seconds(1), .seconds(3), .seconds(6)]

    private let source: GoogleSource
    private let clock: any Clock<Duration>

    /// - Parameter clock: for the pauses before an event is looked up.
    package init(_ source: GoogleSource, clock: any Clock<Duration> = ContinuousClock()) {
        self.source = source
        self.clock = clock
    }

    /// What became of one step.
    private enum StepResult {
        case done(EventVersion?)
        /// Nothing changed.
        case not(WriteResult.Problem)
        case unknown(WriteResult.Problem)
    }

    package nonisolated(nonsending) func make(_ change: borrowing ApprovedChange) async -> WriteResult {
        guard let steps = change.take() else { return WriteResult(.unknown) }
        var versions: [EventVersion?] = []
        for step in steps {
            let result: StepResult
            do throws(SourceError) { result = try await make(step, change) } catch { result = .not(.source(error)) }
            switch result {
            case .done(let version): versions.append(version)
            // The steps before were made.
            case .not(let problem): return WriteResult(versions.isEmpty ? .notDone : .unknown, versions: versions, problem: problem)
            case .unknown(let problem): return WriteResult(.unknown, versions: versions, problem: problem)
            }
        }
        return WriteResult(.done, versions: versions)
    }

    /// Throws only before anything was sent that changes something.
    private nonisolated(nonsending) func make(_ step: PlannedChange.Step, _ change: borrowing ApprovedChange) async throws(SourceError) -> StepResult {
        let calendar = change.calendar
        guard let place = ProviderRequest.segment(calendar.value) else { throw .refused }
        let events = "/calendar/v3/calendars/\(place)/events", tell = "sendUpdates=all"
        switch step {
        case .add(let id, let new):
            var request = ProviderRequest(.post, "\(events)?\(tell)")
            request.body = JSONOutput.object([.init("id", .string(id.value))] + new.google(insteadOf: nil, in: nil)).bytes
            return try await send(request, for: id, change) { event in event.map { new.matches($0) } ?? false }
        case .replace(let target, let old, let new):
            guard let name = ProviderRequest.segment(target.event.value), target.date == nil else { throw .refused }
            guard let (stored, event) = try await source.stored(target.event, in: calendar), event.version == target.version else { return .not(.changedMeanwhile) }
            guard try await hasNoNewGuests(event, change) else { return .not(.changedMeanwhile) }
            var request = ProviderRequest(.put, "\(events)/\(name)?\(tell)&conferenceDataVersion=1&supportsAttachments=true")
            request.ifMatch = target.version.value
            var kept = stored
            if new.repeats == nil { kept = kept.removing("recurrence") }
            request.body = JSONOutput.changed(kept, new.google(insteadOf: old, in: stored)).bytes
            return try await send(request, for: target.event, change) { event in event.map { $0.version != target.version && new.matches($0) } ?? false }
        case .remove(let target, _):
            guard let name = ProviderRequest.segment(target.event.value), target.date == nil else { throw .refused }
            guard let (_, event) = try await source.stored(target.event, in: calendar), event.version == target.version, event.status != .cancelled
            else { return .not(.changedMeanwhile) }
            guard try await hasNoNewGuests(event, change) else { return .not(.changedMeanwhile) }
            var request = ProviderRequest(.delete, "\(events)/\(name)?\(tell)")
            request.ifMatch = target.version.value
            return try await send(request, for: target.event, change) { event in event.map { $0.status == .cancelled } ?? true }
        case .answer(let target, _, _, let new):
            guard let name = ProviderRequest.segment(target.event.value), target.date == nil else { throw .refused }
            guard let (stored, event) = try await source.stored(target.event, in: calendar), event.version == target.version, event.status != .cancelled
            else { return .not(.changedMeanwhile) }
            guard let guests = stored.list("attendees"), guests.contains(where: { $0.flag("self") == true }) else { throw .refused }
            let word: JSONOutput = switch new { case .none: "needsAction"; case .accepted: "accepted"; case .tentative: "tentative"; case .declined: "declined" }
            let answered = guests.map { $0.flag("self") == true ? JSONOutput.changed($0, [.init("responseStatus", word)]) : .read($0) }
            var request = ProviderRequest(.put, "\(events)/\(name)?\(tell)&conferenceDataVersion=1&supportsAttachments=true")
            request.ifMatch = target.version.value
            request.body = JSONOutput.changed(stored, [.init("attendees", .array(answered))]).bytes
            return try await send(request, for: target.event, change) { event in
                event.map { $0.version != target.version && $0.guests.items.first(where: \.isOwner)?.answer == new } ?? false
            }
        }
    }

    /// Whether the change names all guests of single dates of this event.
    private nonisolated(nonsending) func hasNoNewGuests(_ event: Event, _ change: borrowing ApprovedChange) async throws(SourceError) -> Bool {
        guard case .series = event.repetition else { return true }
        let list = try await source.event(event.id, in: event.calendar)
        guard !list.isCut, let guests = PlannedChange.guests(of: list.events.filter { $0.id != event.id }) else { throw .unreadable }
        return guests.isSubset(of: change.otherPeople)
    }

    /// - Parameter isMade: whether the event, looked up later, shows that the change was made. It gets `nil` if there is none.
    private nonisolated(nonsending) func send(
        _ request: ProviderRequest, for id: EventID, _ change: borrowing ApprovedChange, isMade: (Event?) -> Bool
    ) async throws(SourceError) -> StepResult {
        var request = request
        var token = try await source.tokens.token(), hasNewToken = false
        while true {
            request.token = token
            guard change.mayChange else { return .not(.heldBack) }
            let answer: ProviderAnswer
            do {
                answer = try await source.connection.send(request, to: .calendar)
            } catch {
                if error == .notSent { return .not(.source(.unavailable)) }
                return await lookUp(id, in: change.calendar, isMade)
            }
            switch answer.status {
            case 200, 201, 204: return .done((try? GoogleJSON.read(answer.body))?.text("etag").flatMap { EventVersion($0) })
            case 401:
                // Google did nothing with it, so it may be sent with another token.
                guard !hasNewToken else { return .not(.source(.loginRefused)) }
                hasNewToken = true
                token = try await source.tokens.token(insteadOf: token)
            case 404, 410, 412: return .not(request.method == .post ? .source(.refused) : .changedMeanwhile)
            case 409:
                // There is an event with this id. It may be from the same command.
                guard let (_, event) = try? await source.stored(id, in: change.calendar), isMade(event) else { return .not(.source(.refused)) }
                return .done(event.version)
            case 429: return .not(.source(.tooManyRequests))
            case 403 where GoogleSource.isAboutLimits(answer.body): return .not(.source(.tooManyRequests))
            case 400..<500 where answer.status != 408: return .not(.source(.refused))
            default: return await lookUp(id, in: change.calendar, isMade)
            }
        }
    }

    /// After a request that may or may not have arrived. It is never sent again.
    private nonisolated(nonsending) func lookUp(_ id: EventID, in calendar: CalendarID, _ isMade: (Event?) -> Bool) async -> StepResult {
        for pause in Self.lookups {
            do { try await clock.sleep(for: pause) } catch { break }
            do throws(SourceError) {
                let event = try await source.stored(id, in: calendar)?.1
                if isMade(event) { return .done(event?.version) }
            } catch {}
        }
        return .unknown(.source(.unavailable))
    }
}

// MARK: Events as Google wants them

extension EventContent {
    /// The members that differ from `old`, or all of them for a new event.
    /// - Parameter stored: the event as Google has it.
    fileprivate func google(insteadOf old: EventContent?, in stored: JSONValue?) -> [JSONOutput.Member] {
        var members: [JSONOutput.Member] = []
        if time != old?.time {
            let (start, end) = time.google
            members += [.init("start", start), .init("end", end)]
        }
        if let repeats, repeats != old?.repeats { members.append(.init("recurrence", .array(repeats.lines.map { .string($0) }))) }
        if title != old?.title { members.append(.init("summary", .string(title))) }
        if place != old?.place { members.append(.init("location", .string(place))) }
        if notes != old?.notes { members.append(.init("description", .string(notes))) }
        if guests != old?.guests { members.append(.init("attendees", .array(attendees(in: stored)))) }
        if visibility != old?.visibility {
            let word = switch visibility { case .standard: "default"; case .everyone: "public"; case .onlyOwner: "private" }
            members.append(.init("visibility", .string(word)))
        }
        if isBusy != old?.isBusy { members.append(.init("transparency", isBusy ? "opaque" : "transparent")) }
        return members
    }

    /// Guests that stay keep their answers, and the owner stays too.
    private func attendees(in stored: JSONValue?) -> [JSONOutput] {
        let before = stored?.list("attendees") ?? []
        let owner = before.filter { $0.flag("self") == true }.map { JSONOutput.read($0) }
        return owner + guests.map { guest in
            let optional = JSONOutput.Member("optional", .boolean(guest.isOptional))
            if let known = before.first(where: { $0.flag("self") != true && $0.text("email").flatMap(EmailAddress.init) == guest.address }) {
                return .changed(known, [optional])
            }
            return .object([.init("email", .string(guest.address.text.untrustedValue)), optional])
        }
    }

    /// Whether the event is what this describes.
    fileprivate func matches(_ event: Event) -> Bool {
        let repeats: Repeats? = if case .series(let repeats) = event.repetition { repeats } else { nil }
        if case .unreadable = event.repetition { return false }
        let others = event.guests.items.filter { !$0.isOwner }
        let guests = others.compactMap { guest in guest.person.address.map { Invitee(address: $0, isOptional: guest.isOptional) } }
        func text(_ text: EventText?) -> String { text?.text.untrustedValue ?? "" }
        return !event.isCut && event.status != .cancelled && event.time == time && repeats == self.repeats && text(event.title) == title
            && text(event.place) == place && text(event.notes) == notes && guests.count == others.count && Set(guests) == Set(self.guests)
            && event.visibility == visibility && event.isBusy == isBusy
    }
}

extension EventTime {
    fileprivate var google: (start: JSONOutput, end: JSONOutput) {
        switch kind {
        case .allDay(let start, let end): return (["date": .string(start.description)], ["date": .string(end.description)])
        case .timed(let start, let end):
            func point(_ time: ZonedTime) -> JSONOutput {
                // With the offset, so that a time that comes twice in a night is the right one.
                ["dateTime": .string(InternetTime.text(time.instant, in: time.zone) ?? time.civil.description), "timeZone": .string(time.zone.name)]
            }
            return (point(start), point(end))
        }
    }
}
