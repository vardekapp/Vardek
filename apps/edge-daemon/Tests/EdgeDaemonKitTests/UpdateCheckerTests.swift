import Foundation
import Testing
@testable import EdgeDaemonKit

struct UpdateCheckerTests {
    @Test func reportsUpToDateWhenNoNewerRelease() async {
        let checker = UpdateChecker(currentVersion: "1.0.14") {
            ("v1.0.14", "notes", "https://github.com/vardekapp/Vardek/releases/latest")
        }
        let result = await checker.check()
        #expect(!result.available)
        #expect(result.state == .upToDate)
        #expect(result.latestVersion == nil)
        #expect(result.notes == nil)
    }

    @Test func reportsAvailableWhenNewerReleaseFound() async {
        let checker = UpdateChecker(currentVersion: "1.0.14") {
            ("v1.1.0", "adds widgets", "https://github.com/vardekapp/Vardek/releases/tag/v1.1.0")
        }
        let result = await checker.check()
        #expect(result.available)
        #expect(result.latestVersion == "v1.1.0")
        #expect(result.notes == "adds widgets")
        #expect(result.releaseURL == "https://github.com/vardekapp/Vardek/releases/tag/v1.1.0")
    }

    @Test func oversizedResponseIsAFailedCheck() async {
        let big = Data(repeating: 0x20, count: 300_000)
        let checker = UpdateChecker(currentVersion: "1.0.14") { request in
            (big, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let result = await checker.check()
        #expect(result.state == .failed)
    }

    @Test func releaseNotesAreTruncated() async {
        let notes = String(repeating: "n", count: 20_000)
        let json = try! JSONSerialization.data(withJSONObject: ["tag_name": "v9.0.0", "body": notes,
            "html_url": "https://github.com/vardekapp/Vardek/releases/tag/v9.0.0"])
        let checker = UpdateChecker(currentVersion: "1.0.14") { request in
            (json, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let result = await checker.check()
        #expect(result.available)
        #expect((result.notes?.count ?? 0) <= UpdateChecker.maxNotesCharacters)
    }

    @Test func redirectsOnlyWithinTheGitHubAPIHost() {
        #expect(UpdateChecker.allowsRedirect(to: URL(string: "https://api.github.com/repos/vardekapp/Vardek/releases/latest")))
        #expect(!UpdateChecker.allowsRedirect(to: URL(string: "https://evil.example/")))
        #expect(!UpdateChecker.allowsRedirect(to: URL(string: "http://api.github.com/")))
        #expect(!UpdateChecker.allowsRedirect(to: nil))
    }

    @Test func failedFetchIsNotUpToDate() async {
        let checker = UpdateChecker(currentVersion: "1.0.14") { nil }
        let result = await checker.check()
        #expect(!result.available)
        #expect(result.latestVersion == nil)
        #expect(result.state == .failed)
        #expect(result.errorCode == "checkFailed")
    }

    @Test func neverReportsOlderVersionAsUpdate() async {
        let checker = UpdateChecker(currentVersion: "1.1.0") {
            ("v1.0.14", "old release", "https://github.com/vardekapp/Vardek/releases/latest")
        }
        let result = await checker.check()
        #expect(!result.available)
        #expect(result.state == .upToDate)
    }

    @Test func malformedVersionsAndUnsafeURLsFailClosed() async {
        for version in ["", "v", "1..2", ".1", "1.", "-1.0", "+1.0", "1.0-beta", String(repeating: "9", count: 30)] {
            let checker = UpdateChecker(currentVersion: "1.0.17") { (version, "notes", "https://github.com/vardekapp/Vardek/releases/latest") }
            #expect(await checker.check().state == .failed)
        }
        for url in ["https://evil.example/release", "javascript:alert(1)", "https://github.com.evil.example/vardekapp/Vardek/releases/latest",
                    "https://user@github.com/vardekapp/Vardek/releases/latest", "https://github.com/vardekapp/Vardek/releases/latest?next=evil",
                    "https://github.com/vardekapp/Vardek/releases/latest\n"] {
            let checker = UpdateChecker(currentVersion: "1.0.17") { ("2.0.0", "notes", url) }
            let result = await checker.check()
            #expect(result.state == .failed)
            #expect(result.releaseURL == nil)
            #expect(result.notes == nil)
        }
        let invalidCurrent = UpdateChecker(currentVersion: "invalid") { ("2.0.0", "", "https://github.com/vardekapp/Vardek/releases/latest") }
        #expect(await invalidCurrent.check().state == .failed)
    }

    @Test func httpFailuresAndTimeoutDoNotReportSuccess() async {
        for status in [403, 429, 500] {
            let checker = UpdateChecker(currentVersion: "1.0.17", fetchHTTP: { request in
                #expect(request.timeoutInterval == 10)
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
            #expect(await checker.check().state == .failed)
        }
        let timeout = UpdateChecker(currentVersion: "1.0.17", fetchHTTP: { _ in throw URLError(.timedOut) })
        #expect(await timeout.check().state == .failed)
    }

    @Test func httpJSONAndEncodedCompatibilityContract() async throws {
        for body in ["not JSON", "{}", #"{"tag_name":17,"html_url":"https://github.com/vardekapp/Vardek/releases/latest"}"#] {
            let checker = UpdateChecker(currentVersion: "1.0.17", fetchHTTP: { request in
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
            #expect(await checker.check().state == .failed)
        }
        let checker = UpdateChecker(currentVersion: "1.0.17", fetchHTTP: { request in
            (Data(#"{"tag_name":"v1.0.18","body":"<script>untrusted notes</script>","html_url":"https://github.com/vardekapp/Vardek/releases/tag/v1.0.18"}"#.utf8),
             HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let result = await checker.check()
        #expect(result.state == .updateAvailable)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
        #expect(json["state"] as? String == "updateAvailable")
        #expect(json["available"] as? Bool == true)
        #expect(json["errorCode"] == nil)
    }

    @Test func versionComparison() {
        #expect(UpdateChecker.isNewer("v1.0.15", than: "1.0.14"))
        #expect(UpdateChecker.isNewer("1.1.0", than: "1.0.14"))
        #expect(UpdateChecker.isNewer("2.0.0", than: "1.9.9"))
        #expect(!UpdateChecker.isNewer("1.0.14", than: "1.0.14"))
        #expect(!UpdateChecker.isNewer("1.0.13", than: "1.0.14"))
        #expect(!UpdateChecker.isNewer("not-a-version", than: "1.0.14"))
        #expect(!UpdateChecker.isNewer("1.0.14", than: "also-not-a-version"))
    }
}
