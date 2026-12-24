import CalendarCore

extension AuditRecord {
    /// The line without its end, to show it to the owner.
    package var text: String { String(decoding: line().dropLast(), as: UTF8.self) }

    /// The record as one line of JSON. The fields always have this order, and the ones without a value are `null`:
    ///
    ///     {"time":"2026-12-24T16:28:00Z","who":"planner","action":"add","calendar":"home","event":null,
    ///      "change":null,"guests":null,"result":"refused","reason":"timeOutsideWindow"}
    ///
    /// The owner is `null` in `who`, so that no agent can be named like the owner.
    func line() -> [UInt8] {
        let (name, reason): (String, Reason?) = switch result {
        case .allowed: ("allowed", nil)
        case .refused(let reason): ("refused", reason)
        case .done: ("done", nil)
        case .failed(let reason): ("failed", reason)
        case .unknown: ("unknown", nil)
        }
        let agent: String? = if case .agent(let name) = who { name.text } else { nil }
        let time = Zone.utc.civilTime(at: time).map { "\($0)Z" }

        var line: [UInt8] = []
        func add(_ field: StaticString, _ text: String?) {
            line += "\(line.isEmpty ? "{" : ",")\"\(field)\":".utf8
            if let text { QuotedText.append(text, to: &line) } else { line += "null".utf8 }
        }
        add("time", time)
        add("who", agent)
        add("action", action.rawValue)
        add("calendar", calendar?.text)
        add("event", event)
        add("change", change.map(SHA256.hex))
        line += ",\"guests\":\(guests.map(String.init) ?? "null")".utf8
        add("result", name)
        add("reason", reason?.description)
        line += "}\n".utf8
        return line
    }
}
