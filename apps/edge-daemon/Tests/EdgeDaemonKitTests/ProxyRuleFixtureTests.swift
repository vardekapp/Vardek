import Foundation
import Testing
@testable import EdgeDaemonKit

/// Runs the proxy-permission cases shared with the vardek-widgets validator
/// (Tests/Fixtures/widget-rules.json), so the Swift rule and the JS port cannot drift apart silently.
struct ProxyRuleFixtureTests {
    @Test func proxyPermissionCasesMatchTheSharedFixture() throws {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }   // repo root
        url.appendPathComponent("Tests/Fixtures/widget-rules.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let root = try #require(object as? [String: Any])
        let cases = try #require(root["proxy"] as? [[String: Any]])
        #expect(!cases.isEmpty)
        for entry in cases {
            let value = try #require(entry["value"] as? String)
            let expected = try #require(entry["valid"] as? Bool)
            #expect((ProxyPermission(value) != nil) == expected, Comment(rawValue: value))
        }
    }
}
