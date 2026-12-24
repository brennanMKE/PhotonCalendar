extension EventText {
    package static let linkMark = "[link left out]"

    /// The text without web addresses and numbers to call. Meeting links often stand in the place or the notes.
    ///
    /// A code to join that is written as a plain word or number can't be recognized.
    package var withoutLinks: EventText {
        var result = "", word = ""
        func finishWord() {
            result += Self.looksLikeLink(word) ? Self.linkMark : word
            word = ""
        }
        for character in text.untrustedValue {
            // Brackets and quotes surround links in HTML and in written text.
            if character.isWhitespace || "<>\"'()[]{}|,;".contains(character) {
                finishWord()
                result.append(character)
            } else {
                word.append(character)
            }
        }
        finishWord()
        return EventText(result, limit: .max, lines: lines, isCut: isCut)
    }

    /// Rather too often than not often enough.
    private static func looksLikeLink(_ word: String) -> Bool {
        // Hidden characters don't make it something else.
        let plain = String(String.UnicodeScalarView(word.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })).lowercased()
        if ["://", "www.", "tel:", "sip:", "sips:", "%3a%2f%2f"].contains(where: plain.contains) { return true }
        // Such as `meet.example.com/abc`.
        guard let dot = plain.firstIndex(of: ".") else { return false }
        return plain[dot...].contains { $0 == "/" || $0 == "?" }
    }
}
