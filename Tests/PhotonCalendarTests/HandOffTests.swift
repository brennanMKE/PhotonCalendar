import AgentInterface
import CalendarTestSupport
import Synchronization
import Testing

@testable import PhotonCalendar

@Suite(.timeLimit(.minutes(1))) struct HandOffTests {
    /// Commands that wait until a test lets them go on, or until they are cancelled.
    private final class Work: Sendable {
        private struct State {
            var isOpen = false
            var started: [String] = []
            var stopped: [String] = []
        }
        private let state = Mutex(State())
        var started: [String] { state.withLock { $0.started } }
        var stopped: [String] { state.withLock { $0.stopped } }
        func letGo() { state.withLock { $0.isOpen = true } }

        func perform(_ command: String) async -> String {
            state.withLock { $0.started.append(command) }
            while !state.withLock({ $0.isOpen }) {
                if Task.isCancelled {
                    state.withLock { $0.stopped.append(command) }
                    return "stopped"
                }
                await Task.yield()
            }
            return "did \(command)"
        }
    }

    private struct Setup {
        let work = Work()
        let tokens = TokenRegistry()
        let clock = ManualClock()
        let handOff: HandOff<String, String>
        let agents: [Agent]

        init(finishes: Bool = false, _ change: (inout HandOffLimits) -> Void = { _ in }) throws {
            var limits = HandOffLimits()
            change(&limits)
            handOff = HandOff(tokens: tokens, clock: clock, limits: limits, finishes: finishes) { [work] command, _ in await work.perform(command) }
            agents = (0..<40).map { Agent(id: AgentID("agent\($0)"), tokenID: "t\($0)") }
            for agent in agents { try tokens.add(StoredToken(agent: agent, hash: AgentToken.random().hash)) }
        }

        /// Returns only after ``HandOff/run()`` has ended, and so every task of it.
        func run(_ body: () async throws -> Void) async throws {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { await handOff.run() }
                await until { handOff.isOpen }
                defer { handOff.shutDown() }
                try await body()
            }
        }
    }

    private static func until(_ condition: () -> Bool) async { while !condition() { await Task.yield() } }
    private func until(_ condition: () -> Bool) async { await Self.until(condition) }

    private func text(_ outcome: HandOffOutcome<String>?) -> String {
        switch outcome {
        case .done(let text): text
        case .keyRefused: "keyRefused"
        case .tooSlow: "tooSlow"
        case .shuttingDown: "shuttingDown"
        case nil: "nil"
        }
    }

    @Test func aCommandReturnsItsReply() async throws {
        let setup = try Setup()
        try await setup.run {
            let first = try setup.handOff.follow("a", from: setup.agents[0]), second = try setup.handOff.follow("b", from: setup.agents[1])
            // Neither waits for the other.
            await until { setup.work.started.count == 2 }
            setup.work.letGo()
            #expect(text(await second.next()) == "did b")
            #expect(text(await first.next()) == "did a")
        }
    }

    /// A change goes on when nobody waits for it, when it takes long, and while the server drains.
    @Test func whatChangesSomethingIsFinished() async throws {
        let setup = try Setup(finishes: true)
        try await setup.run {
            let left = try setup.handOff.follow("left", from: setup.agents[0]), slow = try setup.handOff.follow("slow", from: setup.agents[1])
            await until { setup.work.started.count == 2 }
            left.leave()
            await until { setup.clock.sleeperCount == 2 }
            setup.clock.advance(by: .seconds(30))
            #expect(text(await slow.next()) == "tooSlow")
            let last = try setup.handOff.follow("last", from: setup.agents[2])
            await until { setup.work.started.count == 3 }
            setup.handOff.shutDown()
            #expect(throws: HandOffRefusal.closed) { try setup.handOff.follow("new", from: setup.agents[3]) }
            setup.work.letGo()
            #expect(text(await last.next()) == "did last")
        }
        #expect(setup.work.stopped.isEmpty && setup.work.started.count == 3 && setup.handOff.placesTaken == 0)
    }

    @Test func refusedAtOnceWhenFull() async throws {
        let setup = try Setup { $0.places = 5 }
        try await setup.run {
            var waiting: [Awaited<String>] = []
            for _ in 0..<3 { waiting.append(try setup.handOff.follow("a", from: setup.agents[0])) }
            #expect(throws: HandOffRefusal.agentLimit) { try setup.handOff.follow("a", from: setup.agents[0]) }
            // The first agent can't keep the others out.
            for number in 1...2 { waiting.append(try setup.handOff.follow("b", from: setup.agents[number])) }
            #expect(throws: HandOffRefusal.full) { try setup.handOff.follow("c", from: setup.agents[3]) }
            // One agent's three leave room for a fourth that runs.
            await until { setup.work.started.contains("b") }
            #expect(setup.handOff.placesTaken == 5)
            withExtendedLifetime(waiting) {}
        }
        #expect(setup.handOff.placesTaken == 0)
    }

    @Test func aReplyNobodyFetchedKeepsItsPlace() async throws {
        let setup = try Setup { $0.placesPerAgent = 1 }
        setup.work.letGo()
        try await setup.run {
            var first: Awaited<String>? = try setup.handOff.follow("a", from: setup.agents[0])
            await until { setup.work.started == ["a"] }
            #expect(throws: HandOffRefusal.agentLimit) { try setup.handOff.follow("b", from: setup.agents[0]) }
            #expect(text(await first?.next()) == "did a")
            first = nil
            await until { setup.handOff.placesTaken == 0 }
            _ = try setup.handOff.follow("b", from: setup.agents[0])
        }
    }

    @Test func leavingStopsTheCommand() async throws {
        let setup = try Setup()
        try await setup.run {
            let first = try setup.handOff.follow("a", from: setup.agents[0])
            await until { setup.work.started == ["a"] }
            first.leave()
            await until { setup.work.stopped == ["a"] }
            // Dropping it does the same.
            var second: Awaited<String>? = try setup.handOff.follow("b", from: setup.agents[0])
            await until { setup.work.started == ["a", "b"] }
            _ = second
            second = nil
            await until { setup.work.stopped == ["a", "b"] }
        }
    }

    @Test func aRevokedKeyCountsWhenTheCommandRuns() async throws {
        let setup = try Setup { $0.running = 1 }
        try await setup.run {
            let running = try setup.handOff.follow("a", from: setup.agents[0])
            await until { setup.work.started == ["a"] }
            let waiting = try setup.handOff.follow("b", from: setup.agents[1])
            #expect(setup.tokens.revoke("t0") && setup.tokens.revoke("t1"))
            setup.work.letGo()
            #expect(text(await running.next()) == "keyRefused")
            #expect(text(await waiting.next()) == "keyRefused")
            #expect(setup.work.started == ["a"])
        }
    }

    @Test func aSlowCommandIsStopped() async throws {
        let setup = try Setup()
        try await setup.run {
            let command = try setup.handOff.follow("a", from: setup.agents[0])
            await setup.clock.waitForSleeper(within: .seconds(30))
            setup.clock.advance(by: .seconds(30))
            #expect(text(await command.next()) == "tooSlow")
            #expect(setup.work.stopped == ["a"])
        }
    }

    @Test func shuttingDownAnswersEverybody() async throws {
        let setup = try Setup()
        #expect(throws: HandOffRefusal.closed) { try setup.handOff.follow("early", from: setup.agents[0]) }
        var waiting: [Awaited<String>] = []
        try await setup.run {
            for number in 0..<20 { waiting.append(try setup.handOff.follow("\(number)", from: setup.agents[number])) }
            await until { setup.work.started.count == 4 }
        }
        // Everything has ended by now.
        #expect(setup.work.started.count == 4 && setup.work.stopped.count == 4)
        for command in waiting { #expect(text(await command.next()) == "shuttingDown") }
        #expect(throws: HandOffRefusal.closed) { try setup.handOff.follow("late", from: setup.agents[0]) }
        #expect(setup.clock.sleeperCount == 0)
    }

    @Test func cancellingTheTaskDoesTheSame() async throws {
        let setup = try Setup()
        let run = Task { await setup.handOff.run() }
        await until { setup.handOff.isOpen }
        let command = try setup.handOff.follow("a", from: setup.agents[0])
        await until { setup.work.started == ["a"] }
        run.cancel()
        await run.value
        #expect(text(await command.next()) == "shuttingDown")
        #expect(!setup.handOff.isOpen)
    }
}
