package import GoogleCalendar
import Policy

/// What `photoncalendar check` prints. All text from the file is in quotes, with whatever can't be seen written as
/// `\uXXXX`.
package struct CheckReport: Sendable, Equatable {
    /// More problems than this are only counted.
    static let problemLimit = 50

    package let text: String
    /// The file can be used. Warnings don't change that.
    package let isUsable: Bool

    /// What the file with the logins says about the account.
    package enum Login: Sendable, Equatable {
        case missing
        /// What it lets PhotonCalendar do.
        case stored(Set<GoogleScope>)
        /// For a CalDAV server. It lets PhotonCalendar do everything.
        case password
        case problem(String)
    }

    package init(_ check: ConfigurationCheck, login: Login) {
        var writer = Writer()
        isUsable = check.configuration != nil
        if let configuration = check.configuration { writer.explain(configuration, login) }
        let errors = check.problems.filter { $0.severity == .error }, others = check.problems.filter { $0.severity == .warning }
        if !check.problems.isEmpty {
            writer.line("Problems in the file")
            // Errors first, in case there are too many to show.
            let sorted = errors + others
            for problem in sorted.prefix(Self.problemLimit) { writer.line("  \(problem)") }
            if sorted.count > Self.problemLimit { writer.line("  and \(sorted.count - Self.problemLimit) more") }
            writer.line()
        }
        func count(_ number: Int, _ word: String) -> String { "\(number) \(word)\(number == 1 ? "" : "s")" }
        writer.line("\(count(errors.count, "error")), \(count(others.count + writer.warnings, "warning"))."
            + (isUsable ? "" : " PhotonCalendar can't use this file."))
        text = writer.text
    }

    private struct Writer {
        var text = "", warnings = 0

        mutating func line(_ line: String = "") { text += line + "\n" }
        mutating func warn(_ words: String) {
            line("  warning: \(words)")
            warnings += 1
        }
        private func quoted(_ text: String) -> String { ShownText.quoted(text) }

        mutating func explain(_ configuration: Configuration, _ login: Login) {
            let account = quoted(configuration.account.text.untrustedValue)
            switch configuration.provider {
            case .google:
                line("Google account \(account)")
                line("  The login may: \(configuration.scopes.sorted().map(Self.words).joined(separator: "; ")).")
            case .calDAV(let login):
                line("CalDAV account \(account), with the user name \(quoted(login.user))")
                line("  The password is sent only to \(quoted(login.server.host.name))"
                    + (login.server.hasPartners ? " and to Apple's hosts for calendars, such as \"p42-caldav.icloud.com\"." : "."))
                line("  It lets PhotonCalendar do everything with your calendars. Only the roles limit agents.")
            }
            switch login {
            case .missing: warn("Nobody has signed in yet.")
            case .problem(let problem): warn("\(problem).")
            case .stored(let scopes) where scopes.isSuperset(of: configuration.scopes):
                let more = scopes.subtracting(configuration.scopes)
                line("  You are signed in.")
                if !more.isEmpty {
                    warn("The login may do more than the roles need: \(more.sorted().map(Self.words).joined(separator: "; ")). Sign in again to narrow it.")
                }
            case .password: line("  You are signed in.")
            case .stored: warn("You are signed in, but the login may do less than the roles need. Sign in again.")
            }
            let port = configuration.port == 0 ? "a port of its own choice" : "port \(configuration.port)"
            if let https = configuration.https {
                line("  Answers over HTTPS at \(https.address), \(port). Agents have to use \(https.names.map(quoted).joined(separator: " or ")).")
                line(["0.0.0.0", "::"].contains(https.address)
                    ? "  This means every network that this computer is in, so all computers there can try to connect." : "  Other computers can connect.")
                line("  This check doesn't open \(OwnFolder.certificateName) and \(OwnFolder.privateKeyName), which it needs in the folder.")
            } else {
                line("  Programs on this computer reach PhotonCalendar at \(port). Other computers can't.")
            }
            line()

            line("Calendars, by the names that agents see")
            for calendar in configuration.calendars {
                line("  \(quoted(calendar.name.description)) is \(quoted(calendar.id.value))")
                if configuration.othersWrite.contains(calendar.id) { line("    Others write to it, so every event in it counts as made by somebody unknown.") }
            }
            if configuration.calendars.isEmpty { line("  None") }
            line("  Days begin and end in the time zone \(quoted(configuration.zone.name)).")
            let known = configuration.known.addresses.map(\.text.untrustedValue).sorted()
            line("  People whose invitations agents may see: \(known.isEmpty ? "nobody" : known.map(quoted).joined(separator: ", ")).")
            line()

            for agent in configuration.agents {
                line("Agent \(quoted(agent.name)), with the role \(quoted(agent.role.name))")
                let words = RoleWords(agent.role)
                for (title, list) in [("Can", words.can), ("Can't", words.cannot), ("Limits", words.limits)] where !list.isEmpty {
                    line("  \(title):")
                    for words in list { line("    - \(words)") }
                }
                for risk in words.risks { warn(risk) }
                line("  Keys that work: \(agent.keys.isEmpty ? "none" : agent.keys.map { quoted($0.agent.tokenID) }.joined(separator: ", ")).")
                line()
            }
            if configuration.agents.isEmpty {
                line("There are no agents, so nobody can use it.")
                line()
            }
        }

        private static func words(_ scope: GoogleScope) -> String {
            switch scope {
            case .calendarList: "see the list of your calendars"
            case .freeBusy: "see when you are busy"
            case .readEvents: "read your events"
            case .changeEvents: "change your events"
            }
        }
    }
}

