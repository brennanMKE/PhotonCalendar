/// One element of an XML document, as far as CalDAV needs it. Comments and all attributes but `name` are left out.
///
/// It is strict, and it knows no document types and no entities of their own (`<!DOCTYPE` is refused). So a document can't
/// grow while it is read, and nothing is ever loaded because of one.
struct XMLElement: Sendable, Equatable {
    enum Problem: Error, Sendable, Equatable { case malformed, tooLarge }

    enum Limit { static let elements = 300_000, depth = 32, namespaces = 64 }

    enum Namespace: String {
        case dav = "DAV:", calDAV = "urn:ietf:params:xml:ns:caldav"
    }

    /// The namespace and the name, whatever prefix the document uses.
    let namespace: String
    let name: String
    /// Without the text of elements in it.
    var text = ""
    /// The attribute `name`, which CalDAV uses for kinds of components.
    var nameAttribute: String?
    var children: [XMLElement] = []

    func all(_ name: String, _ namespace: Namespace = .dav) -> [XMLElement] { children.filter { $0.name == name && $0.namespace == namespace.rawValue } }
    func first(_ name: String, _ namespace: Namespace = .dav) -> XMLElement? { children.first { $0.name == name && $0.namespace == namespace.rawValue } }
    func `is`(_ name: String, _ namespace: Namespace = .dav) -> Bool { self.name == name && self.namespace == namespace.rawValue }

    /// Text without the space around it.
    var trimmed: String {
        func isSpace(_ byte: UInt8) -> Bool { [0x20, 0x09, 0x0A, 0x0D].contains(byte) }
        let bytes = text.utf8
        guard let first = bytes.firstIndex(where: { !isSpace($0) }), let last = bytes.lastIndex(where: { !isSpace($0) }) else { return "" }
        return String(text[first...last])
    }

    /// Text for the content of an element.
    static func escaped(_ text: String) -> String {
        text.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;")
    }
}

extension XMLElement {
    /// Reads a document in UTF-8.
    init(_ bytes: [UInt8]) throws(Problem) {
        var reader = Reader(bytes: bytes)
        self = try reader.document()
    }

    private struct Reader {
        let bytes: [UInt8]
        var index = 0
        var count = 0

        private struct Open {
            /// As it is written, with its prefix.
            let tag: String
            var element: XMLElement
            var text: [UInt8] = []
            let namespaces: [String: String]
        }

        init(bytes: [UInt8]) { self.bytes = bytes }

        private func starts(_ text: StaticString) -> Bool { bytes[index...].starts(with: text.description.utf8) }

        private mutating func skip(past text: StaticString) throws(Problem) {
            let end = Array(text.description.utf8)
            while index < bytes.count {
                if bytes[index] == end[0], bytes[index...].starts(with: end) {
                    index += end.count
                    return
                }
                index += 1
            }
            throw .malformed
        }

