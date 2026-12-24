import HTTPCore

/// A `multistatus` answer (RFC 4918 section 13): what the server says about several paths.
struct DAVList: Sendable {
    struct Item: Sendable {
        let path: DAVPath
        /// Only those that the server could give.
        let properties: [XMLElement]

        func property(_ name: String, _ namespace: XMLElement.Namespace = .dav) -> XMLElement? { properties.first { $0.is(name, namespace) } }
    }

    let items: [Item]
    /// Where there is nothing, as the server says.
    let missing: [DAVPath]
    /// The server didn't tell everything.
    let isCut: Bool

    /// Nil if it isn't one.
    init?(_ bytes: [UInt8], _ server: CalDAVServer) {
        guard let root = try? XMLElement(bytes), root.is("multistatus") else { return nil }
        var items: [Item] = [], missing: [DAVPath] = [], isCut = false
        for response in root.all("response") {
            guard let link = response.first("href"), let place = server.place(link.trimmed) else { return nil }
            if let status = response.first("status").map({ Self.code($0.trimmed) }), status != 200 {
                // Any other than "there is none" means that something is missing. 507 says that there is more.
                if status == 404 || status == 410 { missing.append(place.path) } else { isCut = true }
                continue
            }
            var properties: [XMLElement] = []
            for part in response.all("propstat") where part.first("status").map({ Self.code($0.trimmed) }) == 200 { properties += part.first("prop")?.children ?? [] }
            items.append(Item(path: place.path, properties: properties))
        }
        self.items = items
        self.missing = missing
        self.isCut = isCut
    }

    /// Such as `HTTP/1.1 200 OK`.
    private static func code(_ line: String) -> Int? {
        let words = line.split(separator: " ")
        return words.count >= 2 && words[0].hasPrefix("HTTP/") ? Int(words[1]) : nil
    }
}

extension HTTPMethod {
    init(dav name: StaticString) { self = ByteBuffer(name).withReadableSpan { Token($0) }.map { .other($0) } ?? .get }
}
