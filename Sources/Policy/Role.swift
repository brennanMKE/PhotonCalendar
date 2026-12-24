package import CalendarCore

/// Something an agent can do. **No action includes another**: a role has exactly those it names.
package enum Action: String, Sendable, Hashable, CaseIterable {
    /// See when the owner is busy, and nothing else.
    case availability
    /// See events: their time, title and place, and the details that the role names. Changing or removing an
    /// event and answering an invitation need it too, because the agent has to know the event.
    case read
    /// Suggest an event without guests, or a change to one. The owner always decides.
    case propose
    /// Add, change and remove events without guests, without asking.
    case edit
    /// The same for events with guests. The owner always has to approve it.
    case invite
    /// Answer an invitation. The owner always has to approve it.
    case respond
}

/// A part of an event that is left out unless the role names it.
package enum Detail: String, Sendable, Hashable, CaseIterable {
    case notes
    /// Guests, their answers, and the organizer.
    case guests
    /// Whoever has the link can join. Without this, links are also taken out of the title, place and notes.
    case meetingLinks
    /// Names only. The files can't be read.
    case attachmentNames
}

/// Why a role can't be made. Holds no text from the config.
package enum RoleError: Error, Sendable, Hashable {
    package enum Part: Sendable, Hashable { case role, calendar }
    package enum Number: Sendable, Hashable { case daysBack, daysAhead, changesPerHour, guestsPerEvent, guestsPerDay }

    case empty(Part)
    case tooLong(Part, limit: Int)
    case controlCharacter(Part)
    case tooManyCalendars(limit: Int)
    case outOfRange(Number, limit: Int)
    /// These details can only be seen by a role that can read.
    case detailsWithoutRead
    /// `respond` alone could never find an invitation.
    case respondWithoutRead
}

/// The owner's name for a calendar. Compared byte for byte.
package struct CalendarName: Sendable, Hashable, CustomStringConvertible {
    /// Longest name, in bytes of UTF-8.
    package static let limit = 128
    private let bytes: [UInt8]

    package init(_ text: String) throws(RoleError) { bytes = try checked(text, as: .calendar, limit: Self.limit) }

    package var description: String { String(decoding: bytes, as: UTF8.self) }
}

/// What a role may do, and with which events.
///
/// It is checked when made and can't be changed, so a role that exists is valid. Every limit on what can be seen
/// has to be given: there is no default that allows more. The decisions are in `Decisions.swift`.
package struct Role: Sendable, Equatable {
    package enum Calendars: Sendable, Equatable {
        /// All of the owner's calendars. Those that others can see are only for looking at.
        case any
        /// Only these. An empty set allows none.
        case only(Set<CalendarName>)
    }

    package enum Limit {
        package static let name = 128, calendars = 100
        /// 100 years.
        package static let days = 36_525
        /// No role can have more, whatever the configuration says.
        package static let changesPerHour = 200, guestsPerEvent = 50, guestsPerDay = 100
    }

    /// For showing. Decisions don't use it.
    package let name: String
    package let actions: Set<Action>
    package let calendars: Calendars
    package let daysBack: Int
    package let daysAhead: Int
    package let details: Set<Detail>
    /// Otherwise a private event is shown only as "busy".
    package let seesPrivateEvents: Bool
    /// Otherwise events from people the owner doesn't know are hidden, because anybody can send an invitation with
    /// instructions for agents in it.
    package let seesUnknownOrganizers: Bool
    /// Counted in `Changes`, not here, like ``guestsPerDay``.
    package let changesPerHour: Int
    package let guestsPerEvent: Int
    package let guestsPerDay: Int

    package init(
        name: String, actions: Set<Action>, calendars: Calendars, daysBack: Int, daysAhead: Int, details: Set<Detail> = [],
        seesPrivateEvents: Bool = false, seesUnknownOrganizers: Bool = false,
        changesPerHour: Int = 20, guestsPerEvent: Int = 10, guestsPerDay: Int = 20
    ) throws(RoleError) {
        _ = try checked(name, as: .role, limit: Limit.name)
        if case .only(let names) = calendars, names.count > Limit.calendars { throw .tooManyCalendars(limit: Limit.calendars) }
        let numbers: [(RoleError.Number, Int, Int)] = [
            (.daysBack, daysBack, Limit.days), (.daysAhead, daysAhead, Limit.days), (.changesPerHour, changesPerHour, Limit.changesPerHour),
            (.guestsPerEvent, guestsPerEvent, Limit.guestsPerEvent), (.guestsPerDay, guestsPerDay, Limit.guestsPerDay),
        ]
        for (number, value, limit) in numbers where !(0...limit).contains(value) { throw .outOfRange(number, limit: limit) }
        if !actions.contains(.read) {
            guard details.isEmpty, !seesPrivateEvents, !seesUnknownOrganizers else { throw .detailsWithoutRead }
            guard !actions.contains(.respond) else { throw .respondWithoutRead }
        }
        self.name = name
        self.actions = actions
        self.calendars = calendars
        self.daysBack = daysBack
        self.daysAhead = daysAhead
        self.details = details
        self.seesPrivateEvents = seesPrivateEvents
        self.seesUnknownOrganizers = seesUnknownOrganizers
        self.changesPerHour = changesPerHour
        self.guestsPerEvent = guestsPerEvent
        self.guestsPerDay = guestsPerDay
    }

    /// The time that the role can see and change.
    package func window(now: Instant) -> TimeSpan {
        TimeSpan(from: Instant(secondsSince1970: now.secondsSince1970 - daysBack * 86_400),
             to: Instant(secondsSince1970: now.secondsSince1970 + daysAhead * 86_400))!
    }
}

/// The bytes of a name that isn't empty or too long and has no ASCII control characters.
private func checked(_ text: String, as part: RoleError.Part, limit: Int) throws(RoleError) -> [UInt8] {
    guard !text.isEmpty else { throw .empty(part) }
    guard text.utf8.count <= limit else { throw .tooLong(part, limit: limit) }
    guard text.utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) else { throw .controlCharacter(part) }
    return Array(text.utf8)
}