        private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D ~= byte && byte != 0x0B && byte != 0x0C) }

        mutating func document() throws(Problem) -> XMLElement {
            if starts("\u{FEFF}") { index += 3 }
            var open: [Open] = [], root: XMLElement?
            while index < bytes.count {
                guard bytes[index] == UInt8(ascii: "<") else {
                    if open.isEmpty {
                        guard Self.isSpace(bytes[index]) else { throw .malformed }
                        index += 1
                    } else {
                        try text(into: &open[open.count - 1].text)
                    }
                    continue
                }
                if starts("<?") {
                    try skip(past: "?>")
                } else if starts("<!--") {
                    index += 4
                    try skip(past: "-->")
                } else if starts("<![CDATA[") {
                    guard !open.isEmpty else { throw .malformed }
                    index += 9
                    let start = index
                    try skip(past: "]]>")
                    open[open.count - 1].text += bytes[start..<index - 3]
                } else if starts("</") {
                    index += 2
                    let tag = try name()
                    skipSpace()
                    guard index < bytes.count, bytes[index] == UInt8(ascii: ">"), let last = open.popLast(), last.tag == tag else { throw .malformed }
                    index += 1
                    try close(last, &open, &root)
                } else {
                    // `<!DOCTYPE` ends up here too, and isn't a name.
                    guard root == nil else { throw .malformed }
                    index += 1
                    let (new, isEmpty) = try start(within: open.last?.namespaces ?? [:])
                    if isEmpty {
                        try close(new, &open, &root)
                    } else {
                        guard open.count < Limit.depth else { throw .tooLarge }
                        open.append(new)
                    }
                }
            }
            guard open.isEmpty, let root else { throw .malformed }
            return root
        }

        private func close(_ closed: Open, _ open: inout [Open], _ root: inout XMLElement?) throws(Problem) {
            var element = closed.element
            guard let text = String(validating: closed.text, as: UTF8.self) else { throw .malformed }
            element.text = text
            if open.isEmpty { root = element } else { open[open.count - 1].element.children.append(element) }
        }

        private mutating func skipSpace() { while index < bytes.count, Self.isSpace(bytes[index]) { index += 1 } }

        private mutating func name() throws(Problem) -> String {
            let start = index
            while index < bytes.count {
                switch bytes[index] {
                case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x3A, 0x5F, 0x80...: index += 1
                default:
                    guard index > start, index - start <= 200, let name = String(validating: bytes[start..<index], as: UTF8.self) else { throw .malformed }
                    return name
                }
            }
            throw .malformed
        }

        /// Up to the next `<`.
        private mutating func text(into text: inout [UInt8]) throws(Problem) {
            while index < bytes.count, bytes[index] != UInt8(ascii: "<") {
                if bytes[index] == UInt8(ascii: "&") { text += try reference() } else {
                    text.append(bytes[index])
                    index += 1
                }
            }
        }

        private mutating func reference() throws(Problem) -> [UInt8] {
            guard let end = bytes[index...].prefix(12).firstIndex(of: UInt8(ascii: ";")) else { throw .malformed }
            let name = String(decoding: bytes[index + 1..<end], as: UTF8.self)
            index = end + 1
            switch name {
            case "lt": return [0x3C]
            case "gt": return [0x3E]
            case "amp": return [0x26]
            case "quot": return [0x22]
            case "apos": return [0x27]
            default:
                let isHex = name.hasPrefix("#x"), digits = name.dropFirst(isHex ? 2 : 1)
                guard name.hasPrefix("#"), digits.utf8.allSatisfy({ $0 != UInt8(ascii: "+") && $0 != UInt8(ascii: "-") }), let number = UInt32(digits, radix: isHex ? 16 : 10), number > 0,
                      let scalar = Unicode.Scalar(number)
                else { throw .malformed }
                return Array(String(Character(scalar)).utf8)
            }
        }

        /// After the `<`, up to and with the `>`.
        private mutating func start(within outer: [String: String]) throws(Problem) -> (Open, isEmpty: Bool) {
            count += 1
            guard count <= Limit.elements else { throw .tooLarge }
            let tag = try name()
            var namespaces = outer, isEmpty = false, own: String?
            while true {
                let before = index
                skipSpace()
                guard index < bytes.count else { throw .malformed }
                if bytes[index] == UInt8(ascii: ">") {
                    index += 1
                    break
                }
                if starts("/>") {
                    index += 2
                    isEmpty = true
                    break
                }
                guard index > before else { throw .malformed }
                let attribute = try name()
                skipSpace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "=") else { throw .malformed }
                index += 1
                skipSpace()
                guard index < bytes.count, bytes[index] == 0x22 || bytes[index] == 0x27 else { throw .malformed }
                let quote = bytes[index]
                index += 1
                var value: [UInt8] = []
                while true {
                    guard index < bytes.count, bytes[index] != UInt8(ascii: "<") else { throw .malformed }
                    if bytes[index] == quote { break }
                    if bytes[index] == UInt8(ascii: "&") { value += try reference() } else {
                        value.append(bytes[index])
                        index += 1
                    }
                }
                index += 1
                if attribute == "name" { own = String(validating: value, as: UTF8.self) }
                if attribute == "xmlns" || attribute.hasPrefix("xmlns:") {
                    guard let text = String(validating: value, as: UTF8.self), namespaces.count < Limit.namespaces else { throw .malformed }
                    namespaces[attribute == "xmlns" ? "" : String(attribute.dropFirst(6))] = text
                }
            }
            let parts = tag.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard parts.count <= 2, parts.allSatisfy({ !$0.isEmpty }) else { throw .malformed }
            let prefix = parts.count == 2 ? parts[0] : ""
            guard let namespace = prefix.isEmpty ? namespaces[""] ?? "" : namespaces[prefix] else { throw .malformed }
            return (Open(tag: tag, element: XMLElement(namespace: namespace, name: parts[parts.count - 1], nameAttribute: own), namespaces: namespaces), isEmpty)
        }
    }
}
