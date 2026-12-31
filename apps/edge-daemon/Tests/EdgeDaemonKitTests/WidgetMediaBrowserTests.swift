import Foundation
import WebKit
import Testing
@testable import EdgeDaemonKit
@testable import EdgeShellKit

/// `frames` silent MPEG-1 Layer III frames (mono, 128 kbit/s, 44.1 kHz, 26 ms each): a real
/// header followed by zeroed side info and data. Generated here so no test depends on a tool
/// or a binary fixture.
func silentMP3(frames: Int) -> Data {
    var data = Data(capacity: frames * 417)
    for _ in 0..<frames { data.append(contentsOf: [0xFF, 0xFB, 0x90, 0xC4]); data.append(Data(count: 413)) }
    return data
}

/// Widget media in real WebKit, through the real scheme handler, session and daemon.
extension WidgetBrowserSecurityTests {
    /// Asks the widget to play `src` and returns what happened: `playing`, the media `error`
    /// code, the `rejected` name from `play()`, and the CSP `violations` seen.
    ///
    /// The request is posted from `evaluateJavaScript`, which hands the frame a user gesture.
    /// Use it for cases that are allowed to play; a "needs a tap" check must run from the
    /// widget's own load-time script instead.
    func playInWidget(_ view: WKWebView, id: String, src: String, tag: String = "audio") async throws -> [String: Any] {
        _ = try await view.evaluateJavaScript(
            "document.getElementById('widget').contentWindow.postMessage({media:{id:'\(id)',src:'\(src)',tag:'\(tag)'}}, '*')")
        try await waitFor(view, "!!(window.media && window.media['\(id)'] && (window.media['\(id)'].playing || window.media['\(id)'].error || window.media['\(id)'].rejected))")
        return try #require(try await view.evaluateJavaScript("window.media['\(id)']") as? [String: Any])
    }

    /// A widget must not make sound on an unattended panel. The attempts run from the widget's
    /// own script as it loads, so no test call has handed the frame a gesture. The muted video
    /// is what tells the `.all` policy from `.audio`, which would let it start.
    @Test func nothingPlaysBeforeATap() async throws {
        let attempt = """
        const early = document.createElement('audio'); early.src = './tone.mp3';
        early.play().then(() => parent.postMessage({loadMedia:{play:'played'}}, '*'),
                          err => parent.postMessage({loadMedia:{play:err.name}}, '*'));
        const silent = document.createElement('video'); silent.muted = true; silent.src = './tone.mp3';
        silent.play().then(() => parent.postMessage({loadMedia:{muted:'played'}}, '*'),
                           err => parent.postMessage({loadMedia:{muted:err.name}}, '*'));
        const context = new AudioContext(); context.resume();
        setTimeout(() => parent.postMessage({loadMedia:{context:context.state}}, '*'), 500);
        """
        try await withBrowser(extraFiles: ["test/tone.mp3": silentMP3(frames: 80)], widgetLoadScript: attempt) { b in
            _ = try await loadProbe(b.view, b.base)
            try await waitFor(b.view, "!!(window.loadMedia && window.loadMedia.play && window.loadMedia.muted && window.loadMedia.context)")
            let result = try #require(try await b.view.evaluateJavaScript("window.loadMedia") as? [String: String])
            #expect(result["play"] == "NotAllowedError")
            #expect(result["muted"] == "NotAllowedError")
            #expect(result["context"] != "running")
        }
    }

    /// Speech synthesis makes sound and WebKit asks for no gesture, whatever the playback
    /// policy says. A widget must not be able to speak from an untouched tile, so the API is
    /// not there at all.
    @Test func aWidgetCannotSpeak() async throws {
        let attempt = """
        if(window.speechSynthesis && window.SpeechSynthesisUtterance) {
          const said = new SpeechSynthesisUtterance('a'); said.volume = 0;
          said.onstart = () => parent.postMessage({loadMedia:{speech:'started'}}, '*');
          said.onerror = e => parent.postMessage({loadMedia:{speech:'error ' + e.error}}, '*');
          speechSynthesis.speak(said);
          setTimeout(() => parent.postMessage({loadMedia:{speech:'silent'}}, '*'), 3000);
        } else parent.postMessage({loadMedia:{speech:'unavailable'}}, '*');
        """
        try await withBrowser(widgetLoadScript: attempt) { b in
            _ = try await loadProbe(b.view, b.base)
            try await waitFor(b.view, "!!(window.loadMedia && window.loadMedia.speech)")
            let outcome = try await b.view.evaluateJavaScript("window.loadMedia.speech") as? String
            #expect(outcome == "unavailable")
        }
    }

