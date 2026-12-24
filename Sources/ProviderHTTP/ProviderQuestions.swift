package import CalendarCore
import Synchronization

/// Sends requests that change nothing. After a failure that may pass, it tries again a little later. When the provider asks for
/// a pause, nothing is sent until that is over.
package final class ProviderQuestions: Sendable {
    private static let attempts = 3

    private let connection: any ProviderConnection
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Instant
    private let pauseEnds = Mutex<Instant?>(nil)

    package init(_ connection: any ProviderConnection, clock: any Clock<Duration>, now: @escaping @Sendable () -> Instant) {
        self.connection = connection
        self.clock = clock
        self.now = now
    }

    /// Returns every answer that would be the same if it were asked again.
    /// - Parameter isAboutLimits: whether an answer means that there were too many requests. Status 429 always does.
    package func ask(
        _ request: ProviderRequest, to host: ProviderHost, isAboutLimits: (ProviderAnswer) -> Bool = { _ in false }
    ) async throws(SourceError) -> ProviderAnswer {
        guard !request.isChange else { throw .refused }
        var attempt = 1
        while true {
            if let end = pauseEnds.withLock({ $0 }), now() < end { throw .tooManyRequests }
            let problem: SourceError
            var pause = attempt
            do throws(ProviderFailure) {
                let answer = try await connection.send(request, to: host)
                if answer.status == 429 || isAboutLimits(answer) {
                    problem = .tooManyRequests
                } else if answer.status >= 500, answer.status != 507 {
                    problem = .unavailable
                } else {
                    return answer
                }
                pause = max(pause, answer.retryAfter ?? 0)
            } catch {
                switch error {
                case .notSent, .noAnswer: problem = .unavailable
                case .unreadable: throw .unreadable
                case .cancelled: throw .cancelled
                }
            }
            // An agent waits, so only for a short time.
            guard attempt < Self.attempts, pause <= 5 else {
                if problem == .tooManyRequests {
                    let end = Instant(secondsSince1970: now().secondsSince1970 + max(pause, 30))
                    pauseEnds.withLock { $0 = end }
                }
                throw problem
            }
            // Not all at the same moment.
            do { try await clock.sleep(for: .seconds(pause) + .milliseconds(Int.random(in: 0..<500))) } catch { throw .cancelled }
            attempt += 1
        }
    }
}
