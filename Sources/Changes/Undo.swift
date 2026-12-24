package import CalendarCore
import HTTPCore

/// Why a change can't be undone.
package enum UndoProblem: Error, Sendable, Equatable {
    /// The ledger doesn't have it, or not any more.
    case notFound
    /// It is being made, or nothing came of it.
    case notDone
    /// Its earlier version was dropped, because there are many newer changes.
    case tooOld
    /// Nobody knows what it did, or which version it made.
    case notCertain
    /// Somebody changed the event after it. That stays.
    case changedMeanwhile
    case ledger(LedgerError)
    case source(SourceError)
    case desk(DeskRefusal)
}

/// What puts back the version before a change. Only made from what the ledger wrote down, so it can't be another change.
package struct PlannedUndo: Sendable, Equatable {
    /// Of the change in the ledger.
    package let number: Int
    package let change: PlannedChange
    /// Always the same for the same change, so that it is undone at most once.
    let operation: ChangeOperation

    init(_ record: ChangeLedger.Record) throws(UndoProblem) {
        guard record.outcome == .done || record.outcome == .unknown else { throw .notDone }
        guard let steps = record.steps else { throw .tooOld }
        let id = SHA256.digest(Array("photoncalendar-undo-1 \(record.id) ".utf8) + SHA256.bytes(record.operation.id))
        // Its content is always the same too, because it is made of the record.
        let operation = ChangeOperation(id: id, content: record.hash)
        guard let change = PlannedChange(undoing: steps, record, newID: operation.newEventID) else { throw .notCertain }
        self.number = record.id
        self.change = change
        self.operation = operation
    }

    private init(_ number: Int, _ change: PlannedChange, _ operation: ChangeOperation) { (self.number, self.change, self.operation) = (number, change, operation) }

    /// The same, but the owner is told of these people: guests of single dates of the series, whom the ledger doesn't know.
    package func telling(_ people: Set<EmailAddress>) -> PlannedUndo {
        let change = PlannedChange(
            calendar: change.calendar, scope: change.scope, steps: change.steps, sideEffects: change.sideEffects, requests: [], otherPeople: people)
        return PlannedUndo(number, change, operation)
    }
}

extension PlannedChange {
    /// Nil if nothing is known well enough to be put back.
    ///
    /// The steps keep their order. For a series that was split, that means that its later dates come back before the new event
    /// goes: if the connection breaks between them, there is too much in the calendar, and nothing is lost.
    fileprivate init?(undoing old: [Step], _ record: ChangeLedger.Record, newID: EventID) {
        var steps: [Step] = [], effects: Set<SideEffect> = [], scope = record.scope
        if scope == .thisAndLater { scope = .all }
        for (step, version) in zip(old, record.versions) {
            switch step {
            case .add(let id, let new):
                guard let version else { continue }
                steps.append(.remove(Target(event: id, version: version, date: nil), old: new))
                if new.repeats != nil { scope = .all }
            case .replace(let target, let old, let new):
                guard let version else { continue }
                steps.append(.replace(Target(event: target.event, version: version, date: target.date), old: new, new: old))
            case .answer(let target, let invitation, let old, let new):
                guard let version else { continue }
                steps.append(.answer(Target(event: target.event, version: version, date: target.date), invitation, old: new, new: old))
            case .remove(_, let old):
                // It never has a version. A provider doesn't take the old id again.
                guard record.outcome == .done else { continue }
                steps.append(.add(newID, old))
                effects.insert(.comesBackAsNew)
                scope = nil
            }
        }
        guard !steps.isEmpty else { return nil }
        if steps.count < old.count { effects.insert(.restUnknown) }
        let isAnswer = if case .answer = old.first { true } else { false }
        if !isAnswer, record.scope == .all || record.scope == .thisAndLater || scope == .all { effects.insert(.datesChangedAlone) }
        self.init(calendar: record.calendar, scope: scope, steps: steps, sideEffects: effects, requests: [])
    }

    /// Guests hear of it. Dates that were changed by themselves may have guests that the ledger doesn't know.
    var undoNeedsApproval: Bool {
        !people.isEmpty || sideEffects.contains(.datesChangedAlone) || steps.contains { if case .answer = $0 { true } else { false } }
    }
}

extension ChangeOperation {
    /// The id of the event that the command adds. Always the same, so that a provider that has it already refuses it.
    package var newEventID: EventID {
        // Google allows the letters a to v and digits.
        let hash = SHA256.digest(Array("photoncalendar-event-1".utf8) + SHA256.bytes(id))
        return EventID("pc" + SHA256.hex(hash).prefix(40))!
    }
}
