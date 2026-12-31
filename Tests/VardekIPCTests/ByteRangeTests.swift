import Testing
@testable import VardekIPC

@Suite struct ByteRangeTests {
    @Test func acceptsOnlyOneClosedRange() {
        let cases: [(String, Int, Int)] = [
            ("bytes=0-1", 0, 1), ("bytes=0-0", 0, 0), ("bytes=5-5", 5, 5), ("bytes=252-16551", 252, 16551),
            ("bytes=00000000-99999999", 0, 99_999_999),
        ]
        for (header, first, last) in cases {
            let range = ByteRange(header: header)
            #expect(range?.first == first && range?.last == last, Comment(rawValue: header))
        }
    }

    /// Everything a widget can put in a `Range` header that is not `bytes=<first>-<last>`.
    /// Refused means "no range": the caller answers with the whole file, as it does today.
    @Test func refusesEveryOtherShape() {
        let hostile = [
            "", "bytes", "bytes=", "bytes=-", "bytes=0-", "bytes=-0", "bytes=-5", "bytes=5-2",
            "bytes=0-1,5-6", "bytes=0-1, 5-6", "items=0-1", "BYTES=0-1", "Bytes=0-1", " bytes=0-1",
            "bytes= 0-1", "bytes=0 - 1", "bytes=0-1 ", "bytes=+0-1", "bytes=0-+1", "bytes=-0-1",
            "bytes=0x0-1", "bytes=0-1e2", "bytes=0--1", "bytes=0-1-2", "bytes=0-1/2",
            "bytes=0-123456789", "bytes=123456789-123456789",
            "bytes=99999999999999999999-", "bytes=0-18446744073709551615", "bytes=9223372036854775807-",
            "bytes=0-9223372036854775807", "bytes=0-1\r\nX: y", "bytes=0-1\n", "bytes=0-1\0",
            "bytes=\u{0660}-\u{0661}",   // Arabic-Indic digits
            "bytes=0-\u{FF11}",          // fullwidth digit
            "bytes=0-1\u{301}",          // combining mark on the last digit
        ]
        for header in hostile {
            #expect(ByteRange(header: header) == nil, Comment(rawValue: header.debugDescription))
        }
    }

    /// The shell never forwards what the widget wrote, only this.
    @Test func headerIsRebuiltFromTheParsedNumbers() {
        #expect(ByteRange(header: "bytes=007-0010")?.header == "bytes=7-10")
        #expect(ByteRange(header: "bytes=0-99999999")?.header == "bytes=0-99999999")
    }

    @Test func clampNeverLeavesTheFile() {
        for length in 0...6 {
            for first in 0...7 {
                for last in first...8 {
                    let range = ByteRange(header: "bytes=\(first)-\(last)")!
                    let clamped = range.clamped(to: length)
                    if first >= length {
                        #expect(clamped == nil, Comment(rawValue: "\(first)-\(last) of \(length)"))
                    } else {
                        #expect(clamped == first...min(last, length - 1), Comment(rawValue: "\(first)-\(last) of \(length)"))
                    }
                }
            }
        }
        #expect(ByteRange(header: "bytes=0-1")!.clamped(to: -1) == nil)
    }

    /// The shell's check on a 206 it is about to hand to WebKit: the reply must describe exactly
    /// the bytes that were asked for and exactly the body that arrived.
    @Test func replyCheckAcceptsOnlyTheExactSpan() {
        let range = ByteRange(header: "bytes=0-1")!
        #expect(range.contentRange(matching: "bytes 0-1/10", bodyCount: 2) == "bytes 0-1/10")
        #expect(range.contentRange(matching: "bytes 0-1/2", bodyCount: 2) == "bytes 0-1/2")
        // A request past the end is answered up to the last byte.
        let tail = ByteRange(header: "bytes=5-100")!
        #expect(tail.contentRange(matching: "bytes 5-9/10", bodyCount: 5) == "bytes 5-9/10")
        // Leading zeros in the reply are not echoed.
        #expect(range.contentRange(matching: "bytes 00-01/0010", bodyCount: 2) == "bytes 0-1/10")
    }

    @Test func replyCheckRefusesEverythingElse() {
        let range = ByteRange(header: "bytes=0-5")!
        let refused: [(String, Int)] = [
            ("bytes 0-5/10", 5), ("bytes 0-5/10", 7), ("bytes 0-5/10", 0),     // body is not the span
            ("bytes 0-3/10", 4),                                             // short answer
            ("bytes 1-5/10", 5), ("bytes 0-6/10", 7),                        // not what was asked
            ("bytes 0-5/4", 6), ("bytes 0-5/0", 6), ("bytes 0-5/6", 5),      // total disagrees
            ("bytes 0-5/-9223372036854775808", 6), ("bytes 0-5/+10", 6), ("bytes 0-5/*", 6),
            ("bytes 0-5/123456789", 6), ("bytes 0-5/10 ", 6), ("bytes 0-5/10\r\nX: y", 6),
            ("bytes */10", 6), ("BYTES 0-5/10", 6), ("bytes=0-5/10", 6), ("bytes 0-5", 6), ("", 6),
            ("bytes 0-5/1\u{0660}", 6),
        ]
        for (header, count) in refused {
            #expect(range.contentRange(matching: header, bodyCount: count) == nil,
                    Comment(rawValue: "\(header.debugDescription) with \(count) bytes"))
        }
        // The reply is clamped by its own total, so a range that runs past it is the tail.
        #expect(range.contentRange(matching: "bytes 0-3/4", bodyCount: 4) == "bytes 0-3/4")
    }
}
