/// How much work a whole task may take, however many rules it has: a list of events, one object, or an expansion.
///
/// Everybody can send an invitation, and work that never waits can't be stopped by a time limit.
package final class WorkLimit {
    /// About how many days may still be looked at.
    private(set) var left: Int

    /// The default takes about two seconds.
    package init(_ days: Int = 1_000_000) { left = days }

    func spend(_ days: Int) throws(RepeatError) {
        left -= days
        guard left >= 0 else {
            left = 0
            throw .tooMuchWork
        }
    }

    /// Lets a part of the task take only so much.
    func part<Value>(_ most: Int, _ body: (WorkLimit) -> Value) -> Value {
        let part = WorkLimit(min(most, left)), before = part.left
        defer { left -= before - part.left }
        return body(part)
    }
}
