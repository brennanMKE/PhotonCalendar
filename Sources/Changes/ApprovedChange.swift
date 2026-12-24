// Follows PhotonMail's Sources/Outbox/ApprovedMessage.swift at 6f7f440. Security fixes go to both.

package import CalendarCore
import Synchronization

/// Proof that the owner approved one exact change. ``ChangeDesk/approve(_:)`` uses it up.
///
/// **Who may make one.** Only code that has just made sure that the owner, a person, saw this change's ``ChangeSummary`` and
/// agreed to it. No agent, no request with an agent's key, no timer and no setting may lead to one. **Nothing in
/// PhotonCalendar makes one yet** (#0028), so no change that needs an approval can be made. The initializer is `internal`, so
/// that other targets can't call it.
package struct OwnerProof: ~Copyable, Sendable {
    let id: ChangeID
    let hash: SIMD8<UInt32>

    /// Read the rule above before calling this.
    init(id: ChangeID, hash: SIMD8<UInt32>) {
        self.id = id
        self.hash = hash
    }
}

/// A change that may be made once, now. A provider accepts nothing else.
///
/// Only the desk makes one, right after all checks, and only with a permit from the ledger. It can't be copied, and its
/// steps can be taken only once.
package struct ApprovedChange: ~Copyable, Sendable {
    package let calendar: CalendarID
    /// Guests of single dates of a series who may be told. If a date has another guest by now, nothing may be sent.
    package let otherPeople: Set<EmailAddress>
    private let steps: [PlannedChange.Step]
    private let permit: ChangePermit
    private let isAllowed: @Sendable () -> Bool
    private let isTaken = Atomic(false)

    init(_ change: PlannedChange, permit: consuming ChangePermit, isAllowed: @escaping @Sendable () -> Bool) {
        calendar = change.calendar
        otherPeople = change.otherPeople
        steps = change.steps
        self.permit = permit
        self.isAllowed = isAllowed
    }

    /// Returns `nil` from the second call on, so that nobody makes the change again after a failure.
    package func take() -> [PlannedChange.Step]? {
        isTaken.exchange(true, ordering: .acquiringAndReleasing) ? nil : steps
    }

    /// Check it right before each request that changes something, and don't send that if it is `false`. It asks for the stop
    /// switch, the role, the key and a cancellation. Doesn't wait.
    package var mayChange: Bool { isAllowed() && permit.mayChange }

    consuming func finish(_ outcome: ChangeOutcome, versions: [EventVersion?]) async throws(LedgerError) {
        try await permit.finish(outcome, versions: versions)
    }
}

/// What became of a change that was handed to a provider.
package struct WriteResult: Sendable, Equatable {
    package enum Problem: Sendable, Hashable {
        /// ``ApprovedChange/mayChange`` was `false`.
        case heldBack
        /// Somebody changed the event after the agent saw it. An approval of the old one is worth nothing.
        case changedMeanwhile
        case source(SourceError)
    }

    /// If only some of the steps were made, or in doubt, it is ``ChangeOutcome/unknown``.
    package let outcome: ChangeOutcome
    /// What each step made of its event, as far as it is known.
    package let versions: [EventVersion?]
    /// Why it wasn't done, or isn't certain.
    package let problem: Problem?

    package init(_ outcome: ChangeOutcome, versions: [EventVersion?] = [], problem: Problem? = nil) {
        self.outcome = outcome
        self.versions = versions
        self.problem = problem
    }
}

/// Makes changes at one provider. `GoogleCalendar` and `CalDAV` do it; this module can't import them.
package protocol CalendarWriter: Sendable {
    /// Makes the change at most once and says what became of it. Each step holds only for the version that it names.
    nonisolated(nonsending) func make(_ change: borrowing ApprovedChange) async -> WriteResult
}

/// What became of one step.
package enum StepResult: Sendable, Equatable {
    case done(EventVersion?)
    /// Nothing changed.
    case not(WriteResult.Problem)
    case unknown(WriteResult.Problem)
}

/// A writer that makes the steps one after the other, and stops at the first that isn't certainly done.
package protocol StepWriter: CalendarWriter {
    /// Throws only before anything was sent that changes something.
    nonisolated(nonsending) func make(_ step: PlannedChange.Step, _ change: borrowing ApprovedChange) async throws(SourceError) -> StepResult
}

extension StepWriter {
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
}
