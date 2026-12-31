import Testing
@testable import EdgeDaemonKit

@Suite struct CCharsTests {
    private func cChars(_ bytes: [UInt8]) -> [CChar] { bytes.map { CChar(bitPattern: $0) } }

    @Test func stopsAtTheFirstNUL() {
        #expect(String(validatingCChars: [104, 105, 0, 120, 121]) == "hi")
        #expect(String(validatingCChars: [0, 0]) == "")
        #expect(String(validatingCChars: [104, 105]) == "hi")   // no terminator at all
        #expect(String(validatingCChars: cChars([0x61, 0, 0xFF])) == "a")   // bytes after the NUL are never read
    }

    @Test func decodesUTF8() {
        #expect(String(validatingCChars: cChars([0xC3, 0xA9, 0])) == "é")
    }

    /// Repairing would hand callers a string that names a different path or address.
    @Test func refusesInvalidUTF8() {
        #expect(String(validatingCChars: cChars([0x2F, 0xFF, 0x2F, 0])) == nil)   // stray byte
        #expect(String(validatingCChars: cChars([0x61, 0xC3, 0])) == nil)         // truncated sequence
        #expect(String(validatingCChars: cChars([0xC0, 0xAF, 0])) == nil)         // overlong "/"
        #expect(String(validatingCChars: cChars([0xED, 0xA0, 0x80, 0])) == nil)        // UTF-16 surrogate
        #expect(String(validatingCChars: cChars([0xF4, 0x90, 0x80, 0x80, 0])) == nil)  // above U+10FFFF
    }
}
