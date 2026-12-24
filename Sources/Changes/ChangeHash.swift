import CalendarCore

/// SHA-256 of a change. Each part has its length before it, and each kind a number of its own, so no two different
/// changes give the same input. It starts with "photoncalendar-change-1".
struct ChangeHash {
    static func of(_ calendar: CalendarID, _ scope: ChangeScope?, _ steps: [PlannedChange.Step], _ otherPeople: Set<EmailAddress>) -> SIMD8<UInt32> {
        var hash = ChangeHash()
        hash.add("photoncalendar-change-1")
        hash.add(calendar.value)
        let dates: UInt8 = switch scope { case nil: 0; case .thisOne: 1; case .thisAndLater: 2; case .all: 3 }
        hash.add(kind: dates)
        hash.add(number: steps.count)
        for step in steps {
            switch step {
            case .add(let id, let content):
                hash.add(kind: 1)
                hash.add(id.value)
                hash.add(content)
            case .replace(let target, let old, let new):
                hash.add(kind: 2)
                hash.add(target)
                hash.add(old)
                hash.add(new)
            case .remove(let target, let old):
                hash.add(kind: 3)
                hash.add(target)
                hash.add(old)
            case .answer(let target, let invitation, let old, let new):
                hash.add(kind: 4)
                hash.add(target)
                hash.add(invitation.time)
                hash.add(invitation.repeats)
                for text in [invitation.title, invitation.place, invitation.organizer?.text.untrustedValue ?? ""] { hash.add(text) }
                for answer in [old, new] {
                    let number: UInt8 = switch answer { case .none: 0; case .accepted: 1; case .tentative: 2; case .declined: 3 }
                    hash.add(kind: number)
                }
            }
        }
        hash.add(number: otherPeople.count)
        for person in otherPeople.map(\.text.untrustedValue).sorted() { hash.add(person) }
        return SHA256.digest(hash.bytes)
    }

    private var bytes: [UInt8] = []

    private mutating func add(kind: UInt8) { bytes.append(kind) }
    private mutating func add(_ flag: Bool) { bytes.append(flag ? 1 : 0) }
    private mutating func add(number: Int) { for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: number >> shift)) } }

    private mutating func add(_ text: String) {
        add(number: text.utf8.count)
        bytes += text.utf8
    }

    private mutating func add(_ target: PlannedChange.Target) {
        add(target.event.value)
        add(target.version.value)
        add(target.date?.description ?? "")
    }

    private mutating func add(_ repeats: Repeats?) {
        let lines = repeats?.lines ?? []
        add(repeats != nil)
        add(number: lines.count)
        for line in lines { add(line) }
    }

    private mutating func add(_ time: EventTime) {
        switch time.kind {
        case .allDay(let start, let end):
            add(kind: 1)
            add(start.description)
            add(end.description)
        case .timed(let start, let end):
            add(kind: 2)
            for time in [start, end] {
                add(time.civil.description)
                add(time.zone.name)
                add(time.isSecond)
                // Also the moment, which depends on the rules of the zone.
                add(number: time.instant.secondsSince1970)
            }
        }
    }

    private mutating func add(_ content: EventContent) {
        add(content.time)
        add(content.repeats)
        for text in [content.title, content.place, content.notes] { add(text) }
        add(number: content.guests.count)
        for guest in content.guests {
            add(guest.address.text.untrustedValue)
            add(guest.isOptional)
        }
        let visibility: UInt8 = switch content.visibility { case .standard: 0; case .everyone: 1; case .onlyOwner: 2 }
        add(kind: visibility)
        add(content.isBusy)
    }
}
