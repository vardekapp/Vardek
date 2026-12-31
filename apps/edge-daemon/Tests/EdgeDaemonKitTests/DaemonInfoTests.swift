import Foundation
import Testing
@testable import EdgeDaemonKit

struct DaemonInfoTests {
    @Test func statusJSONHasRequiredKeys() throws {
        let started = Date(timeIntervalSince1970: 1_000)
        let now = Date(timeIntervalSince1970: 1_042)
        let data = DaemonInfo.statusJSON(startedAt: started, now: now)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["version"] as? String == "1.0.0")
        #expect(object["protocolVersion"] as? Int == 1)
        #expect((object["arch"] as? String)?.isEmpty == false)
        #expect(object["backend"] as? String == "appleSilicon" || object["backend"] as? String == "intel")
        #expect(object["uptimeSec"] as? Int == 42)
    }
}
