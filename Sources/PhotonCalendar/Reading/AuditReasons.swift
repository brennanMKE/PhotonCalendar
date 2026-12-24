import AuditLog
import CalendarCore
import Policy

extension Policy.Action {
    fileprivate var code: StaticString {
        switch self {
        case .availability: "availability"
        case .read: "read"
        case .propose: "propose"
        case .edit: "edit"
        case .invite: "invite"
        case .respond: "respond"
        }
    }
}

extension AuditRecord.Reason {
    init(_ refusal: Refusal) {
        switch refusal {
        case .actionNotGranted(let action): self.init("actionNotGranted", detail: action.code)
        case .calendarNotAllowed: self.init("calendarNotAllowed")
        case .notFound: self.init("notFound")
        case .eventOutsideWindow: self.init("eventOutsideWindow")
        case .privateEvent: self.init("privateEvent")
        case .unknownOrganizer: self.init("unknownOrganizer")
        case .timeOutsideWindow: self.init("timeOutsideWindow")
        case .sharedCalendar: self.init("sharedCalendar")
        case .calendarNotWritable: self.init("calendarNotWritable")
        case .tooManyGuests(let limit): self.init("tooManyGuests", limit: limit)
        case .notOrganizer: self.init("notOrganizer")
        case .notInvited: self.init("notInvited")
        case .eventNotComplete: self.init("eventNotComplete")
        }
    }

    init(_ error: SourceError) {
        switch error {
        case .unavailable: self.init("providerUnavailable")
        case .loginRefused: self.init("loginRefused")
        case .refused: self.init("providerRefused")
        case .tooManyRequests: self.init("tooManyRequests")
        case .unreadable: self.init("answerUnreadable")
        case .cancelled: self.init("stopped")
        }
    }
}
