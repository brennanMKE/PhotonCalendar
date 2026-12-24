/// Why a text isn't an iCalendar object, or can't be changed. Holds nothing of the text.
package enum ICalendarError: Error, Sendable, Hashable {
    case tooLong
    /// Not as RFC 5545 has it.
    case malformed
    /// It says something that PhotonCalendar can't change without getting it wrong.
    case unsupported
}

/// An iCalendar object as RFC 5545 has it: lines and components in their order.
///
/// Everything is kept, also what PhotonCalendar doesn't know, so that a changed event can be written back without losses.
/// Only the folding of lines is different then.
package struct ICalendar: Sendable, Equatable {
    package enum Limit {
        package static let bytes = 1024 * 1024
        static let line = 256 * 1024, lines = 20_000, components = 5000, depth = 5, parameters = 50, bytesInLine = 75
    }

    struct Component: Sendable, Equatable {
        /// In capitals.
        let name: String
        var properties: [Property] = []
        /// Components always come after the properties.
        var components: [Component] = []

        func all(_ name: StaticString) -> [Property] { properties.filter { $0.isNamed(name) } }

        /// Nil if there is none. More than one is an error.
        func one(_ name: StaticString) throws(ICalendarError) -> Property? {
            let found = all(name)
            guard found.count <= 1 else { throw .malformed }
            return found.first
        }

        func value(_ name: StaticString) throws(ICalendarError) -> String? { try one(name)?.value }
        func text(_ name: StaticString) throws(ICalendarError) -> String? { try one(name)?.text }

        /// Puts the new ones where the first old one was, or at the end.
        mutating func set(_ name: StaticString, _ new: [Property]) {
            let place = properties.firstIndex { $0.isNamed(name) } ?? properties.endIndex
            properties.removeAll { $0.isNamed(name) }
            properties.insert(contentsOf: new, at: min(place, properties.count))
        }
        mutating func set(_ name: StaticString, _ value: String?) { set(name, value.map { [Property(name, $0)] } ?? []) }
    }

    /// One line, such as `DTSTART;TZID=Europe/Berlin:20270602T090000`.
    struct Property: Sendable, Equatable {
        /// Without folding, as it was read.
        let line: String
        /// In capitals.
        let name: String
        let parameters: [(name: String, values: [String])]
        /// As it is written, so a text still has its backslashes.
        let value: String

        static func == (a: Self, b: Self) -> Bool { a.line == b.line }
        func isNamed(_ name: StaticString) -> Bool { self.name == name.description }

        /// The first value, if the line has the parameter.
        func parameter(_ name: StaticString) -> String? { parameters.first { $0.name == name.description }?.values.first }

        /// - Parameters:
        ///   - parameters: names, and values that need no quotes or get them here. They can't have quotes themselves.
        ///   - value: without characters that would end the line.
        init(_ name: StaticString, _ parameters: [(StaticString, String)] = [], _ value: String) {
            self.name = name.description
            self.parameters = parameters.map { ($0.description, [$1]) }
            self.value = value
            line = self.name + parameters.map { name, value in
                ";\(name)=" + (value.utf8.contains { [0x2C, 0x3A, 0x3B].contains($0) } ? "\"\(value)\"" : value)
            }.joined() + ":" + value
        }

        init(_ name: StaticString, _ value: String) { self.init(name, [], value) }

        /// Nil if the text has characters that iCalendar can't hold.
        static func text(_ name: StaticString, _ text: String) -> Property? {
            var value = ""
            // "\r\n" is one Character, but two of these.
            let scalars = Array(text.unicodeScalars)
            for (index, scalar) in scalars.enumerated() {
                switch scalar {
                case "\\": value += "\\\\"
                case ";": value += "\\;"
                case ",": value += "\\,"
                case "\n": value += "\\n"
                case "\r": if index + 1 == scalars.count || scalars[index + 1] != "\n" { value += "\\n" }
                case "\t": value.unicodeScalars.append(scalar)
                default:
                    guard scalar.value >= 0x20, scalar.value != 0x7F else { return nil }
                    value.unicodeScalars.append(scalar)
                }
            }
            return Property(name, value)
        }

        /// The value of a property that is a text.
        var text: String { Self.unescaped(value) }

        static func unescaped(_ value: String) -> String {
            guard value.utf8.contains(0x5C) else { return value }
            var text = String.UnicodeScalarView(), isEscaped = false
            for scalar in value.unicodeScalars {
                if isEscaped {
                    text.append(scalar == "n" || scalar == "N" ? "\n" : scalar)
                    isEscaped = false
                } else if scalar == "\\" {
                    isEscaped = true
                } else {
                    text.append(scalar)
                }
            }
            return String(text)
        }
    }

    /// The `VCALENDAR`.
    var root: Component

    init(root: Component) { self.root = root }

    // MARK: Reading

    /// Reads exactly one `VCALENDAR`.
    package init(_ bytes: [UInt8]) throws(ICalendarError) {
        guard bytes.count <= Limit.bytes else { throw .tooLong }
        var open: [Component] = [], root: Component?, count = 0
        for line in try Self.lines(bytes) {
            // Some servers end with an empty line.
            if line.isEmpty { continue }
            guard root == nil else { throw .malformed }
            let property = try Property(line: line)
            switch property.name {
            case "BEGIN":
                count += 1
                guard count <= Limit.components, open.count < Limit.depth else { throw .tooLong }
                let name = property.value.uppercased()
                guard Self.isName(name), open.isEmpty == (name == "VCALENDAR") else { throw .malformed }
                open.append(Component(name: name))
            case "END":
                guard let last = open.popLast(), last.name == property.value.uppercased() else { throw .malformed }
                if open.isEmpty { root = last } else { open[open.count - 1].components.append(last) }
            default:
                guard !open.isEmpty else { throw .malformed }
                open[open.count - 1].properties.append(property)
            }
        }
        guard let root else { throw .malformed }
        self.root = root
    }

    /// The lines without folding. A line can be folded within a character, so this is about bytes.
    private static func lines(_ bytes: [UInt8]) throws(ICalendarError) -> [String] {
        var lines: [String] = [], line: [UInt8] = [], index = 0
        func end() throws(ICalendarError) {
            guard lines.count < Limit.lines else { throw .tooLong }
            guard let text = String(validating: line, as: UTF8.self) else { throw .malformed }
            lines.append(text)
            line.removeAll(keepingCapacity: true)
        }
        while index < bytes.count {
            var byte = bytes[index]
            if byte == 0x0D, index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                index += 1
                byte = 0x0A
            }
            index += 1
            if byte == 0x0A {
                if index < bytes.count, bytes[index] == 0x20 || bytes[index] == 0x09 { index += 1 } else { try end() }
                continue
            }
            guard byte >= 0x20 || byte == 0x09, byte != 0x7F else { throw .malformed }
            guard line.count < Limit.line else { throw .tooLong }
            line.append(byte)
        }
        if !line.isEmpty { try end() }
        return lines
    }

    fileprivate static func isName(_ text: some StringProtocol) -> Bool {
        1...64 ~= text.utf8.count && text.utf8.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D: true
            default: false
            }
        }
    }

    // MARK: Writing

    /// Each line ends with CR LF and has at most 75 bytes, and no character is split.
    package var bytes: [UInt8] {
        var bytes: [UInt8] = []
        func add(_ line: String) {
            var length = 0
            for scalar in line.unicodeScalars {
                let size = UTF8.width(scalar)
                if length + size > Limit.bytesInLine {
                    bytes += [0x0D, 0x0A, 0x20]
                    length = 1
                }
                bytes += UTF8.encode(scalar)!
                length += size
            }
            bytes += [0x0D, 0x0A]
        }
        func add(_ component: Component) {
            add("BEGIN:\(component.name)")
            for property in component.properties { add(property.line) }
            for inner in component.components { add(inner) }
            add("END:\(component.name)")
        }
        add(root)
        return bytes
    }
}

