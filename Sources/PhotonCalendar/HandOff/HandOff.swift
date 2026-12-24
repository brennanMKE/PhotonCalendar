// A smaller relative of PhotonMail's Sources/PhotonMail/HandOff at 6f7f440: every command has a stream of its own.

package import AgentInterface
import HTTPCore
import Synchronization

/// Why a request couldn't leave its command. It gets this at once.
package enum HandOffRefusal: Error, Sendable, Hashable {
    /// Too many commands of all agents are waiting.
    case full
    /// Too many commands of this agent are waiting.
    case agentLimit
    /// Not started yet, or shutting down.
    case closed
}

package struct HandOffLimits: Sendable {
    /// Most commands that are waiting, running or not yet fetched.
    package var places = 64
    /// Fewer than ``running``, so that one agent can't keep all others waiting.
    package var placesPerAgent = 3
    /// Most commands at the same time.
    package var running = 4
    package var time = Duration.seconds(30)

    package init() {}
}

/// How a command ended.
package enum HandOffOutcome<Reply: Sendable>: Sendable {
    case done(Reply)
    /// The agent's key was revoked meanwhile.
    case keyRefused
    /// It took longer than ``HandOffLimits/time``. It was stopped, unless the hand-off finishes what began.
    case tooSlow
    case shuttingDown
}

/// Takes commands from requests and runs them, so that no request waits for a calendar.
///
/// Requests call ``follow(_:from:)``, which returns at once. One task, ``run()``, owns everything that runs. Commands that
/// only read are stopped when nobody waits for them any more. Those that change something are finished once they began.
package final class HandOff<Command: Sendable, Reply: Sendable>: Sendable {
    package typealias Outcome = HandOffOutcome<Reply>

    private struct Job: Sendable {
        let agent: Agent
        let command: Command
        let outcome: BoundedAsyncQueue<Outcome>
        /// Never carries anything. It is finished when nobody waits for the outcome any more.
        let left: BoundedAsyncQueue<Void>
        let place: Place
    }

    /// What ended first.
    private enum Ending: Sendable { case outcome(Outcome), left }

    private let tokens: TokenRegistry
    private let limits: HandOffLimits
    private let finishes: Bool
    private let clock: any Clock<Duration>
    private let perform: @Sendable (Command, Agent) async -> Reply
    private let queue: BoundedAsyncQueue<Job>
    private let places: Places

    /// - Parameters:
    ///   - finishes: whether a command that began goes on when nobody waits for it, when it takes long, and while the server
    ///     drains. It gets ``HandOffOutcome/tooSlow`` after ``HandOffLimits/time`` all the same.
    ///   - perform: carries out a command. It must check the role itself, and end soon when it is cancelled. Calls overlap.
    package init(
        tokens: TokenRegistry, clock: any Clock<Duration> = ContinuousClock(), limits: HandOffLimits = HandOffLimits(), finishes: Bool = false,
        perform: @escaping @Sendable (Command, Agent) async -> Reply
    ) {
        self.tokens = tokens
        self.limits = limits
        self.finishes = finishes
        self.clock = clock
        self.perform = perform
        queue = BoundedAsyncQueue(capacity: limits.places)
        places = Places(limit: limits.places, perAgent: limits.placesPerAgent)
    }

    package var isOpen: Bool { places.isOpen }
    /// For tests.
    var placesTaken: Int { places.taken }

    // MARK: Called by requests

    package func follow(_ command: Command, from agent: Agent) throws(HandOffRefusal) -> Awaited<Reply> {
        let place = try places.take(for: agent.id)
        let job = Job(agent: agent, command: command, outcome: BoundedAsyncQueue(capacity: 1), left: BoundedAsyncQueue(capacity: 1), place: place)
        // There is room for each place, so this fails only when closed.
        guard queue.trySend(job) else { throw .closed }
        return Awaited(outcome: job.outcome, left: job.left, place: place)
    }

    /// Refuses new commands, stops those that are running, and lets ``run()`` end.
    package func shutDown() {
        places.close()
        queue.finish()
    }

    // MARK: The task that does the work

    /// Runs until ``shutDown()`` or until its task is cancelled. Call it once. No task is left when it returns.
    package func run() async {
        guard places.open() else { return }
        await withTaskGroup(of: Void.self) { group in
            var running = 0
            while true {
                if running == limits.running {
                    // One must end before the next is taken. Shutting down ends them all, so this doesn't wait then.
                    await group.next()
                    running -= 1
                }
                guard let job = await queue.next() else { break }
                guard places.isOpen, !Task.isCancelled else {
                    end(job, .shuttingDown)
                    break
                }
                group.addTask { await self.carryOut(job) }
                running += 1
            }
            if !finishes { group.cancelAll() }
        }
        shutDown()
        while let job = queue.tryNext() { end(job, .shuttingDown) }
    }

    private func finish(_ job: Job) async {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                self.end(job, await self.outcome(of: job))
                return true
            }
            group.addTask { [clock, limits] in
                do { try await clock.sleep(for: limits.time) } catch { return false }
                // Only for whoever waits. The work goes on.
                self.end(job, .tooSlow)
                return false
            }
            while let isDone = await group.next(), !isDone {}
            group.cancelAll()
        }
    }

    private func carryOut(_ job: Job) async {
        guard !finishes else { return await finish(job) }
        let ending = await withTaskGroup(of: Ending.self) { group in
            defer { group.cancelAll() }
            group.addTask { .outcome(await self.outcome(of: job)) }
            group.addTask {
                _ = await job.left.next()
                return .left
            }
            group.addTask { [clock, limits] in
                do { try await clock.sleep(for: limits.time) } catch { return .outcome(.shuttingDown) }
                return .outcome(.tooSlow)
            }
            group.addTask { [places] in
                await places.waitUntilClosed()
                return .outcome(.shuttingDown)
            }
            return await group.next()!
        }
        switch ending {
        // A task that is cancelled gives no proper answer.
        case .outcome(let outcome): end(job, Task.isCancelled ? .shuttingDown : outcome)
        case .left: end(job, .shuttingDown)
        }
    }

    private func outcome(of job: Job) async -> Outcome {
        guard tokens.isValid(job.agent) else { return .keyRefused }
        let reply = await perform(job.command, job.agent)
        // It may have taken long.
        return tokens.isValid(job.agent) ? .done(reply) : .keyRefused
    }

    private func end(_ job: Job, _ outcome: Outcome) {
        _ = job.outcome.trySend(outcome)
        job.outcome.finish()
    }
}

