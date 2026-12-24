package import AuditLog
package import CalendarCore
package import Policy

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
    package init(_ refusal: Refusal) {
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
        case .hasGuests: self.init("actionNotGranted", detail: Action.invite.code)
        case .hiddenDetail: self.init("hiddenDetail")
        case .notInvited: self.init("notInvited")
        case .eventNotComplete: self.init("eventNotComplete")
        }
    }
}

extension AuditRecord.Reason {
    package init(_ error: SourceError) {
        switch error {
        case .unavailable: self.init("providerUnavailable")
        case .loginRefused: self.init("loginRefused")
        case .refused: self.init("providerRefused")
        case .tooManyRequests: self.init("tooManyRequests")
        case .unreadable: self.init("answerUnreadable")
        case .cancelled: self.init("stopped")
        }
    }

    init(_ problem: WriteResult.Problem?) {
        switch problem {
        case .heldBack: self.init("heldBack")
        case .changedMeanwhile: self.init("changedMeanwhile")
        case .source(let error): self.init(error)
        case nil: self.init("notDone")
        }
    }

    /// Nil if the record itself is what failed.
    init?(_ refusal: DeskRefusal) {
        switch refusal {
        case .notRecorded: return nil
        case .role(let refusal): self.init(refusal)
        case .ledger(let refusal): self.init(refusal)
        case .notAuthorized: self.init("noRole")
        case .tooManyWaiting: self.init("tooManyWaiting")
        case .keyReused: self.init("keyReused")
        case .beingChecked: self.init("beingChecked")
        case .notFound: self.init("notFound")
        case .alreadyUsed: self.init("alreadyUsed")
        case .otherChange: self.init("otherChange")
        case .expired: self.init("expired")
        case .cancelled: self.init("cancelled")
        case .notApproved: self.init("notApproved")
        case .approvalNowNeeded: self.init("approvalNowNeeded")
        }
    }

    private init(_ refusal: ChangeRefusal) {
        switch refusal {
        case .stopped: self.init("changesStopped")
        case .overLimit(.changesPerHour): self.init("overLimit", detail: "changesPerHour")
        case .overLimit(.guestsPerDay): self.init("overLimit", detail: "guestsPerDay")
        case .overLimit(.allAgents): self.init("overLimit", detail: "allAgents")
        case .repeated: self.init("repeated")
        case .keyReused: self.init("keyReused")
        case .ledger: self.init("ledgerUnusable")
        }
    }
}
