import Foundation

extension String {
    /// The text of a NUL-terminated C buffer, or nil when it is not valid UTF-8. Callers refuse or
    /// skip such input instead of acting on a repaired copy (`String(cString:)` on an array is
    /// deprecated, and repairs invalid bytes silently).
    init?(validatingCChars buffer: [CChar]) {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.utf8.elementsEqual(bytes) else { return nil }   // decoding repaired something
        self = text
    }
}
