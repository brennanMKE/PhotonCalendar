package import CalendarCore

/// What an agent or the owner asked for, and what was decided or came of it.
///
/// There is no field for free text, so an event's words, links, guests and an agent's key have no place here. The
/// only text is the owner's own names for agents and calendars. An event is named by a hash of its id, because
/// whoever made the event may have chosen the id.
package struct AuditRecord: Sendable, Equatable {
    /// A name from the config.
    package struct Name: Sendable, Hashable {
        package static let limit = 128
        let text: String

        package init(_ text: String) throws(AuditLogError) {
            guard text.utf8.count <= Self.limit else { throw .tooLong(limit: Self.limit) }
            self.text = text
        }
    }

    package enum Who: Sendable, Hashable {
        case agent(Name)
        case owner
    }

    package enum Action: String, Sendable, Hashable, CaseIterable {
        case calendars, availability, list, read
        /// An agent asked for a change. ``Result/allowed`` means that it was accepted, not that it was made.
        case propose, add, change, remove, answer
        /// An agent took back a change that was still waiting.
        case cancel
        /// The owner's decisions.
        case approve, reject, undo, stop, resume
        /// A change waited too long.
        case expire
        /// The change is sent to the provider. ``Result/allowed`` comes before it, another result after it.
        case write
    }

    package enum Result: Sendable, Equatable {
        /// Permitted, and about to be done.
        case allowed
        case refused(Reason)
        case done
        case failed(Reason)
        /// It may have been done, such as a change whose connection broke at the end.
        case unknown
    }

    /// Why. Made only of text that stands in the program's code, so that nothing from outside can get in.
    package struct Reason: Sendable, Equatable, CustomStringConvertible {
        package let description: String

        package init(_ code: StaticString, detail: StaticString? = nil, limit: Int? = nil) {
            description = "\(code)" + (detail.map { ":\($0)" } ?? "") + (limit.map { ":\($0)" } ?? "")
        }
    }

    package let time: Instant
    package let who: Who
    package let action: Action
    package let calendar: Name?
    /// The first half of the SHA-256 of the event's id.
    let event: String?
    /// The hash of the change, as in the approval and the ledger. It connects the records of one change.
    package let change: SIMD8<UInt32>?
    /// How many people the change reaches, without the owner.
    package let guests: Int?
    package let result: Result

    package init(
        time: Instant, who: Who, action: Action, calendar: Name? = nil, event: EventID? = nil, change: SIMD8<UInt32>? = nil, guests: Int? = nil,
        result: Result
    ) {
        self.time = time
        self.who = who
        self.action = action
        self.calendar = calendar
        self.event = event.map { String(SHA256.hex(SHA256.digest(Array($0.value.utf8))).prefix(32)) }
        self.change = change
        self.guests = guests
        self.result = result
    }

    /// Whether the record must be on the disk itself before the action goes on, so that it also survives a power
    /// cut: for a change, and for the owner's decision before it. Any other record is handed to the system. It
    /// survives a crash of PhotonCalendar, but a power cut may lose the last ones.
    package var mustReachDisk: Bool {
        switch action {
        case .approve, .write, .undo: true
        default: false
        }
    }
}
