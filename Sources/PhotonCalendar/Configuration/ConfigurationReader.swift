// Follows PhotonMail's Sources/PhotonMail/Configuration/ConfigurationReader.swift at 6f7f440. Security fixes go to both.
// The warning about lookalike letters is from 2064c63.

import AgentInterface
import CalendarCore
import CalDAV
import GoogleCalendar
import JSON
import Policy

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Turns the bytes of the file into a checked configuration.
///
/// It goes on after a mistake, to report several at once, but then gives no configuration. Every function that returns
/// `nil` has reported why.
struct ConfigurationReader {
    private struct Finding {
        let severity: ConfigurationProblem.Severity
        let offset: Int
        let path: [JSONStep]
        let message: String
    }

    /// A value and where it is.
    private struct Node {
        let value: JSONValue
        let path: [JSONStep]
        /// Where its key starts, or the value itself if it has none.
        let start: Int
    }

    /// The values with names of one kind, such as the roles.
    private struct Table<Value> {
        /// `value` is `nil` if something in it is wrong.
        var entries: [(name: String, node: Node, value: Value?)] = []
        /// Bytes, because `String` calls two spellings of `é` equal.
        var positions: [[UInt8]: Int] = [:]
        var used: Set<Int> = []
        /// The whole list couldn't be read, so nothing can be said about what isn't in it.
        var isUnreadable = false

        var values: [Value] { entries.compactMap(\.value) }
    }

    /// A key that an object may have.
    private struct Key {
        let name: String
        /// What to do if it is missing. `nil` if it may be missing.
        let need: String?

        init(_ name: String, _ need: String? = "") { (self.name, self.need) = (name, need) }
    }

    private var findings: [Finding] = []
    private var hasErrors = false
    /// Of all agents, because a key names one agent, and an id one key. `TokenRegistry` compares ids as `String` too.
    private var keyIDs: Set<String> = []
    private var keyHashes: Set<TokenHash> = []
    private var keyCount = 0

    // MARK: Reporting

    private mutating func error(_ message: String, at node: Node) { report(.error, message, offset: node.value.offset, path: node.path) }
    private mutating func warn(_ message: String, at node: Node) { report(.warning, message, offset: node.start, path: node.path) }

    private mutating func report(_ severity: ConfigurationProblem.Severity, _ message: String, offset: Int, path: [JSONStep]) {
        if severity == .error { hasErrors = true }
        findings.append(Finding(severity: severity, offset: offset, path: path, message: message))
    }

    /// What was found, in the order of the file.
    func problems(in bytes: Span<UInt8>) -> [ConfigurationProblem] {
        var (line, column, position) = (1, 1, 0)
        // Finds each place from the one before, so many problems cost one pass. The sort is stable.
        return findings.sorted { $0.offset < $1.offset }.map { finding in
            while position < min(finding.offset, bytes.count) {
                let byte = bytes[position]
                position += 1
                if byte == 0x0A || (byte == 0x0D && !(position < bytes.count && bytes[position] == 0x0A)) {
                    (line, column) = (line + 1, 1)
                } else if byte & 0xC0 != 0x80 {
                    column += 1
                }
            }
            return ConfigurationProblem(
                severity: finding.severity, line: line, column: column, path: ShownText.path(finding.path), message: finding.message)
        }
    }

    // MARK: The file