    /// These media APIs are not in a widget at all: speech in and out,
    /// media fed from script (Managed Media Source, WebCodecs), and the two that put a widget's
    /// media outside its tile (Picture in Picture, the system Now Playing controls).
    @Test func aWidgetHasNoMediaAPIOutsideThePolicy() async throws {
        let look = """
        parent.postMessage({loadMedia:{apis:[
          ['speechSynthesis', typeof window.speechSynthesis], ['SpeechSynthesisUtterance', typeof window.SpeechSynthesisUtterance],
          ['webkitSpeechRecognition', typeof window.webkitSpeechRecognition],
          ['ManagedMediaSource', typeof window.ManagedMediaSource],
          ['VideoDecoder', typeof window.VideoDecoder], ['AudioDecoder', typeof window.AudioDecoder],
          ['mediaSession', typeof navigator.mediaSession],
          ['requestPictureInPicture', typeof HTMLVideoElement.prototype.requestPictureInPicture],
        ].filter(api => api[1] !== 'undefined').map(api => api[0]).join(' ') || 'none'}}, '*');
        """
        try await withBrowser(widgetLoadScript: look) { b in
            _ = try await loadProbe(b.view, b.base)
            try await waitFor(b.view, "!!(window.loadMedia && window.loadMedia.apis)")
            let present = try await b.view.evaluateJavaScript("window.loadMedia.apis") as? String
            #expect(present == "none")
        }
    }

    /// On the WebKit this suite runs on, every switch is found and reads back as off.
    @Test func everyRemovedWebFeatureIsOff() {
        #expect(SecureWebHost.removeWebFeatures(from: WKPreferences()) == [])
    }

    /// A pager tap or a page swipe is a gesture on the dashboard, not on a widget. WebKit hands
    /// a gesture on to a `postMessage` made inside its handler, and the runtime tells widgets
    /// about the page change from inside that handler, so without the runtime's queue a widget
    /// could start sound when the owner changes page without touching its tile.
    ///
    /// This runs the shipped dashboard runtime. The widget tries to play on every
    /// page-visibility message and reports the outcome as a request the daemon logs.
    @Test func aPageChangeDoesNotHandWidgetsAGesture() async throws {
        let attempt = """
        addEventListener('message', e => {
          if(!e.data || e.data.name !== 'pageVisibility') return;
          const probe = document.createElement('audio'); probe.src = './tone.mp3';
          const marker = './marker-' + (e.data.data.visible ? 'shown-' : 'hidden-');
          probe.play().then(() => fetch(marker + 'played').catch(() => {}),
                            err => fetch(marker + err.name).catch(() => {}));
        });
        """
        let files = ["test/tone.mp3": silentMP3(frames: 80), "other/index.html": Data("<html><head></head><body>other</body></html>".utf8)]
        try await withBrowser(realDashboard: true, extraFiles: files, widgetLoadScript: attempt) { b in
            func markers() -> [String] { b.requests.scripts.filter { $0.contains("/marker-") } }
            func waitForMarker(_ kind: String) async throws {
                for _ in 0..<50 where !markers().contains(where: { $0.contains("/marker-\(kind)-") }) { try await Task.sleep(nanoseconds: 100_000_000) }
                try #require(markers().contains { $0.contains("/marker-\(kind)-") }, Comment(rawValue: "\(b.requests.scripts)"))
            }
            b.view.load(URLRequest(url: b.base))
            // The widget is told it is shown, with no gesture anywhere: refused.
            try await waitForMarker("shown")
            // evaluateJavaScript runs with a user gesture, like a real tap on the pager. The
            // page change tells this widget it is now hidden, from inside that gesture.
            _ = try await b.view.evaluateJavaScript("document.getElementById('pager').click()")
            try await waitForMarker("hidden")
            #expect(markers().allSatisfy { $0.contains("-NotAllowedError ") }, Comment(rawValue: "\(markers())"))
        }
    }

    @Test func theWebViewRequiresAGestureAndKeepsMediaInTheTile() {
        let configuration = WKWebViewConfiguration()
        SecureWebHost(trustedURL: URL(string: "vardek-app://local/")!).configure(configuration: configuration)
        #expect(configuration.mediaTypesRequiringUserActionForPlayback == .all)
        #expect(configuration.allowsAirPlayForMediaPlayback == false)
        // Pins WebKit's default: this one only fails if someone turns fullscreen on.
        #expect(configuration.preferences.isElementFullscreenEnabled == false)
    }

