import AgentInterface
import Foundation
import Testing

@Suite struct Base64Tests {
    @Test func everyLength() {
        for length in 0..<70 {
            let bytes = (0..<length).map { UInt8(truncatingIfNeeded: $0 * 37 + 200) }
            let padded = Data(bytes).base64EncodedString()
            let forURL = padded.replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
            #expect(Base64.decode(padded.utf8) == bytes)
            #expect(Base64.decode(forURL.utf8) == bytes)
            #expect(Base64.encodeForURL(bytes) == forURL)
        }
    }

    @Test(arguments: ["A", "AB=", "AA=A", "A A=", "====", "AB", "AAB", "é", "AAAA=", "AAAA=="])
    func damaged(_ text: String) { #expect(Base64.decode(text.utf8) == nil) }
}
