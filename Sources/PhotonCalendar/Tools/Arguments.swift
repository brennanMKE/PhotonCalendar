// `Arguments` follows PhotonMail's Sources/PhotonMail/HTTP/ReadingForm.swift at 6f7f440.

import AgentInterface
import JSON

/// What is wrong with the arguments of a tool, for the model that wrote them.
struct ArgumentProblem: Error, Equatable { let text: String }

/// An argument of a tool.
struct Field: Sendable {
    let name: StaticString
    let schema: JSONOutput
    var isRequired = false

    init(_ name: StaticString, _ limits: [JSONOutput.Member], isRequired: Bool = false, _ about: String) {
        self.name = name
        self.isRequired = isRequired
        schema = .object(limits + [.init("description", .string(about))])
    }

    static func schema(of fields: [Field]) -> JSONOutput {
        var schema: [JSONOutput.Member] = [.init("type", "object"), .init("properties", .object(fields.map { .init($0.name, $0.schema) }))]
        let required = fields.filter(\.isRequired)
        if !required.isEmpty { schema.append(.init("required", .array(required.map { .string($0.name.description) }))) }
        return .object(schema + [.init("additionalProperties", .boolean(false))])
    }
}

/// The members of an object that has only known ones, and all that are required.
struct Arguments {
    private var members: [JSONValue.Member] = []

    init(_ value: JSONValue?, _ fields: [Field]) throws(ArgumentProblem) {
        if let value {
            guard case .object(let members) = value.content else { throw ArgumentProblem(text: "The arguments must be a JSON object.") }
            self.members = members
        }
        let names = fields.map(\.name.description)
        // Without repeating it: it can be long, and the model knows what it wrote.
        if members.contains(where: { member in !names.contains { $0.utf8.elementsEqual(member.key) } }) {
            throw ArgumentProblem(text: "There is an unknown argument. " + (names.isEmpty ? "This tool has none." : "Known: \(names.joined(separator: ", ")).")
            )
        }
        for field in fields where field.isRequired && content(field.name) == nil {
            throw ArgumentProblem(text: "\"\(field.name)\" is missing.")
        }
    }

    private func content(_ name: StaticString) -> JSONValue.Content? {
        members.first { $0.key.elementsEqual(name.description.utf8) }?.value.content
    }

    func text(_ name: StaticString) throws(ArgumentProblem) -> String? {
        switch content(name) {
        case nil: return nil
        case .string(let bytes): return String(decoding: bytes, as: UTF8.self)
        default: throw ArgumentProblem(text: "\"\(name)\" must be a string.")
        }
    }

    func flag(_ name: StaticString) throws(ArgumentProblem) -> Bool? {
        switch content(name) {
        case nil: return nil
        case .boolean(let value): return value
        default: throw ArgumentProblem(text: "\"\(name)\" must be true or false.")
        }
    }

    func number(_ name: StaticString, _ range: ClosedRange<Int>) throws(ArgumentProblem) -> Int? {
        switch content(name) {
        case nil: return nil
        case .integer(let value) where range.contains(value): return value
        default: throw ArgumentProblem(text: "\"\(name)\" must be a whole number from \(range.lowerBound) to \(range.upperBound).")
        }
    }

    func texts(_ name: StaticString, atLeast least: Int = 1, limit: Int) throws(ArgumentProblem) -> [String]? {
        guard let content = content(name) else { return nil }
        let problem = ArgumentProblem(text: "\"\(name)\" must be a list of \(least) to \(limit) strings.")
        guard case .array(let elements) = content, least...limit ~= elements.count else { throw problem }
        var texts: [String] = []
        for element in elements {
            guard case .string(let bytes) = element.content else { throw problem }
            texts.append(String(decoding: bytes, as: UTF8.self))
        }
        return texts
    }
}
