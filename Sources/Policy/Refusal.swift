/// Why something was refused. It is for the owner's audit log and holds no text from an event.
///
/// **An agent only gets ``answer``.** The reason would tell it about events that it can't see.
package enum Refusal: Error, Sendable, Hashable {
    case actionNotGranted(Action)
    case calendarNotAllowed
    /// There is no such event.
    case notFound
    /// The event lies outside the days that the role can see.
    case eventOutsideWindow
    case privateEvent
    case unknownOrganizer
    /// The time asked for lies outside the days that the role can see or change. For a repeating event without
    /// approval, all dates count.
    case timeOutsideWindow
    /// Others can see the calendar, and the role doesn't name it.
    case sharedCalendar
    /// The provider doesn't let the owner write there.
    case calendarNotWritable
    case tooManyGuests(limit: Int)
    /// Somebody else made the event, so only they can change it.
    case notOrganizer
    /// The event has guests, and the role can't change such events.
    case hasGuests
    /// The agent wants to replace something that the role hides. It would be lost without anybody noticing, and a guess would be answered.
    case hiddenDetail(Detail)
    /// The owner isn't invited.
    case notInvited
    /// Parts of the event weren't read because it is too large, or its repeats weren't understood. Writing it back
    /// would lose them.
    case eventNotComplete

    /// What an agent may be told.
    package enum Answer: Sendable, Hashable {
        /// Also for everything that exists but is outside the role.
        case notFound
        case actionNotGranted(Action)
        case timeOutsideWindow(daysBack: Int, daysAhead: Int)
        case calendarReadOnly
        case tooManyGuests(limit: Int)
        case notOrganizer
        /// Not why, because the role hides that.
        case eventNotChangeable
        case hiddenDetail(Detail)
        case notInvited
        case eventNotComplete
    }

    package func answer(for role: Role) -> Answer {
        switch self {
        case .calendarNotAllowed, .notFound, .eventOutsideWindow, .privateEvent, .unknownOrganizer: .notFound
        // These depend only on the role and on what the agent itself gave or can see.
        case .actionNotGranted(let action): .actionNotGranted(action)
        case .timeOutsideWindow: .timeOutsideWindow(daysBack: role.daysBack, daysAhead: role.daysAhead)
        case .sharedCalendar, .calendarNotWritable: .calendarReadOnly
        case .tooManyGuests(let limit): .tooManyGuests(limit: limit)
        // The guests and the organizer are one detail.
        case .notOrganizer: role.details.contains(.guests) ? .notOrganizer : .eventNotChangeable
        case .hasGuests: role.details.contains(.guests) ? .actionNotGranted(.invite) : .eventNotChangeable
        case .hiddenDetail(let detail): .hiddenDetail(detail)
        case .notInvited: .notInvited
        case .eventNotComplete: .eventNotComplete
        }
    }
}
