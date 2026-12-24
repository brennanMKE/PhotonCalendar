extension JSONValue {
    /// The member of an object, or `nil` if there is none or this isn't an object.
    package func member(_ key: StaticString) -> JSONValue? {
        guard case .object(let members) = content else { return nil }
        return members.first { $0.key.elementsEqual(key.description.utf8) }?.value
    }

    package subscript(key: StaticString) -> Content? { member(key)?.content }

    /// An object without one of its members.
    package func removing(_ key: StaticString) -> JSONValue {
        guard case .object(let members) = content else { return self }
        return JSONValue(content: .object(members.filter { !$0.key.elementsEqual(key.description.utf8) }), offset: offset)
    }

    /// A string, or `nil` if there is none or it is something else.
    package func text(_ key: StaticString) -> String? {
        if case .string(let bytes) = self[key] { String(decoding: bytes, as: UTF8.self) } else { nil }
    }

    package func flag(_ key: StaticString) -> Bool? { if case .boolean(let value) = self[key] { value } else { nil } }
    package func list(_ key: StaticString) -> [JSONValue]? { if case .array(let values) = self[key] { values } else { nil } }
}