extension ICalendar.Property {
    init(line: String) throws(ICalendarError) {
        let bytes = Array(line.utf8)
        var index = 0
        func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
        /// Up to one of these. It has to come.
        func end(_ stops: [UInt8]) throws(ICalendarError) -> Int {
            guard let found = bytes[index...].firstIndex(where: { stops.contains($0) }) else { throw .malformed }
            return found
        }
        let colon: UInt8 = 0x3A, semicolon: UInt8 = 0x3B, comma: UInt8 = 0x2C, equals: UInt8 = 0x3D, quote: UInt8 = 0x22
        let nameEnd = try end([colon, semicolon]), name = text(0..<nameEnd)
        guard ICalendar.isName(name) else { throw .malformed }
        index = nameEnd

        var parameters: [(name: String, values: [String])] = []
        while bytes[index] == semicolon {
            index += 1
            let nameEnd = try end([equals, colon, semicolon]), name = text(index..<nameEnd).uppercased()
            guard bytes[nameEnd] == equals, ICalendar.isName(name), !parameters.contains(where: { $0.name == name }), parameters.count < ICalendar.Limit.parameters
            else { throw .malformed }
            index = nameEnd
            var values: [String] = []
            repeat {
                index += 1
                if index < bytes.count, bytes[index] == quote {
                    index += 1
                    let close = try end([quote])
                    values.append(text(index..<close))
                    index = close + 1
                    guard index < bytes.count, [comma, semicolon, colon].contains(bytes[index]) else { throw .malformed }
                } else {
                    let stop = try end([comma, semicolon, colon])
                    guard !bytes[index..<stop].contains(quote) else { throw .malformed }
                    values.append(text(index..<stop))
                    index = stop
                }
            } while bytes[index] == comma
            parameters.append((name, values.map(Self.withoutCarets)))
        }
        self.line = line
        self.name = name.uppercased()
        self.parameters = parameters
        value = text(index + 1..<bytes.count)
    }

    /// RFC 6868: quotes and new lines in parameters are written with `^`.
    private static func withoutCarets(_ text: String) -> String {
        guard text.utf8.contains(0x5E) else { return text }
        var result = "", isEscaped = false
        for character in text {
            guard isEscaped else {
                if character == "^" { isEscaped = true } else { result.append(character) }
                continue
            }
            isEscaped = false
            switch character {
            case "n": result.append("\n")
            case "'": result.append("\"")
            case "^": result.append("^")
            default: result += "^\(character)"
            }
        }
        return isEscaped ? result + "^" : result
    }
}