    /// Everything that is not one of the installation's own verified sounds is refused by the
    /// policy itself: a `media-src` violation, no playback, and no request at all, to the
    /// daemon or to the network.
    @Test func everyOtherMediaSourceIsRefusedBeforeAnyRequest() async throws {
        let sound = silentMP3(frames: 80)
        try await withBrowser(extraFiles: [
            "test/tone.mp3": sound, "other/tone.mp3": sound,
            "test/fake.mp3": Data("#EXTM3U\n#EXTINF:1,\nPLACEHOLDER\n".utf8),
            "test/list.m3u8": Data("#EXTM3U\n#EXTINF:1,\nPLACEHOLDER\n".utf8),
            "test/clip.webm": Data([0x1A, 0x45, 0xDF, 0xA3]),
            "test/renamed.txt": sound,
        ]) { b in
            _ = try await loadProbe(b.view, b.base)
            let otherID = try #require(try await b.view.evaluateJavaScript(
                "window.catalog.widgets.find(w => w.id === 'other').installationID") as? String)
            let refused: [(name: String, src: String, path: String?)] = [
                ("another widget's sound", "vardek-widget://local/widgets/other/\(otherID)/tone.mp3", "/widgets/other/"),
                ("an unversioned path to its own sound", "vardek-widget://local/widgets/test/tone.mp3", "/widgets/test/tone.mp3"),
                ("a playlist under an mp3 name", "./fake.mp3", "/fake.mp3"),
                ("a playlist", "./list.m3u8", "/list.m3u8"),
                ("another container", "./clip.webm", "/clip.webm"),
                ("a sound under another name", "./renamed.txt", "/renamed.txt"),
                ("a data: URL", "data:audio/mpeg;base64,//uQxAAAAAAAAAAAAAAAAAAAAAAA", nil),
                ("a blob: URL", "blob:", nil),
                ("the network", b.capture.absoluteString, nil),
                ("a declared-looking host", "https://media.example/tone.mp3", nil),
            ]
            for (index, attempt) in refused.enumerated() {
                let id = "refused\(index)"
                _ = try await b.view.evaluateJavaScript(
                    "document.getElementById('widget').contentWindow.postMessage({media:{id:'\(id)',src:'\(attempt.src)'}}, '*')")
                // A source that plays ends the wait too, so a leak fails below on its own name.
                try await waitFor(b.view, "!!(window.media && window.media['\(id)'] && (window.media['\(id)'].playing || (window.media['\(id)'].violations.length && (window.media['\(id)'].error || window.media['\(id)'].rejected))))")
                let result = try #require(try await b.view.evaluateJavaScript("window.media['\(id)']") as? [String: Any])
                #expect(result["violations"] as? [String] == ["media-src"], Comment(rawValue: "\(attempt.name): \(result)"))
                #expect(result["playing"] as? Bool == false, Comment(rawValue: attempt.name))
                if let path = attempt.path {
                    #expect(!b.requests.scripts.contains { $0.contains(path) }, Comment(rawValue: "\(attempt.name): \(b.requests.scripts)"))
                }
            }
            #expect(!b.log.scripts.contains("capture"))
        }
    }

    /// A widget can write any `Range` on a request for its own file. The daemon only ever sees
    /// the one form the shell rebuilds; anything else arrives as no range at all.
    @Test func aHostileRangeNeverReachesTheDaemon() async throws {
        try await withBrowser(extraFiles: ["test/tone.mp3": silentMP3(frames: 4)]) { b in
            _ = try await loadProbe(b.view, b.base)
            for (index, range) in ["bytes=0-1,5-6", "bytes=-5", "bytes=0-", "items=0-1", "bytes=007-0010"].enumerated() {
                _ = try await b.view.evaluateJavaScript("window.rangeFetched = false; document.getElementById('widget').contentWindow.postMessage({rangeFetch:{src:'./tone.mp3?\(index)',range:'\(range)'}}, '*')")
                try await waitFor(b.view, "window.rangeFetched === true")
            }
            let seen = b.requests.scripts.filter { $0.contains("/tone.mp3 ") }.map { $0.split(separator: " ").dropFirst().joined(separator: " ") }
            #expect(seen == ["- 200", "- 200", "- 200", "- 200", "bytes=7-10 206"])
        }
    }

    /// A file just under the 10 MiB limit still plays, so WebKit's own eight-digit offsets go
    /// through `ByteRange`, and it still asks only in the closed form: an answer that is not a
    /// 206 here would mean it sent a range `ByteRange` refuses.
    @Test func aSoundNearTheSizeLimitPlays() async throws {
        try await withBrowser(extraFiles: ["test/long.mp3": silentMP3(frames: 25_100)]) { b in
            _ = try await loadProbe(b.view, b.base)
            let result = try await playInWidget(b.view, id: "long", src: "./long.mp3")
            #expect(result["playing"] as? Bool == true, Comment(rawValue: "\(result)"))
            let answers = b.requests.scripts.filter { $0.contains("/long.mp3 ") }
            #expect(!answers.isEmpty)
            #expect(answers.allSatisfy { $0.hasSuffix(" 206") }, Comment(rawValue: "\(answers)"))
        }
    }

    @Test func aSoundInTheWidgetsOwnInstallationPlays() async throws {
        try await withBrowser(extraFiles: ["test/tone.mp3": silentMP3(frames: 80)]) { b in
            _ = try await loadProbe(b.view, b.base)
            let result = try await playInWidget(b.view, id: "own", src: "./tone.mp3")
            #expect(result["playing"] as? Bool == true, Comment(rawValue: "\(result)"))
            // Every request was a closed range, answered with that range.
            let answers = b.requests.scripts.filter { $0.contains("/tone.mp3 ") }
            #expect(!answers.isEmpty)
            #expect(answers.allSatisfy { $0.hasSuffix(" 206") }, Comment(rawValue: "\(answers)"))
        }
    }
}
