package import CalendarCore
package import Policy

/// What the owner's config says about their calendars.
package struct CalendarSetup: Sendable, Equatable {
    package struct Entry: Sendable, Equatable {
        /// The owner's own name for it. Agents see only this one, because the id is often an address.
        package let name: CalendarName
        package let id: CalendarID

        package init(name: CalendarName, id: CalendarID) {
            self.name = name
            self.id = id
        }
    }

    package let calendars: [Entry]
    /// Where the owner is. Their days begin and end there, and agents see times on its clock.
    package let zone: Zone
    package let known: KnownPeople

    package init(calendars: [Entry], zone: Zone, known: KnownPeople) {
        self.calendars = calendars
        self.zone = zone
        self.known = known
    }
}

/// What an agent wants to know.
package enum ReadingCommand: Sendable, Equatable {
    case calendars
    /// - Parameter names: `nil` for all that the role allows.
    case freeTimes(names: [CalendarName]?, range: TimeSpan, seconds: Int, hours: DayHours)
    case events(names: [CalendarName]?, range: TimeSpan)
    case event(name: CalendarName, id: EventID, key: OccurrenceKey?)
}

package struct ListedEvent: Sendable, Equatable {
    package let calendar: CalendarName
    package let view: EventView
}

package enum ReadingReply: Sendable, Equatable {
    case calendars([CalendarFacts])
    /// - Parameter range: what was looked at, which can be less than what was asked for.
    case freeTimes(LimitedList<TimeSpan>, in: [CalendarName], range: TimeSpan)
    /// - Parameter unclear: how many events that the role can see have dates that couldn't be worked out.
    case events(LimitedList<ListedEvent>, in: [CalendarName], range: TimeSpan, unclear: Int)
    case event(ListedEvent)
    case refused(Refusal.Answer)
    /// It isn't certain when the owner is busy.
    case uncertain
    case failed(SourceError)
    /// Without a record nothing is shown.
    case notRecorded
}