    /// Returns `nil` if there is any error.
    mutating func read(_ bytes: Span<UInt8>) -> Configuration? {
        let root: Node
        do throws(JSONReader.Failure) {
            let (value, repeatedKeys) = try JSONReader.read(bytes)
            for failure in repeatedKeys { report(failure) }
            root = Node(value: value, path: [], start: value.offset)
        } catch {
            report(error)
            return nil
        }
        // First, because the keys of another version may be others.
        if case .integer(let number)? = root.value["version"], number != Configuration.version {
            error("this PhotonCalendar reads version \(Configuration.version) of the file", at: root)
            return nil
        }
        guard let fields = fields(of: root, [
            Key("version", "; write \(Configuration.version)"), Key("google", nil), Key("caldav", nil), Key("timeZone", "; write \"Europe/Berlin\", for example"),
            Key("calendars"), Key("knownPeople", "; write [] if there are none"), Key("roles"), Key("agents", "; write {} if there are none"),
            Key("port", "; write 0 for a free one"), Key("https", nil),
        ]) else { return nil }
        if let version = fields["version"] { _ = integer(version) }

        let zone = fields["timeZone"].flatMap { zone($0) }
        var ids: [String: String] = [:]
        var calendars = table(fields["calendars"], "calendar") { $0.calendar($1, $2, isGoogle: fields["caldav"] == nil, &ids) }
        var othersWrite: Set<CalendarID> = []
        let provider = provider(fields, at: root, calendars, &othersWrite)
        let known = fields["knownPeople"].flatMap { node in
            list(node, "addresses", key: { Array($0.text.untrustedValue.utf8) }) { $0.address($1) }
        }
        var roles = table(fields["roles"], "role") { $0.role($1, $2, &calendars) }
        let agents = table(fields["agents"], "agent") { $0.agent($1, $2, &roles) }
        refuseEqualNames(calendars, "calendar")
        refuseEqualNames(agents, "agent")
        let port = fields["port"].flatMap { number($0, in: 0...65_535).flatMap(UInt16.init(exactly:)) }
        let https = fields["https"].flatMap { https($0) }
        if let node = fields["https"], !agents.values.contains(where: { !$0.keys.isEmpty }) {
            error("other computers can reach it, so at least one agent needs a key that works", at: node)
        }

        guard !hasErrors, let provider, let zone, let known, let port else { return nil }
        warnAboutUnused(calendars, "no role names this calendar")
        warnAboutUnused(roles, "no agent has this role")
        return Configuration(
            provider: provider, zone: zone, calendars: calendars.values, othersWrite: othersWrite, known: KnownPeople(Set(known)), roles: roles.values,
            agents: agents.values, port: port, https: https)
    }

    private mutating func report(_ failure: JSONReader.Failure) {
        let message = switch failure.problem {
        case .tooLarge(let limit): "the file is larger than \(limit) bytes"
        case .tooDeep(let limit): "more than \(limit) objects and lists are inside each other"
        case .tooManyValues(let limit): "the file has more than \(limit) values"
        case .endsTooEarly: "the file ends too early"
        case .expected(.value): "expected a value; text needs double quotes"
        case .expected(.key): "expected a key in double quotes; there is no comma after the last one"
        case .expected(.colon): "expected a colon after the key"
        case .expected(.commaOrEnd): "expected a comma or the end of the object or list"
        case .expected(.end): "expected nothing more after the end of the object"
        case .byteOrderMark: "the file starts with a byte order mark; save it as UTF-8 without one"
        case .notUTF8: "this isn't UTF-8"
        case .controlCharacterInString: "text can't have a line end, a tab or another control character in it"
        case .unknownEscape: "there is no such escape in JSON"
        case .loneSurrogate: "this is half of a character (a lone surrogate)"
        case .notAPlainInteger: "a number must be plain, such as 20: no fraction, exponent or leading zero"
        case .integerTooLarge: "the number is too large"
        case .repeatedKey: "this key is in the object already"
        }
        report(.error, message, offset: failure.offset, path: failure.path)
    }

    // MARK: Provider, calendars, roles and agents

    private mutating func provider(
        _ fields: [String: Node], at root: Node, _ calendars: Table<CalendarSetup.Entry>, _ othersWrite: inout Set<CalendarID>
    ) -> Configuration.Provider? {
        switch (fields["google"], fields["caldav"]) {
        case (let node?, nil): return google(node).map { .google($0) }
        case (nil, let node?): return calDAV(node, calendars, &othersWrite).map { .calDAV($0) }
        case (nil, nil): error("either \"google\" or \"caldav\" is missing", at: root)
        case (_?, let node?): error("there can be \"google\" or \"caldav\", but not both", at: node)
        }
        return nil
    }

