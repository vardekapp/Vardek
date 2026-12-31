/// The one byte-range grammar on the widget media path: exactly `bytes=<first>-<last>`.
///
/// A widget can put anything in a `Range` header, and WebKit's media loader has only been seen
/// to send this closed form. So nothing else is interpreted: no open-ended or suffix range, no
/// list, no other unit. A header that does not parse is "no range", never an error: the caller
/// answers with the whole file, which a media element cannot play from. Pure and
/// Foundation-free, like `Identifier`, so the shell and the daemon share one parser; every check
/// is on UTF-8 bytes and happens before any arithmetic.
public struct ByteRange: Equatable, Sendable {
    public let first: Int
    public let last: Int

    public init?(header: String) {
        let bytes = Array(header.utf8)
        guard bytes.count <= 23, bytes.starts(with: Array("bytes=".utf8)) else { return nil }
        let parts = bytes.dropFirst(6).split(separator: UInt8(ascii: "-"), omittingEmptySubsequences: false)
        guard parts.count == 2, let first = Self.number(parts[0]), let last = Self.number(parts[1]),
              first <= last else { return nil }
        self.first = first
        self.last = last
    }

    /// The header rebuilt from the parsed numbers. This, not the caller's text, is what crosses
    /// the private session.
    public var header: String { "bytes=\(first)-\(last)" }

    /// The part of this range inside a file of `length` bytes, or nil when it starts past the end.
    public func clamped(to length: Int) -> ClosedRange<Int>? {
        first < length ? first...min(last, length - 1) : nil
    }

    /// Checks a 206 reply against this request: `reply` must be `bytes <a>-<b>/<total>` naming
    /// exactly this range clamped to `total`, and the body must be exactly that many bytes.
    /// Returns the `Content-Range` value rebuilt from the numbers, or nil to refuse the reply.
    public func contentRange(matching reply: String, bodyCount: Int) -> String? {
        let bytes = Array(reply.utf8)
        guard bytes.count <= 32, bytes.starts(with: Array("bytes ".utf8)) else { return nil }
        let halves = bytes.dropFirst(6).split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard halves.count == 2 else { return nil }
        let span = halves[0].split(separator: UInt8(ascii: "-"), omittingEmptySubsequences: false)
        guard span.count == 2, let from = Self.number(span[0]), let to = Self.number(span[1]),
              let total = Self.number(halves[1]), let expected = clamped(to: total),
              from == expected.lowerBound, to == expected.upperBound, bodyCount == expected.count
        else { return nil }
        return "bytes \(from)-\(to)/\(total)"
    }

    /// 1–8 ASCII digits (a widget file is at most 10 MiB, which is 8 digits), so the value
    /// cannot overflow.
    private static func number(_ digits: ArraySlice<UInt8>) -> Int? {
        guard (1...8).contains(digits.count) else { return nil }
        var value = 0
        for byte in digits {
            guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
            value = value * 10 + Int(byte - UInt8(ascii: "0"))
        }
        return value
    }
}