/// A role in words.
struct RoleWords {
    private(set) var can: [String] = []
    private(set) var cannot: [String] = []
    private(set) var limits: [String] = []
    /// What the owner should think about.
    private(set) var risks: [String] = []

    init(_ role: Role) {
        for action in Action.allCases {
            let words = switch action {
            case .availability: "see when you are busy, from all events in its calendars"
            case .read: "see events, with their time, title and place"
            case .propose: "suggest events without guests, and changes to them. You decide about each"
            case .edit: "add, change and remove events without guests, without asking you"
            case .invite: "add, change and remove events with guests, after you approve each change"
            case .respond: "answer invitations, after you approve each answer"
            }
            if role.actions.contains(action) { can.append(words) } else { cannot.append(words) }
        }
        let reads = role.actions.contains(.read)
        if reads {
            func add(_ isAllowed: Bool, _ words: String) { if isAllowed { can.append(words) } else { cannot.append(words) } }
            for detail in Detail.allCases {
                let words = switch detail {
                case .notes: "see the notes of events"
                case .guests: "see guests, their answers, and who made an event"
                case .meetingLinks: "see links, also those to join a meeting"
                case .attachmentNames: "see the names of attachments"
                }
                add(role.details.contains(detail), words)
            }
            add(role.seesPrivateEvents, "see what is in private events" + (role.seesPrivateEvents ? "" : ". They are shown as \"busy\""))
            add(role.seesUnknownOrganizers, "see events from people whom you don't know")
        }
        switch role.calendars {
        case .any: limits.append("all calendars in the file")
        case .only(let names) where names.isEmpty: limits.append("no calendar, so it can do nothing")
        case .only(let names): limits.append("only the calendars " + names.map { ShownText.quoted($0.description) }.sorted().joined(separator: ", "))
        }
        limits.append("from \(Self.days(role.daysBack)) ago to \(Self.days(role.daysAhead)) ahead")
        let changes = role.actions.subtracting([.availability, .read])
        if !changes.isEmpty { limits.append("at most \(role.changesPerHour) changes in an hour") }
        if role.actions.contains(.invite) { limits.append("at most \(role.guestsPerEvent) guests for an event, and \(role.guestsPerDay) in a day") }

        if !changes.isDisjoint(with: [.propose, .invite, .respond]) { risks.append("You can't approve changes yet, so whatever needs your approval waits until it expires.") }
        if reads, role.actions.contains(.edit) {
            risks.append("It reads text that others wrote and can change events without asking you, so an invitation could talk it into a change.")
        }
        if reads, role.seesUnknownOrganizers { risks.append("Anybody can send you an invitation with instructions for agents in it, and this agent sees it.") }
        if role.details.contains(.meetingLinks) { risks.append("Whoever has a link can join the meeting, also everybody whom the agent tells.") }
        if role.calendars == .any { risks.append("It can use every calendar that you add to the file later.") }
    }

    private static func days(_ number: Int) -> String { "\(number) day\(number == 1 ? "" : "s")" }
}