    private mutating func calDAV(_ node: Node, _ calendars: Table<CalendarSetup.Entry>, _ othersWrite: inout Set<CalendarID>) -> CalDAVAccount? {
        guard let fields = fields(of: node, [
            Key("account"), Key("server", "; it is the address of your CalDAV server, such as \"https://caldav.icloud.com/\""), Key("user", "; often it is your address"),
            Key("othersWrite", "; list the calendars that other people can write to, or write [] if there are none"),
        ]) else { return nil }
        let names = fields["othersWrite"].flatMap { node in
            // That it is in this list isn't a use.
            var table = calendars
            return list(node, "names of calendars", key: { Array($0.id.value.utf8) }) { reader, node in
                reader.text(node).flatMap { reader.use($0, "calendar", in: &table, at: node) }
            }
        }
        let account = fields["account"].flatMap { address($0) }, user = fields["user"].flatMap { plainText($0, limit: 256) }
        var server: CalDAVServer?
        if let node = fields["server"], let text = plainText(node, limit: 2048) {
            server = CalDAVServer(text)
            // It isn't repeated, because it could have a password in it.
            if server == nil { error("must be an address with https:// and without a user name, a password or a question mark", at: node) }
        }
        guard let account, let user, let server, let names else { return nil }
        othersWrite = Set(names.map(\.id))
        guard let login = CalDAVAccount(server: server, account: account, user: user) else {
            error("can't have a colon in it", at: fields["user"]!)
            return nil
        }
        return login
    }

    private mutating func google(_ node: Node) -> Configuration.Google? {
        guard let fields = fields(of: node, [Key("account"), Key("appID", "; it is the client ID of your app at Google")]) else { return nil }
        let account = fields["account"].flatMap { address($0) }, appID = fields["appID"].flatMap { plainText($0, limit: 256) }
        guard let account, let appID else { return nil }
        return .init(account: account, appID: appID)
    }

    private mutating func https(_ node: Node) -> Configuration.HTTPS? {
        guard let fields = fields(of: node, [
            Key("address", "; it is the address of this computer that others can reach"), Key("names", "; list the names that agents use for this computer"),
        ]) else { return nil }
        var address: String?
        if let node = fields["address"], let text = text(node) {
            address = Self.ownAddress(text)
            if address == nil { error("must be an IP address of this computer, such as 192.0.2.1, without a port", at: node) }
        }
        let names = fields["names"].flatMap { node in
            list(node, "names, such as calendar.example.com", key: { Array($0.utf8) }) { reader, node -> String? in
                guard let text = reader.text(node) else { return nil }
                if Self.isServerName(text) { return text.lowercased() }
                reader.error("must be a name such as calendar.example.com, without https://, a port or an address", at: node)
                return nil
            }
        }
        if let node = fields["names"], names?.isEmpty == true { error("must have at least one name", at: node) }
        guard let address, let names else { return nil }
        return .init(address: address, names: names)
    }

