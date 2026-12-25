import AuditLog
import CalendarCore
import Foundation
import GoogleCalendar
import Policy
import Testing

@testable import PhotonCalendar

private let example = try! String(
    contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../docs/example-config.json"), encoding: .utf8)

private func check(_ text: String) -> ConfigurationCheck { Configuration.check(Array(text.utf8)) }

/// The problems of the example with one change in it.
private func problems(replacing old: String, with new: String) throws -> [String] {
    try #require(example.contains(old), "\(old)")
    let check = check(example.replacing(old, with: new, maxReplacements: 1))
    #expect((check.configuration == nil) == check.problems.contains { $0.severity == .error })
    return check.problems.map(\.description)
}

@Suite struct ConfigurationTests {
    @Test func theExample() throws {
        let check = check(example), configuration = try #require(check.configuration)
        #expect(check.problems.isEmpty)
        #expect(configuration.calendars.map(\.name.description) == ["personal", "family"] && configuration.port == 8090)
        #expect(configuration.agents.map(\.name) == ["scheduler", "helper"] && configuration.agents.map(\.role.name) == ["availability", "assistant"])
        let helper = configuration.agents[1]
        #expect(helper.keys.map(\.agent.tokenID) == ["helper-2"] && helper.revokedKeys == ["helper-1"])
        #expect(helper.role.actions == [.availability, .read] && helper.role.details == [.guests] && helper.role.daysAhead == 90)
        #expect(!helper.role.seesPrivateEvents && !helper.role.seesUnknownOrganizers)
        #expect(helper.role.calendars == .only([try CalendarName("personal")]))
        #expect(configuration.scopes == [.calendarList, .freeBusy, .readEvents])
    }

    /// The login asks for no more than the agents need, and for changes only if some role has them.
    @Test func whatTheLoginNeeds() throws {
        let less = try #require(check(example.replacing("[\"availability\", \"read\"]", with: "[\"availability\"]").replacing("[\"guests\"]", with: "[]")).configuration)
        #expect(less.scopes == [.calendarList, .freeBusy])
        let all = try #require(check(example.replacing("[\"availability\", \"read\"]",
            with: "[\"availability\", \"read\", \"propose\", \"edit\", \"invite\", \"respond\"]")).configuration)
        #expect(all.scopes == [.calendarList, .freeBusy, .readEvents, .changeEvents] && all.hasChanges)
        #expect(!less.hasChanges)
        for (action, changes) in [("propose", true), ("edit", true), ("invite", true), ("respond", true)] {
            let one = try #require(check(example.replacing("[\"availability\", \"read\"]", with: "[\"read\", \"\(action)\"]")).configuration)
            #expect(one.scopes.contains(.changeEvents) == changes && one.hasChanges == changes, "\(action)")
        }
    }

    /// Other computers are answered only with a name and a key that works.
    @Test func otherComputers() throws {
        func https(_ value: String, in text: String = example) -> ConfigurationCheck { check(text.replacing("\"port\": 8090", with: "\"port\": 8090, \"https\": \(value)")) }
        #expect(try #require(check(example).configuration).https == nil)
        let good = #"{"address": "192.0.2.1", "names": ["Calendar.example.com"]}"#
        let configuration = try #require(https(good).configuration)
        #expect(configuration.https == .init(address: "192.0.2.1", names: ["calendar.example.com"]))
        let text = CheckReport(https(good), login: .missing).text
        #expect(text.contains("Answers over HTTPS at 192.0.2.1, port 8090. Agents have to use \"calendar.example.com\".") && text.contains("Other computers can connect."))
        #expect(CheckReport(https(good.replacing("192.0.2.1", with: "::")), login: .missing).text.contains("every network that this computer is in"))
        for (value, message) in [
            ("{}", "\"address\" is missing"), (#"{"address": "192.0.2.1"}"#, "\"names\" is missing"), (#"{"address": "192.0.2.1", "names": []}"#, "at least one name"),
            (good.replacing("192.0.2.1", with: "calendar.example.com"), "must be an IP address"), (good.replacing("192.0.2.1", with: "192.0.2.01"), "must be an IP address"),
            (good.replacing("192.0.2.1", with: "::ffff:0.0.0.0"), "must be an IP address"), (good.replacing("192.0.2.1", with: "::ffff:0:0"), "must be an IP address"),
            (good.replacing("192.0.2.1", with: "192.0.2.1:443"), "must be an IP address"), (good.replacing("192.0.2.1", with: ""), "must be an IP address"),
            (good.replacing("Calendar", with: "https://calendar"), "must be a name"), (good.replacing("Calendar.example.com", with: "192.0.2.1"), "must be a name"),
            (good.replacing("Calendar", with: "*"), "must be a name"), (good.replacing("}", with: #", "privateKey": "x"}"#), "don't belong in this file"),
        ] {
            let check = https(value)
            #expect(check.configuration == nil && check.problems.contains { $0.severity == .error && $0.message.contains(message) }, "\(value) \(check.problems)")
        }
        // Without any key that works.
        let start = try #require(example.firstRange(of: "\"agents\": {"))
        for agents in ["{}}", #"{"a": {"role": "availability"}}}"#] {
            let check = https(good, in: example[..<start.lowerBound] + "\"agents\": " + agents)
            #expect(check.configuration == nil && check.problems.contains { $0.path == "https" && $0.message.contains("a key that works") }, "\(check.problems)")
        }
    }

    private static let google = "\"google\": {"

    /// The example with a CalDAV server in place of Google.
    private func calDAV(_ fields: String, calendar: String = "home") throws -> ConfigurationCheck {
        let start = try #require(example.firstRange(of: Self.google)), end = try #require(example[start.upperBound...].firstIndex(of: "}"))
        let text = example.replacingCharacters(in: start.lowerBound...end, with: "\"caldav\": {\(fields)}")
        return check(text.replacing("\"personal\": \"alex@example.com\"", with: "\"personal\": \"\(calendar)\""))
    }

    @Test func aCalDAVServer() throws {
        let good = #""account": "alex@example.com", "server": "https://dav.example.com/dav/", "user": "alex", "othersWrite": []"#
        // A folder at a server can have this name.
        for name in ["home", "primary"] { #expect(try calDAV(good, calendar: name).problems.isEmpty) }
        let configuration = try #require(try calDAV(good).configuration)
        guard case .calDAV(let account) = configuration.provider else { Issue.record("\(configuration.provider)"); return }
        #expect(account.server.host.name == "dav.example.com" && account.user == "alex" && configuration.account.text.untrustedValue == "alex@example.com")
        for (fields, message) in [
            (good.replacing("https:", with: "http:"), "caldav.server: must be an address with https://"),
            (good.replacing("https://", with: "https://alex:pssst@"), "caldav.server: must be an address with https://"),
            (good.replacing("\"alex\"", with: "\"a:b\""), "caldav.user: can't have a colon"), (good.replacing(", \"user\": \"alex\"", with: ""), "often it is your address"),
            (good + #", "password": "pssst""#, "don't belong in this file"),
        ] {
            let problems = try calDAV(fields).problems.map(\.description)
            #expect(problems.contains { $0.hasPrefix("error: ") && $0.contains(message) } && !problems.joined().contains("pssst"), "\(problems)")
        }
        for (value, message) in [("[\"none\"]", "caldav.othersWrite[0]"), ("true", "must be a list of names of calendars")] {
            let problems = try calDAV(good.replacing("[]", with: value)).problems.map(\.description)
            #expect(problems.contains { $0.hasPrefix("error: ") && $0.contains(message) }, "\(problems)")
        }
        #expect(try calDAV(good.replacing(", \"othersWrite\": []", with: "")).problems.contains { $0.description.contains("\"othersWrite\" is missing") })
        let named = try calDAV(good.replacing("[]", with: "[\"personal\"]")), found = try #require(named.configuration)
        #expect(configuration.othersWrite.isEmpty && found.othersWrite == Set(found.calendars.filter { $0.name.description == "personal" }.map(\.id)) && found.othersWrite.count == 1)
        #expect(CheckReport(named, login: .password).text.contains("Others write to it"))
        let apple = try calDAV(good.replacing("dav.example.com", with: "caldav.icloud.com")), texts = [named, apple].map { CheckReport($0, login: .password).text }
        #expect(!texts[0].contains("p42") && texts[1].contains("sent only to \"caldav.icloud.com\" and to Apple's hosts for calendars"))
        let both = check(example.replacing(Self.google, with: "\"caldav\": {\(good)}, " + Self.google)).problems.map(\.description)
        #expect(both.contains { $0.contains("but not both") }, "\(both)")
        let none = check("{\"version\": 1}").problems.map(\.description)
        #expect(none.contains { $0.contains("either \"google\" or \"caldav\" is missing") })
    }

    @Test(arguments: [
        ("\"version\": 1", "\"version\": 2", "reads version 1"),
        ("\"port\": 8090", "\"port\": 65536", "port: must be from 0 to 65535"),
        ("\"port\": 8090,", "", "\"port\" is missing"),
        ("\"port\": 8090", "\"port\": 8090, \"port\": 8091", "in the object already"),
        ("\"port\": 8090", "\"prot\": 8090", "did you mean \"port\""),
        ("\"port\": 8090", "\"port\": 8090, \"password\": \"pssst\"", "don't belong in this file"),
        ("America/Los_Angeles", "Mars/Olympus", "time zone"),
        ("\"account\": \"alex@example.com\"", "\"account\": \"alex\"", "google.account: must be an address"),
        ("\"personal\": \"alex@example.com\"", "\"personal\": \"primary\"", "that is your address"),
        ("family-example@group.calendar.google.com", "Alex@example.com", "is the calendar \"personal\" already"),
        ("\"sam@example.com\"", "\"sam\"", "knownPeople[0]: must be an address"),
        ("[\"availability\", \"read\"]", "[\"availability\", \"raed\"]", "did you mean \"read\""),
        ("[\"availability\", \"read\"]", "[\"availability\"]", "need the action read"),
        ("[\"personal\"]", "[\"persnal\"]", "there is no calendar \"persnal\"; did you mean \"personal\""),
        ("[\"personal\"]", "\"all\"", "must be a list of names of calendars, or \"any\""),
        ("\"calendars\": [\"personal\"],", "", "list them, or write \"any\""),
        ("\"daysAhead\": 90", "\"daysAhead\": 36526", "must be from 0 to 36525"),
        ("\"daysBack\": 7,", "", "\"daysBack\" is missing"),
        ("\"daysBack\": 7", "\"daysBack\": 7, \"privateEvents\": 1", "must be true or false"),
        ("\"daysBack\": 7", "\"daysBack\": 7, \"changesPerHour\": 201", "must be from 0 to 200"),
        ("\"role\": \"assistant\"", "\"role\": \"asistant\"", "did you mean \"assistant\""),
        ("\"helper-2\"", "\"helper-1\"", "never used again"),
        ("0003", "0002", "this key is in the file already"),
        ("0003", "003", "64 hexadecimal digits"),
    ]) func mistakes(old: String, new: String, message: String) throws {
        let found = try problems(replacing: old, with: new)
        #expect(found.contains { $0.hasPrefix("error: ") && $0.contains(message) }, "\(found)")
        #expect(!found.joined().contains("pssst"))
    }

    @Test func placesOfMistakes() throws {
        #expect(try problems(replacing: "\"daysAhead\": 90", with: "\"daysAhead\": -1")
            == ["error: line 25, column 20, roles.assistant.daysAhead: must be from 0 to 36525"])
        #expect(check("").problems.map(\.description) == ["error: line 1, column 1: the file ends too early"])
        // Several at once.
        #expect(check("{}").problems.count == 8)
    }

    /// A key that was put in the file by mistake is never shown again.
    @Test func aKeyInsteadOfItsHash() throws {
        let key = "pcal_" + String(repeating: "a", count: 64), hash = "0000000000000000000000000000000000000000000000000000000000000003"
        for (old, new) in [(hash, key), ("helper-2", key), (hash, " " + key)] {
            let found = try problems(replacing: old, with: new)
            #expect(found.contains { $0.contains("isn't secret any more") } && !found.joined().contains("aaaa"))
        }
    }

    @Test func warnings() throws {
        #expect(try problems(replacing: "[\"personal\", \"family\"]", with: "[\"personal\"]").contains { $0.contains("no role names this calendar") })
        #expect(try problems(replacing: "\"role\": \"assistant\"", with: "\"role\": \"availability\"").contains { $0.contains("no agent has this role") })
        #expect(try problems(replacing: "\"id\": \"scheduler-1\"", with: "\"revoked\": true, \"id\": \"scheduler-1\"").contains { $0.contains("no key that works") })
        #expect(try problems(replacing: "\"family\":", with: "\"Personal\": \"x@example.com\", \"family\":").contains { $0.contains("looks like \"personal\"") })
        // Two Cyrillic letters.
        #expect(try problems(replacing: "\"sam@example.com\"", with: "\"s\u{430}m@ex\u{430}mple.com\"").contains {
            $0.hasPrefix("warning: ") && $0.contains("knownPeople[0]: has characters") && $0.contains("(U+0430, U+0430)")
        })
        // The same name for Swift, but not the same bytes.
        #expect(try problems(replacing: "\"family\":", with: "\"caf\u{E9}\": \"x@example.com\", \"cafe\u{301}\": \"y@example.com\", \"family\":")
            .contains { $0.hasPrefix("error: ") && $0.contains("spelled with other characters") })
    }

    @Test func theReport() throws {
        let report = CheckReport(check(example), login: .stored([.calendarList, .freeBusy, .readEvents])), text = report.text
        #expect(report.isUsable && text.hasSuffix("0 errors, 0 warnings.\n"))
        for line in [
            "Agent \"helper\", with the role \"assistant\"", "    - see events, with their time, title and place", "    - see guests, their answers, and who made an event",
            "    - add, change and remove events without guests, without asking you", "    - only the calendars \"personal\"", "    - from 7 days ago to 90 days ahead",
            "  Keys that work: \"helper-2\".", "  You are signed in.",
        ] {
            #expect(text.contains(line + "\n"), "\(line)")
        }
        let can = try #require(text.range(of: "  Can:", range: text.range(of: "Agent \"scheduler\"")!.lowerBound..<text.endIndex))
        let cannot = try #require(text.range(of: "  Can't:", range: can.upperBound..<text.endIndex))
        #expect(text[can.upperBound..<cannot.lowerBound] == "\n    - see when you are busy, from all events in its calendars\n")
    }

    @Test func whatTheReportWarnsAbout() throws {
        let risky = example.replacing("[\"availability\", \"read\"]", with: "[\"read\", \"propose\", \"edit\"]").replacing("[\"guests\"]", with: "[\"meetingLinks\"]")
            .replacing("\"daysBack\": 7", with: "\"daysBack\": 7, \"unknownOrganizers\": true").replacing("[\"personal\"]", with: "\"any\"")
        let text = CheckReport(check(risky), login: .stored([.calendarList])).text
        for words in ["You can't approve changes yet", "could talk it into a change", "Anybody can send you an invitation", "can join the meeting", "add to the file later",
                      "less than the roles need", "0 errors, 6 warnings."] {
            #expect(text.contains(words), "\(words)")
        }
        let more = CheckReport(check(example), login: .stored(Set(GoogleScope.allCases))).text
        #expect(more.contains("more than the roles need: change your events"))
    }

    /// Names from the file can't change what the owner sees around them.
    @Test func hiddenCharactersAreShown() throws {
        let text = CheckReport(check(example.replacing("\"helper\"", with: "\"hel\\u202Eper\"")), login: .missing).text
        #expect(text.contains("\"hel\\u202eper\"") && !text.unicodeScalars.contains("\u{202E}"))
    }

    @Test func theFolder() throws {
        let path = FileManager.default.temporaryDirectory.path + "/own-\(UUID().uuidString)", folder = OwnFolder(path)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(throws: OwnFolder.Problem.noConfiguration) { try folder.report() }
        let file = path + "/" + OwnFolder.configurationName
        #expect(FileManager.default.createFile(atPath: file, contents: Data(example.utf8), attributes: [.posixPermissions: 0o600]))
        let report = try folder.report()
        #expect(report.isUsable && report.text.contains("Nobody has signed in yet."))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file)
        #expect(throws: OwnFolder.Problem.configuration(.fileNotPrivate)) { try folder.report() }
    }
}
