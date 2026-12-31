import Foundation
import Testing
@testable import VardekIPC

/// Runs the cases shared with the vardek-widgets validator (Tests/Fixtures/widget-rules.json), so
/// the Swift rule and the JS port cannot drift apart silently.
@Suite struct WidgetRulesFixtureTests {
    private func fixture() throws -> [String: Any] {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()   // VardekIPCTests
        url.deleteLastPathComponent()   // Tests
        url.appendPathComponent("Fixtures/widget-rules.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try #require(object as? [String: Any])
    }

    @Test func identifierCasesMatchTheSharedFixture() throws {
        let cases = try #require(fixture()["identifier"] as? [[String: Any]])
        #expect(!cases.isEmpty)
        for entry in cases {
            let kind: Identifier.Kind
            switch entry["kind"] as? String {
            case "widgetID": kind = .widgetID
            case "secretKey": kind = .secretKey
            default: Issue.record("unknown kind in fixture: \(entry)"); continue
            }
            let value: String
            if let repeated = entry["repeat"] as? String, let count = entry["count"] as? Int {
                value = String(repeating: repeated, count: count)
            } else {
                value = try #require(entry["value"] as? String)
            }
            let expected = try #require(entry["valid"] as? Bool)
            #expect(Identifier.isValid(value, as: kind) == expected,
                    Comment(rawValue: "\(entry["kind"] ?? "?") \(value.debugDescription)"))
        }
    }

    @Test func reservedPrefixCasesMatchTheSharedFixture() throws {
        let cases = try #require(fixture()["reserved"] as? [[String: Any]])
        #expect(!cases.isEmpty)
        for entry in cases {
            let value = try #require(entry["value"] as? String)
            let expected = try #require(entry["reserved"] as? Bool)
            #expect(Identifier.isReserved(widgetID: value) == expected, Comment(rawValue: value))
        }
    }
}
