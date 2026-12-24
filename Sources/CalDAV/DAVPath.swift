package import ProviderHTTP

/// A path at the server, without its encoding. Two paths are the same if they mean the same, however they are written.
struct DAVPath: Sendable, Hashable {
    let parts: [String]
    /// Folders end with a slash.
    let isFolder: Bool

    init(parts: [String], isFolder: Bool) {
        self.parts = parts
        self.isFolder = isFolder
    }

    /// Nil if it isn't an absolute path, has steps such as `..`, or could be read in two ways.
    init?(_ text: String) {
        guard text.utf8.first == UInt8(ascii: "/"), text.utf8.count <= 4096 else { return nil }
        var parts = text.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(Self.decoded)
        isFolder = parts.last == .some("")
        if isFolder { parts.removeLast() }
        var found: [String] = []
        for part in parts {
            guard let part, !part.isEmpty, part != ".", part != "..", part.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F && $0 != "/" }) else { return nil }
            found.append(part)
        }
        self.parts = found
    }

    /// As it is sent. No part can be a step such as `..`.
    var target: String {
        guard !parts.isEmpty else { return "/" }
        return "/" + parts.map(ProviderRequest.encoded).joined(separator: "/") + (isFolder ? "/" : "")
    }

    /// Nil if the name can't be one.
    func file(_ name: String) -> DAVPath? {
        guard ProviderRequest.segment(name) != nil, !name.utf8.contains(UInt8(ascii: "/")) else { return nil }
        return DAVPath(parts: parts + [name], isFolder: false)
    }

    /// The name of something directly in this folder. Nil for everything else.
    func name(of path: DAVPath) -> String? { path.parts.count == parts.count + 1 && path.parts.starts(with: parts) ? path.parts.last : nil }

    private static func decoded(_ text: Substring) -> String? {
        var bytes: [UInt8] = [], rest = Array(text.utf8)[...]
        while let byte = rest.popFirst() {
            guard byte == UInt8(ascii: "%") else {
                // A query or a fragment isn't part of a path.
                guard byte != UInt8(ascii: "?"), byte != UInt8(ascii: "#") else { return nil }
                bytes.append(byte)
                continue
            }
            func digit() -> UInt8? { rest.popFirst().flatMap { Character(Unicode.Scalar($0)).hexDigitValue }.map(UInt8.init) }
            guard let high = digit(), let low = digit() else { return nil }
            bytes.append(high << 4 | low)
        }
        return String(validating: bytes, as: UTF8.self)
    }
}

/// Where a CalDAV server is, and which other hosts may get the login.
package struct CalDAVServer: Sendable, Hashable {
    package let host: ProviderHost
    let path: DAVPath

    /// - Parameter address: such as `https://dav.example.com/dav/`. Only HTTPS, and without a login in it.
    package init?(_ address: String) {
        guard let (host, path) = Self.parts(address) else { return nil }
        self.host = host
        self.path = path
    }

    /// Reads a path or an address that the server gave. Nil if the login may not be sent there.
    func place(_ text: String) -> CalDAVPlace? {
        if text.hasPrefix("/"), !text.hasPrefix("//") { return DAVPath(text).map { CalDAVPlace(host: host, path: $0) } }
        guard let (other, path) = Self.parts(text), other == host || isPartner(other) else { return nil }
        return CalDAVPlace(host: other, path: path)
    }

    /// iCloud keeps each account's calendars at a host of its own, such as `p42-caldav.icloud.com`. Nobody else does so.
    package var hasPartners: Bool { host.name == "caldav.icloud.com" }

    private func isPartner(_ other: ProviderHost) -> Bool {
        guard hasPartners, other.port == 443, other.name.hasPrefix("p"), other.name.hasSuffix("-caldav.icloud.com") else { return false }
        let digits = other.name.dropFirst().dropLast("-caldav.icloud.com".count)
        return 1...4 ~= digits.utf8.count && digits.utf8.allSatisfy { 0x30...0x39 ~= $0 }
    }

    private static func parts(_ address: String) -> (ProviderHost, DAVPath)? {
        guard address.lowercased().hasPrefix("https://") else { return nil }
        let rest = address.dropFirst(8), slash = rest.firstIndex(of: "/") ?? rest.endIndex
        let sides = rest[..<slash].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let name = sides.first, let path = DAVPath(slash == rest.endIndex ? "/" : String(rest[slash...])) else { return nil }
        var port = 443
        if sides.count == 2 {
            guard let number = Int(sides[1]), sides[1].utf8.allSatisfy({ 0x30...0x39 ~= $0 }) else { return nil }
            port = number
        }
        return ProviderHost(String(name), port: port).map { ($0, path) }
    }
}

/// A path at one host of the provider.
struct CalDAVPlace: Sendable, Hashable {
    let host: ProviderHost
    let path: DAVPath
}