/// The outcome of a command, for the one task that waits for it.
///
/// Its place is taken until this is gone too. So an agent that doesn't fetch what it asked for can't ask for more
/// without limit.
package final class Awaited<Reply: Sendable>: Sendable {
    private let outcome: BoundedAsyncQueue<HandOffOutcome<Reply>>
    private let left: BoundedAsyncQueue<Void>
    private let place: Place

    fileprivate init(outcome: BoundedAsyncQueue<HandOffOutcome<Reply>>, left: BoundedAsyncQueue<Void>, place: Place) {
        self.outcome = outcome
        self.left = left
        self.place = place
    }

    deinit { left.finish() }

    /// The outcome, or `nil` if the task is cancelled.
    package func next() async -> HandOffOutcome<Reply>? { await outcome.next() }

    /// Nobody waits any more. Call it as soon as the connection is gone; dropping the last reference does the same.
    package func leave() { left.finish() }
}

/// A place that a command takes. It is given back when nobody holds this any more.
private final class Place: Sendable {
    private let places: Places
    private let agent: AgentID

    init(_ places: Places, _ agent: AgentID) {
        self.places = places
        self.agent = agent
    }

    deinit { places.release(agent) }
}

/// Counts the places. Requests share it, behind one short lock.
private final class Places: Sendable {
    private enum Phase { case notStarted, open, closed }

    private struct State {
        var phase = Phase.notStarted
        var taken = 0
        var byAgent: [AgentID: Int] = [:]
        var waiting: [Int: CheckedContinuation<Void, Never>] = [:]
        var nextID = 0
    }

    private let limit: Int
    private let perAgent: Int
    private let state = Mutex(State())

    init(limit: Int, perAgent: Int) {
        self.limit = limit
        self.perAgent = perAgent
    }

    var isOpen: Bool { state.withLock { $0.phase == .open } }
    var taken: Int { state.withLock { $0.taken } }

    func open() -> Bool {
        state.withLock { state in
            guard state.phase == .notStarted else { return false }
            state.phase = .open
            return true
        }
    }

    func close() {
        let waiting = state.withLock { state in
            state.phase = .closed
            defer { state.waiting = [:] }
            return state.waiting.values
        }
        for continuation in waiting { continuation.resume() }
    }

    /// Returns when closed or when the task is cancelled.
    func waitUntilClosed() async {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let isOver = state.withLock { state in
                    if state.phase == .closed || Task.isCancelled { return true }
                    state.waiting[id] = continuation
                    return false
                }
                if isOver { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiting.removeValue(forKey: id) }?.resume()
        }
    }

    func take(for agent: AgentID) throws(HandOffRefusal) -> Place {
        let refusal: HandOffRefusal? = state.withLock { state in
            guard state.phase == .open else { return .closed }
            guard state.taken < limit else { return .full }
            guard state.byAgent[agent, default: 0] < perAgent else { return .agentLimit }
            state.taken += 1
            state.byAgent[agent, default: 0] += 1
            return nil
        }
        if let refusal { throw refusal }
        return Place(self, agent)
    }

    func release(_ agent: AgentID) {
        state.withLock { state in
            state.taken -= 1
            let left = state.byAgent[agent, default: 1] - 1
            state.byAgent[agent] = left == 0 ? nil : left
        }
    }
}
