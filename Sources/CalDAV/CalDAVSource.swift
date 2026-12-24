package import CalendarCore
import HTTPCore
import JSON
package import ProviderHTTP
import Synchronization

/// The owner's login at a CalDAV server.
package struct CalDAVLogin: Sendable {
    package let server: CalDAVServer
    /// The owner's address. New events with guests are sent in its name.
    package let account: EmailAddress
    let secret: Secret

    /// - Parameter password: one that is only for this program, if the provider has such passwords. iCloud and Fastmail want that.
    package init?(_ account: CalDAVAccount, password: String) {
        guard 1...1024 ~= password.utf8.count, password.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }),
              let secret = Secret(Base64.encode(Array("\(account.user):\(password)".utf8)))
        else { return nil }
        server = account.server
        self.account = account.account
        self.secret = secret
    }
}

/// Reads calendars at a CalDAV server (RFC 4791).
///
/// **This type only sends requests that read:** `PROPFIND`, `REPORT` and `OPTIONS`. ``CalDAVWriter`` sends the others.
///
/// - The login goes only to the server that the owner named: see ``CalDAVServer/place(_:)``.
/// - An event's id says nothing that somebody else could have written: see ``CalDAVNames``.
/// - An object that can't be read is left out, and the list says that it isn't complete.
package final class CalDAVSource: CalendarSource {
    package enum Limit {
        static let events = 5000, calendars = 250, names = 20_000
    }

    let login: CalDAVLogin
    let connection: any ProviderConnection
    private let zone: Zone
    private let othersWrite: Set<CalendarID>
    private let questions: ProviderQuestions

    struct Account: Sendable {
        /// The folder with all calendars.
        let home: CalDAVPlace
        let owners: Set<EmailAddress>
    }
    private struct State {
        var account: Account?
        /// Names of files that ids were made of. Whatever is missing is looked up.
        var names: [CalendarID: [EventID: String]] = [:]
        /// Calendars whose server tells guests by itself.
        var telling: Set<CalendarID> = []
    }
    private let state = Mutex(State())

    /// - Parameters:
    ///   - zone: the owner's, for times that name none.
    ///   - othersWrite: calendars that others can write to. The server doesn't say who made an event.
    ///   - clock: for the pauses before the server is asked again.
    package init(
        login: CalDAVLogin, connection: any ProviderConnection, zone: Zone, othersWrite: Set<CalendarID> = [], clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Instant
    ) {
        self.login = login
        self.connection = connection
        self.zone = zone
        self.othersWrite = othersWrite
        questions = ProviderQuestions(connection, clock: clock, now: now)
    }

    // MARK: Finding the calendars

    package func calendars() async throws(SourceError) -> [CalendarEntry] { try await list().map(\.entry) }

    /// The ids with the names that the owner gave them. Others can share calendars, so these names aren't for agents.
    package func calendarNames() async throws(SourceError) -> [(id: CalendarID, name: String?)] { try await list().map { ($0.entry.id, $0.name) } }

    private func list() async throws(SourceError) -> [(entry: CalendarEntry, name: String?)] {
        let account = try await account()
        let list = try await ask("PROPFIND", account.home, depth: 1, """
            <D:propfind xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav"><D:prop><D:resourcetype/><D:displayname/><D:current-user-privilege-set/>\
            <C:supported-calendar-component-set/></D:prop></D:propfind>
            """)
        guard !list.isCut, list.items.count <= Limit.calendars else { throw .unreadable }
        return list.items.compactMap { item in
            guard let name = account.home.path.name(of: item.path), let id = CalendarID(name), let kind = item.property("resourcetype"),
                  kind.first("calendar", .calDAV) != nil
            else { return nil }
            // Lists of tasks are calendars too.
            if let kinds = item.property("supported-calendar-component-set", .calDAV), !kinds.children.isEmpty,
               !kinds.all("comp", .calDAV).contains(where: { $0.nameAttribute == "VEVENT" }) { return nil }
            // If the server doesn't say, it will refuse.
            let isWritable = item.property("current-user-privilege-set").map { set in
                set.all("privilege").contains { $0.first("all") != nil || $0.first("write") != nil || $0.first("write-content") != nil }
            } ?? true
            // No property says this at all servers.
            return (CalendarEntry(id: id, isShared: true, isWritable: isWritable), item.property("displayname")?.trimmed)
        }
    }

    /// Where the calendars are, and which addresses are the owner's.
    func account() async throws(SourceError) -> Account {
        if let account = state.withLock({ $0.account }) { return account }
        let start = CalDAVPlace(host: login.server.host, path: login.server.path)
        let first = try await ask("PROPFIND", start, depth: 0, #"<D:propfind xmlns:D="DAV:"><D:prop><D:current-user-principal/></D:prop></D:propfind>"#)
        guard let principal = first.items.first?.property("current-user-principal")?.first("href").flatMap({ login.server.place($0.trimmed) }) else { throw .unreadable }
        let second = try await ask("PROPFIND", principal, depth: 0, """
            <D:propfind xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav"><D:prop><C:calendar-home-set/><C:calendar-user-address-set/></D:prop></D:propfind>
            """)
        guard let item = second.items.first, let home = item.property("calendar-home-set", .calDAV)?.first("href").flatMap({ login.server.place($0.trimmed) })
        else { throw .unreadable }
        let addresses = (item.property("calendar-user-address-set", .calDAV)?.all("href") ?? []).map(\.trimmed).filter { $0.lowercased().hasPrefix("mailto:") }
        let owners = Set(addresses.compactMap { EmailAddress(String($0.dropFirst(7))) })
        // Otherwise somebody else would be taken for the owner, and would hear of changes without an approval.
        guard owners.isEmpty || owners.contains(login.account) else { throw .refused }
        let account = Account(home: CalDAVPlace(host: home.host, path: DAVPath(parts: home.path.parts, isFolder: true)), owners: owners.union([login.account]))
        state.withLock { $0.account = account }
        return account
    }

    func folder(of calendar: CalendarID) async throws(SourceError) -> CalDAVPlace {
        let home = try await account().home
        guard let path = home.path.file(calendar.value) else { throw .refused }
        return CalDAVPlace(host: home.host, path: DAVPath(parts: path.parts, isFolder: true))
    }

    /// Whether the server sends invitations and answers by itself (RFC 6638 section 2). PhotonCalendar can't do it.
    func tellsGuests(in calendar: CalendarID) async throws(SourceError) -> Bool {
        if state.withLock({ $0.telling.contains(calendar) }) { return true }
        let folder = try await folder(of: calendar)
        var request = ProviderRequest(.options, folder.path.target, onlyAsks: true)
        (request.token, request.scheme) = (login.secret, "Basic")
        let answer = try await questions.ask(request, to: folder.host)
        switch answer.status {
        case 200, 204: break
        case 401: throw .loginRefused
        default: throw .refused
        }
        guard answer.abilities.contains("calendar-auto-schedule") else { return false }
        state.withLock { _ = $0.telling.insert(calendar) }
        return true
    }

    // MARK: Reading events

    package func events(in calendar: CalendarID, overlapping range: TimeSpan) async throws(SourceError) -> EventList {
        let folder = try await folder(of: calendar), day = 86_400
        // The server may take another zone for days and for times without a zone.
        let start = OccurrenceKey.instant(Instant(secondsSince1970: range.start.secondsSince1970 - day))
        let end = OccurrenceKey.instant(Instant(secondsSince1970: range.end.secondsSince1970 + day))
        let list = try await ask("REPORT", folder, depth: 1, """
            <C:calendar-query xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav"><D:prop><D:getetag/><C:calendar-data/></D:prop>\
            <C:filter><C:comp-filter name="VCALENDAR"><C:comp-filter name="VEVENT"><C:time-range start="\(start)" end="\(end)"/>\
            </C:comp-filter></C:comp-filter></C:filter></C:calendar-query>
            """)
        let reader = try await reader(for: calendar)
        let work = WorkLimit()
        var events: [Event] = [], isCut = list.isCut, names: [EventID: String] = [:]
        for item in list.items {
            guard let name = folder.path.name(of: item.path) else { continue }
            let id = CalDAVNames.id(of: name)
            // One broken object, which anybody could send, doesn't hide all the others.
            guard let (object, version) = Stored.parts(item), let found = try? reader.events(in: object, id: id, version: version, work: work) else {
                isCut = true
                continue
            }
            names[id] = name
            events += found
            if events.count > Limit.events {
                isCut = true
                break
            }
        }
        remember(names, in: calendar)
        return EventList(Array(events.prefix(Limit.events)), isCut: isCut)
    }

    package func event(_ id: EventID, in calendar: CalendarID) async throws(SourceError) -> EventList {
        guard let (series, key) = ICalendarReader.parts(of: id), let stored = try await stored(series, in: calendar) else { return EventList([]) }
        guard key != nil else { return EventList(stored.events) }
        return EventList(stored.events.filter { $0.id == id })
    }

    package func busyTimes(in calendars: [CalendarID], range: TimeSpan, daysIn zone: Zone) async throws(SourceError) -> BusyTimes? {
        // Not all servers answer `free-busy-query`, so the events are read here. Only the times leave this function.
        var spans: [TimeSpan] = []
        for calendar in calendars {
            let list = try await events(in: calendar, overlapping: range)
            guard !list.isCut, let times = BusyTimes(Expansion(list.events, in: range, daysIn: zone, limit: 10_000), in: range, daysIn: zone) else { return nil }
            spans += times.busy
        }
        return BusyTimes(spans, in: range)
    }

    /// One object as the server has it.
    struct Stored: Sendable {
        let id: EventID
        let place: CalDAVPlace
        let calendar: ICalendar
        let version: EventVersion
        let events: [Event]
        let reader: ICalendarReader
    }

    /// Nil if there is none.
    func stored(_ id: EventID, in calendar: CalendarID) async throws(SourceError) -> Stored? {
        let folder = try await folder(of: calendar)
        guard let name = try await name(of: id, in: calendar, folder), let path = folder.path.file(name) else { return nil }
        // In one answer, so that the version belongs to the text.
        let list = try await ask("REPORT", folder, depth: 1, """
            <C:calendar-multiget xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav"><D:prop><D:getetag/><C:calendar-data/></D:prop>\
            <D:href>\(XMLElement.escaped(path.target))</D:href></C:calendar-multiget>
            """)
        guard let item = list.items.first(where: { $0.path == path }) else {
            // It must say so for this one (RFC 4791 section 7.9). It may just not be able to give it now.
            guard list.missing.contains(path) else { throw .unreadable }
            return nil
        }
        let reader = try await reader(for: calendar)
        guard let (object, version) = Stored.parts(item), let events = try? reader.events(in: object, id: id, version: version) else { throw .unreadable }
        return Stored(id: id, place: CalDAVPlace(host: folder.host, path: path), calendar: object, version: version, events: events, reader: reader)
    }

    private func reader(for calendar: CalendarID) async throws(SourceError) -> ICalendarReader {
        ICalendarReader(calendar: calendar, owners: try await account().owners, zone: zone, othersWrite: othersWrite.contains(calendar))
    }

    // MARK: Names of files

    private func name(of id: EventID, in calendar: CalendarID, _ folder: CalDAVPlace) async throws(SourceError) -> String? {
        if let own = CalDAVNames.ownName(of: id) { return own }
        guard CalDAVNames.isHash(id) else { return nil }
        if let name = state.withLock({ $0.names[calendar]?[id] }) { return name }
        let list = try await ask("PROPFIND", folder, depth: 1, #"<D:propfind xmlns:D="DAV:"><D:prop><D:getetag/></D:prop></D:propfind>"#)
        var names: [EventID: String] = [:]
        for item in list.items { if let name = folder.path.name(of: item.path) { names[CalDAVNames.id(of: name)] = name } }
        remember(names, in: calendar)
        guard let name = names[id] else {
            // It could be among the others.
            if list.isCut { throw .unreadable }
            return nil
        }
        return name
    }

    private func remember(_ new: [EventID: String], in calendar: CalendarID) {
        state.withLock { state in
            if state.names.values.reduce(new.count, { $0 + $1.count }) > Limit.names { state.names = [:] }
            guard new.count <= Limit.names else { return }
            state.names[calendar, default: [:]].merge(new) { $1 }
        }
    }

    // MARK: Requests

    private func ask(_ method: StaticString, _ place: CalDAVPlace, depth: Int, _ body: String) async throws(SourceError) -> DAVList {
        var request = ProviderRequest(HTTPMethod(dav: method), place.path.target, onlyAsks: true)
        (request.token, request.scheme, request.depth) = (login.secret, "Basic", depth)
        request.contentType = "application/xml; charset=utf-8"
        request.body = ByteBuffer(bytes: Array("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n\(body)".utf8))
        let answer = try await questions.ask(request, to: place.host)
        switch answer.status {
        case 207:
            guard let list = DAVList(answer.body.withReadableSpan { bytes in bytes.indices.map { bytes[$0] } }, login.server) else { throw .unreadable }
            return list
        case 401: throw .loginRefused
        case 400..<500: throw .refused
        // Redirects are not followed: the owner has to name the right address.
        default: throw .unreadable
        }
    }
}

extension CalDAVSource.Stored {
    /// What an answer says about an object.
    fileprivate static func parts(_ item: DAVList.Item) -> (calendar: ICalendar, version: EventVersion)? {
        guard let text = item.property("calendar-data", .calDAV)?.text, let version = item.property("getetag").flatMap({ EventVersion($0.trimmed) }),
              let object = try? ICalendar(Array(text.utf8))
        else { return nil }
        return (object, version)
    }
}

/// Which ids events have.
///
/// Whoever sends an invitation often chooses the name of the file too. Agents see ids without the mark for strange text, so an
/// id is a hash of the name. Only names that PhotonCalendar gave itself are ids as they are, and nobody can say anything with them.
enum CalDAVNames {
    static func id(of name: String) -> EventID {
        if name.hasSuffix(".ics"), let id = EventID(String(name.dropLast(4))), isHex(id, "pc") { return id }
        return EventID("h" + SHA256.hex(SHA256.digest(Array("photoncalendar-caldav-name-1".utf8) + Array(name.utf8))).prefix(40))!
    }

    static func ownName(of id: EventID) -> String? { isHex(id, "pc") ? id.value + ".ics" : nil }
    static func isHash(_ id: EventID) -> Bool { isHex(id, "h") }

    private static func isHex(_ id: EventID, _ prefix: String) -> Bool {
        id.value.hasPrefix(prefix) && id.value.utf8.count == prefix.utf8.count + 40
            && id.value.utf8.dropFirst(prefix.utf8.count).allSatisfy { 0x30...0x39 ~= $0 || 0x61...0x66 ~= $0 }
    }
}
