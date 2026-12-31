import Testing
@testable import VardekIPC

@Suite struct IdentifierTests {
    private func rejection(_ s: String, _ kind: Identifier.Kind) -> Identifier.Rejection? {
        if case .failure(let r) = Identifier.check(s, as: kind) { return r }
        return nil
    }

    @Test func idKindsAcceptTheDocumentedCharset() {
        for kind in [Identifier.Kind.widgetID, .actionID, .approvalKey] {
            for ok in ["a", "com.vardek.clock", "app.vardek.nixie-clock", "A_b-9.c", "x.", String(repeating: "a", count: 128)] {
                #expect(Identifier.isValid(ok, as: kind), Comment(rawValue: ok))
            }
        }
    }

    @Test func idKindsRefuseEverythingElse() {
        let cases: [(String, Identifier.Rejection)] = [
            ("", .empty), (".", .dotName), ("..", .dotName), (".hidden", .leadingDot), ("..x", .leadingDot),
            (String(repeating: "a", count: 129), .tooLong),
            ("a\n", .badCharacter), ("a\r\n", .badCharacter), ("a b", .badCharacter), ("a/b", .badCharacter),
            ("a\\b", .badCharacter), ("a%2e", .badCharacter), ("a\u{0}b", .badCharacter),
            ("caf\u{e9}", .badCharacter), ("\u{FF21}", .badCharacter), ("a\u{301}", .badCharacter),
        ]
        for (value, expected) in cases {
            #expect(rejection(value, .widgetID) == expected, Comment(rawValue: "widgetID \(value.debugDescription)"))
            #expect(rejection(value, .actionID) == expected, Comment(rawValue: "actionID \(value.debugDescription)"))
        }
    }

    @Test func installationIDIsExactly64LowercaseHex() {
        let hex = String(repeating: "ab12", count: 16)
        #expect(Identifier.isValid(hex, as: .installationID))
        #expect(rejection(String(hex.dropLast()), .installationID) == .wrongShape)
        #expect(rejection(hex + "0", .installationID) == .wrongShape)
        #expect(rejection(hex.uppercased(), .installationID) == .wrongShape)
        #expect(rejection(hex + "\n", .installationID) == .wrongShape)   // regex `$` would accept this
        #expect(rejection(String(repeating: "g", count: 64), .installationID) == .wrongShape)
        #expect(rejection("", .installationID) == .empty)
    }

    @Test func secretKeysAreStricterThanIds() {
        #expect(Identifier.isValid("API_KEY", as: .secretKey))
        #expect(Identifier.isValid("apiKey9", as: .secretKey))
        for bad in ["API-KEY", "api.key", "a b", "KEY\n", "", String(repeating: "K", count: 129)] {
            #expect(!Identifier.isValid(bad, as: .secretKey), Comment(rawValue: bad.debugDescription))
        }
    }

    /// Profile names are free-form labels that travel in a URL path segment, so only characters
    /// that would split or smuggle a segment are refused; spaces, '%' and non-ASCII stay legal.
    @Test func profileNames() {
        for ok in ["night", "Café", "50% off", "a%2Fb", "Movie night 🎬", String(repeating: "n", count: 300)] {
            #expect(Identifier.isValid(ok, as: .profileName), Comment(rawValue: ok))
        }
        #expect(rejection("", .profileName) == .empty)
        for bad in ["A/B", "a\\b", "a\u{0}b", "a\nb", "a\tb", "/"] {
            #expect(rejection(bad, .profileName) == .badCharacter, Comment(rawValue: bad.debugDescription))
        }
    }

    @Test func backgroundFilenames() {
        for ok in ["wall.png", "wall.PNG", "a.b.jpeg", "100%.png", "caf\u{e9}.webp", "a%41.jpg"] {
            #expect(Identifier.isValid(ok, as: .backgroundFilename), Comment(rawValue: ok))
        }
        #expect(rejection("", .backgroundFilename) == .empty)
        #expect(rejection(".hidden.png", .backgroundFilename) == .leadingDot)
        for bad in ["a/b.png", "a\\b.png", "a\u{0}.png", "a\n.png", "a\t.png"] {
            #expect(rejection(bad, .backgroundFilename) == .badCharacter, Comment(rawValue: bad.debugDescription))
        }
        for bad in ["wall.txt", "wall", "wall.", "png", "wall.png.exe"] {
            #expect(rejection(bad, .backgroundFilename) == .badExtension, Comment(rawValue: bad))
        }
    }

    /// A media path is written into the widget's Content-Security-Policy, so it may only hold
    /// characters that cannot end a source or a directive and that a URL never percent-encodes.
    @Test func mediaPaths() {
        for ok in ["tone.mp3", "sounds/ding.mp3", "a/b/c-d_e.MP3", "x.tar.mp3", "9.mp3",
                   String(repeating: "a", count: 124) + ".mp3"] {
            #expect(Identifier.isValid(ok, as: .mediaPath), Comment(rawValue: ok))
        }
        #expect(rejection("", .mediaPath) == .empty)
        #expect(rejection(String(repeating: "a", count: 125) + ".mp3", .mediaPath) == .tooLong)
        // Length is judged in bytes before the path is copied: a widget may carry very long
        // paths, and this rule runs on every response.
        #expect(rejection(String(repeating: "\u{e9}", count: 100) + ".mp3", .mediaPath) == .tooLong)
        for bad in ["a b.mp3", "a;b.mp3", "a'b.mp3", "a,b.mp3", "a%20b.mp3", "a*.mp3", "a?.mp3", "a#.mp3", "a:b.mp3",
                    "caf\u{e9}.mp3", "\u{FF21}.mp3", "a\u{301}.mp3", "a\\b.mp3", "a\n.mp3", "tone.mp3\n",
                    "tone.mp3\r\n", "a\u{0}.mp3", "tone.mp3 https://evil.example"] {
            #expect(rejection(bad, .mediaPath) == .badCharacter, Comment(rawValue: bad.debugDescription))
        }
        for bad in ["/tone.mp3", "a//b.mp3", "tone.mp3/", "/"] {
            #expect(rejection(bad, .mediaPath) == .wrongShape, Comment(rawValue: bad))
        }
        for bad in [".mp3", "a/.mp3", "./tone.mp3", "a/../b.mp3", "..", ".hidden/tone.mp3"] {
            #expect(rejection(bad, .mediaPath) == .leadingDot, Comment(rawValue: bad))
        }
        // Formats outside the list are not media here, whatever their bytes are.
        for bad in ["tone", "mp3", "tone.", "tone.mp3.txt", "tone.wav", "tone.ogg", "clip.webm", "clip.mov",
                    "list.m3u8", "list.m3u", "clip.mpd", "subs.vtt", "clip.mp4", "tone.m4a", "dir.mp3/readme"] {
            #expect(rejection(bad, .mediaPath) == .badExtension, Comment(rawValue: bad))
        }
    }

    @Test func reservedPrefixesAreCaseInsensitive() {
        for reserved in ["com.vardek.weather", "Com.Vardek.x", "COM.VARDEK.X", "installation.abc", "Installation.x"] {
            #expect(Identifier.isReserved(widgetID: reserved), Comment(rawValue: reserved))
        }
        for free in ["app.vardek.iss", "com.vardekx", "com.example.widget", "my.installation.x"] {
            #expect(!Identifier.isReserved(widgetID: free), Comment(rawValue: free))
        }
    }
}