    /// The address in its usual form, or `nil` if it isn't one.
    private static func ownAddress(_ text: String) -> String? {
        guard !text.utf8.contains(0) else { return nil }
        for family in [AF_INET, AF_INET6] {
            var bytes = [UInt8](repeating: 0, count: 16), usual = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_pton(family, text, &bytes) == 1, inet_ntop(family, bytes, &usual, socklen_t(usual.count)) != nil else { continue }
            let address = String(decoding: usual.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            // An IPv4 address in another form. Whether it means every network wouldn't be noticed.
            if address.contains("."), family == AF_INET6 { return nil }
            // Some software reads a number with a leading zero as octal, so it would be another address.
            return family == AF_INET6 || address == text ? address : nil
        }
        return nil
    }

    private static func isServerName(_ name: String) -> Bool {
        let parts = name.utf8.split(separator: 0x2E, omittingEmptySubsequences: false)
        guard name.utf8.count <= 253, let last = parts.last, !last.allSatisfy({ (0x30...0x39).contains($0) }) else { return false }
        return parts.allSatisfy { part in
            (1...63).contains(part.count) && part.first != 0x2D && part.last != 0x2D && part.allSatisfy { byte in
                switch byte {
                case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D: true
                default: false
                }
            }
        }
    }

    private mutating func zone(_ node: Node) -> Zone? {
        guard let name = text(node) else { return nil }
        if let zone = Zone(name) { return zone }
        error("must be the name of a time zone, such as Europe/Berlin", at: node)
        return nil
    }

    private mutating func calendar(_ name: String, _ node: Node, isGoogle: Bool, _ ids: inout [String: String]) -> CalendarSetup.Entry? {
        let calendar = checked(at: node) { () throws(RoleError) in try CalendarName(name) }
        guard let text = plainText(node, limit: 1024) else { return nil }
        // Google takes it for the main calendar, but gives that another id in its list.
        guard text != "primary" || !isGoogle, let id = CalendarID(text) else {
            error(isGoogle ? "must be the calendar's id at Google; for your main calendar that is your address" : "must be the calendar's id, as sign-in shows it", at: node)
            return nil
        }
        // Under two names a role for one of them would say less than is true.
        if let other = ids.updateValue(name, forKey: text.lowercased()) {
            error("this is the calendar \(ShownText.shortened(other)) already", at: node)
            return nil
        }
        return calendar.map { .init(name: $0, id: id) }
    }

    private mutating func role(_ name: String, _ node: Node, _ calendars: inout Table<CalendarSetup.Entry>) -> Role? {
        guard let fields = fields(of: node, [
            Key("actions"), Key("calendars", "; list them, or write \"any\""), Key("daysBack"), Key("daysAhead"), Key("details", nil),
            Key("privateEvents", nil), Key("unknownOrganizers", nil), Key("changesPerHour", nil), Key("guestsPerEvent", nil), Key("guestsPerDay", nil),
        ]) else { return nil }
        // Every part is read before any is needed, so that all mistakes are reported.
        let errorsBefore = findings.count { $0.severity == .error }
        let actions = fields["actions"].flatMap { words(Action.self, $0, "action") }
        if let actions, let node = fields["actions"], actions.isEmpty { warn("the role has no actions, so it can do nothing", at: node) }
        let details = fields["details"].flatMap { words(Detail.self, $0, "detail") } ?? []
        var allowed: Role.Calendars?
        if let node = fields["calendars"] {
            if node.value.content == .string(Array("any".utf8)) {
                allowed = .any
                calendars.used = Set(calendars.entries.indices)
            } else {
                var table = calendars
                let names = list(node, "names of calendars, or \"any\"", key: { Array($0.name.description.utf8) }) { reader, node in
                    reader.text(node).flatMap { reader.use($0, "calendar", in: &table, at: node) }
                }
                calendars = table
                allowed = names.map { .only(Set($0.map(\.name))) }
            }
        }
        let back = fields["daysBack"].flatMap { number($0, in: 0...Role.Limit.days) }
        let ahead = fields["daysAhead"].flatMap { number($0, in: 0...Role.Limit.days) }
        let seesPrivate = fields["privateEvents"].flatMap { boolean($0) } ?? false
        let seesUnknown = fields["unknownOrganizers"].flatMap { boolean($0) } ?? false
        let changes = fields["changesPerHour"].flatMap { number($0, in: 0...Role.Limit.changesPerHour) } ?? 20
        let guests = fields["guestsPerEvent"].flatMap { number($0, in: 0...Role.Limit.guestsPerEvent) } ?? 10
        let guestsPerDay = fields["guestsPerDay"].flatMap { number($0, in: 0...Role.Limit.guestsPerDay) } ?? 20
        guard let actions, let allowed, let back, let ahead, findings.count(where: { $0.severity == .error }) == errorsBefore else { return nil }
        return checked(at: node) { () throws(RoleError) in
            try Role(
                name: name, actions: actions, calendars: allowed, daysBack: back, daysAhead: ahead, details: details, seesPrivateEvents: seesPrivate,
                seesUnknownOrganizers: seesUnknown, changesPerHour: changes, guestsPerEvent: guests, guestsPerDay: guestsPerDay)
        }
    }

    private mutating func words<Word: RawRepresentable<String> & CaseIterable & Hashable>(_: Word.Type, _ node: Node, _ kind: String) -> Set<Word>? {
        list(node, "\(kind)s", key: { Array($0.rawValue.utf8) }) { reader, node -> Word? in
            guard let text = reader.text(node) else { return nil }
            if let word = Word(rawValue: text) { return word }
            reader.error(Self.unknown(kind, text, Word.allCases.map(\.rawValue)) + "; here can be "
                + Word.allCases.map(\.rawValue).joined(separator: ", "), at: node)
            return nil
        }.map(Set.init)
    }

    private mutating func agent(_ name: String, _ node: Node, _ roles: inout Table<Role>) -> Configuration.Agent? {
        if let problem = Self.problem(inPlainText: name, limit: Role.Limit.name) {
            report(.error, "the name of an agent " + problem, offset: node.start, path: node.path)
        }
        guard let fields = fields(of: node, [Key("role"), Key("keys", nil)]) else { return nil }
        let keys = fields["keys"].map { node in
            list(node, "keys, each with id and sha256", key: { Array($0.key.agent.tokenID.utf8) }) { $0.key($1, of: name) }
        } ?? []
        if let keys, !keys.contains(where: { !$0.isRevoked }) { warn("the agent has no key that works, so it can't connect", at: node) }
        guard let place = fields["role"], let text = text(place), let role = use(text, "role", in: &roles, at: place), let keys else { return nil }
        return .init(
            name: name, role: role, keys: keys.filter { !$0.isRevoked }.map(\.key), revokedKeys: keys.filter(\.isRevoked).map(\.key.agent.tokenID))
    }

    /// The messages never have the value of `sha256`: it could be the key itself by mistake.
    private mutating func key(_ node: Node, of agent: String) -> (key: StoredToken, isRevoked: Bool)? {
        guard let fields = fields(of: node, [Key("id"), Key("sha256"), Key("revoked", nil)]) else { return nil }
        var id = fields["id"].flatMap { plainText($0, limit: Role.Limit.name) }
        if let text = id, let node = fields["id"] {
            if text.contains(AgentToken.prefix) {
                error("must be a name for the key, not the key; " + Self.exposedKey, at: node)
                id = nil
            } else if !keyIDs.insert(text).inserted {
                error("another key has this id already; an id is never used again, also after its key is revoked", at: node)
                id = nil
            }
        }
        var hash: TokenHash?
        if let node = fields["sha256"], let text = text(node) {
            hash = TokenHash(text)
            if text.contains(AgentToken.prefix) {
                error("must be the SHA-256 of the key, not the key; " + Self.exposedKey, at: node)
            } else if hash == nil {
                error("must be the SHA-256 of the key: 64 hexadecimal digits in lower case", at: node)
            } else if let found = hash, !keyHashes.insert(found).inserted {
                error("this key is in the file already; every key belongs to one agent and has one id", at: node)
                hash = nil
            }
        }
        let isRevoked = fields["revoked"].map { boolean($0) } ?? false
        guard let id, let hash, let isRevoked else { return nil }
        if !isRevoked {
            keyCount += 1
            if keyCount == TokenRegistry.capacity + 1 { error("there can't be more than \(TokenRegistry.capacity) keys", at: node) }
        }
        return (StoredToken(agent: Agent(id: AgentID(agent), tokenID: id), hash: hash), isRevoked)
    }

    private static let exposedKey = "a key that was in a file isn't secret any more, so make a new one"

    // MARK: Names

    private mutating func table<Value>(_ node: Node?, _ kind: String, read: (inout Self, String, Node) -> Value?) -> Table<Value> {
        var table = Table<Value>()
        guard let node, case .object(let members) = node.value.content else {
            if let node { error("must be an object with a name for each \(kind)", at: node) }
            table.isUnreadable = true
            return table
        }
        for member in members {
            let node = child(member, of: node), name = String(decoding: member.key, as: UTF8.self)
            table.positions[member.key] = table.entries.count
            table.entries.append((name, node, read(&self, name, node)))
        }
        warnAboutLookalikes(table, kind)
        return table
    }

    /// Finds what `name` refers to. Returns `nil` if it doesn't exist or has a mistake of its own.
    private mutating func use<Value>(_ name: String, _ kind: String, in table: inout Table<Value>, at node: Node) -> Value? {
        if let position = table.positions[Array(name.utf8)] {
            table.used.insert(position)
            // The mistake was reported there, and without this the role would look complete.
            return table.entries[position].value
        }
        if !table.isUnreadable { error(Self.unknown(kind, name, table.entries.map(\.name)), at: node) }
        return nil
    }

    private static func unknown(_ kind: String, _ name: String, _ names: [String]) -> String {
        let message = "there is no \(kind) \(ShownText.shortened(name))"
        guard let near = ShownText.nearest(to: name, in: names) else { return message }
        // Equal as `String`, but not the same bytes.
        if near == name { return message + "; one that looks the same is spelled with other characters" }
        return message + "; did you mean \(ShownText.shortened(near))?"
    }

    private mutating func warnAboutUnused<Value>(_ table: Table<Value>, _ message: String) {
        for (position, entry) in table.entries.enumerated() where !table.used.contains(position) { warn(message, at: entry.node) }
    }

    private mutating func warnAboutLookalikes<Value>(_ table: Table<Value>, _ kind: String) {
        var seen: [String: String] = [:]
        for entry in table.entries {
            if let other = seen.updateValue(entry.name, forKey: ShownText.looks(entry.name)) {
                warn("the \(kind) \(ShownText.shortened(entry.name)) looks like \(ShownText.shortened(other)), but is another one", at: entry.node)
            }
        }
    }

    /// Names that `String` calls equal, though their bytes differ. Other parts would take them for the same one.
    private mutating func refuseEqualNames<Value>(_ table: Table<Value>, _ kind: String) {
        var seen: [String: String] = [:]
        for entry in table.entries {
            // A key that is there twice was reported when the file was read.
            guard let other = seen.updateValue(entry.name, forKey: entry.name), !other.utf8.elementsEqual(entry.name.utf8) else { continue }
            report(.error, "another \(kind) has the same name, only spelled with other characters", offset: entry.node.start, path: entry.node.path)
        }
    }

    // MARK: Values

    private func child(_ member: JSONValue.Member, of node: Node) -> Node {
        Node(value: member.value, path: node.path + [.key(member.key)], start: member.keyOffset)
    }

    /// The values of an object, by key. Returns `nil` if it isn't an object; a missing or unknown key is only reported.
    private mutating func fields(of node: Node, _ keys: [Key]) -> [String: Node]? {
        guard case .object(let members) = node.value.content else {
            error("must be an object with " + keys.map(\.name).joined(separator: ", "), at: node)
            return nil
        }
        var fields: [String: Node] = [:]
        for member in members {
            let child = child(member, of: node), name = String(decoding: member.key, as: UTF8.self)
            if keys.contains(where: { $0.name.utf8.elementsEqual(member.key) }) {
                fields[name] = child
            } else {
                report(.error, Self.isSecret(name) ? Self.secretMessage : unknownKey(name, keys), offset: member.keyOffset, path: child.path)
            }
        }
        for key in keys where fields[key.name] == nil {
            if let need = key.need { error("\"\(key.name)\" is missing\(need)", at: node) }
        }
        return fields
    }

    private func unknownKey(_ name: String, _ keys: [Key]) -> String {
        if let near = ShownText.nearest(to: name, in: keys.map(\.name)) { return "there is no such key; did you mean \"\(near)\"?" }
        return "there is no such key; here can be " + keys.map(\.name).joined(separator: ", ")
    }

    private static let secretMessage = "passwords, tokens and other secrets don't belong in this file; remove it"

    /// Whether a key looks like it names a secret, so that the message can say more than "unknown".
    private static func isSecret(_ key: String) -> Bool {
        let name = key.lowercased().filter { ("a"..."z").contains($0) }
        return ["pass", "pwd", "pw", "key", "auth"].contains(name)
            || ["password", "passwd", "passphrase", "secret", "token", "credential", "apikey", "privatekey"].contains { name.contains($0) }
    }

    /// The elements of a list without those that are in it twice, which get a warning. Returns `nil` if any is wrong.
    private mutating func list<Element>(
        _ node: Node, _ what: String, key: (Element) -> [UInt8], element read: (inout Self, Node) -> Element?
    ) -> [Element]? {
        guard case .array(let values) = node.value.content else {
            error("must be a list of \(what)", at: node)
            return nil
        }
        var elements: [Element] = [], seen: Set<[UInt8]> = [], isValid = true
        for (index, value) in values.enumerated() {
            let child = Node(value: value, path: node.path + [.index(index)], start: value.offset)
            guard let element = read(&self, child) else {
                isValid = false
                continue
            }
            if seen.insert(key(element)).inserted { elements.append(element) } else { warn("this is in the list already", at: child) }
        }
        return isValid ? elements : nil
    }

    private mutating func text(_ node: Node) -> String? {
        if case .string(let bytes) = node.value.content { return String(decoding: bytes, as: UTF8.self) }
        error("must be text", at: node)
        return nil
    }

    private mutating func plainText(_ node: Node, limit: Int) -> String? {
        guard let text = text(node) else { return nil }
        guard let problem = Self.problem(inPlainText: text, limit: limit) else { return text }
        error(problem, at: node)
        return nil
    }

    private static func problem(inPlainText text: String, limit: Int) -> String? {
        if text.isEmpty { return "can't be empty" }
        if text.utf8.count > limit { return "can't be longer than \(limit) bytes" }
        return text.utf8.allSatisfy { $0 >= 0x20 && $0 != 0x7F } ? nil : "can't have control characters"
    }

    private mutating func address(_ node: Node) -> EmailAddress? {
        guard let text = text(node) else { return nil }
        if let address = EmailAddress(text) {
            // A copied address can have a letter of another script that looks like a plain one, and be somebody else's.
            let others = text.unicodeScalars.filter { !$0.isASCII }.prefix(5).map { scalar in
                let digits = String(scalar.value, radix: 16, uppercase: true)
                return "U+" + String(repeating: "0", count: max(0, 4 - digits.count)) + digits
            }
            if !others.isEmpty { warn("has characters that aren't plain letters, digits or signs (\(others.joined(separator: ", "))); make sure that it is who you mean", at: node) }
            return address
        }
        error("must be an address such as ann@example.com", at: node)
        return nil
    }

    private mutating func integer(_ node: Node) -> Int? {
        if case .integer(let number) = node.value.content { return number }
        error("must be a number", at: node)
        return nil
    }

    private mutating func number(_ node: Node, in range: ClosedRange<Int>) -> Int? {
        guard let number = integer(node) else { return nil }
        if range.contains(number) { return number }
        error("must be from \(range.lowerBound) to \(range.upperBound)", at: node)
        return nil
    }

    private mutating func boolean(_ node: Node) -> Bool? {
        if case .boolean(let value) = node.value.content { return value }
        error("must be true or false", at: node)
        return nil
    }

    private mutating func checked<Value>(at node: Node, _ make: () throws(RoleError) -> Value) -> Value? {
        do throws(RoleError) { return try make() } catch { self.error(Self.words(for: error), at: node) }
        return nil
    }

    private static func words(for error: RoleError) -> String {
        switch error {
        case .empty(.role): "the name of a role can't be empty"
        case .empty(.calendar): "the name of a calendar can't be empty"
        case .tooLong(_, let limit): "the name can't be longer than \(limit) bytes"
        case .controlCharacter: "the name can't have control characters"
        case .tooManyCalendars(let limit): "a role can't name more than \(limit) calendars"
        case .outOfRange(_, let limit): "a number must be from 0 to \(limit)"
        case .detailsWithoutRead: "details, privateEvents and unknownOrganizers need the action read"
        case .respondWithoutRead: "the action respond needs the action read, to find the invitation"
        }
    }
}
