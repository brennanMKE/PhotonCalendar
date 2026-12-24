/// Characters that a person doesn't see, or that change the order in which they see the others.
package enum HiddenCharacters {
    package static func areIn(_ text: String, lines: EventText.Lines) -> Bool {
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if isHidden(scalar, after: previous, lines: lines) { return true }
            previous = scalar
        }
        return false
    }

    package static func reveal(_ text: String, lines: EventText.Lines) -> String {
        var shown = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if isHidden(scalar, after: previous, lines: lines) {
                let digits = String(scalar.value, radix: 16, uppercase: true)
                shown.append(contentsOf: "⟨U+\(String(repeating: "0", count: max(0, 4 - digits.count)))\(digits)⟩".unicodeScalars)
            } else {
                shown.append(scalar)
            }
            previous = scalar
        }
        return String(shown)
    }

    private static func isHidden(_ scalar: Unicode.Scalar, after previous: Unicode.Scalar?, lines: EventText.Lines) -> Bool {
        if scalar.isASCII {
            switch scalar {
            case "\t", "\n": return lines == .one
            // A single return can make a terminal write over the start of the line.
            default: return scalar.value < 0x20 || scalar.value == 0x7F
            }
        }
        switch scalar {
        // The joiners and these two variation selectors are part of emoji and of several scripts. After a
        // Latin letter or after each other they have no use, and could carry a hidden message.
        case "\u{200C}", "\u{200D}":
            guard let previous, !previous.isASCII else { return true }
            return previous == "\u{200C}" || previous == "\u{200D}"
        case "\u{FE0E}", "\u{FE0F}":
            guard let previous else { return true }
            if previous.isASCII { return !("0"..."9" ~= previous || previous == "#" || previous == "*") }
            return previous.properties.isDefaultIgnorableCodePoint
        // An empty braille cell looks like a space.
        case "\u{2800}": return true
        // These are format characters that can be seen, such as the Arabic sign for a year.
        case "\u{600}"..."\u{605}", "\u{6DD}", "\u{70F}", "\u{890}", "\u{891}", "\u{8E2}", "\u{110BD}", "\u{110CD}": return false
        default: break
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}
