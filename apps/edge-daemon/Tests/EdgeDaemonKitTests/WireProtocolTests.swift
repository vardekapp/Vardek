import Foundation
import Testing
@testable import EdgeDaemonKit

struct WireProtocolTests {
    @Test func parsesSubscribe() {
        let message = ClientMessage.parse(#"{"type":"subscribe","channels":["sensors","config"]}"#)
        #expect(message == .subscribe(["sensors", "config"]))
    }

    @Test func parsesUnsubscribe() {
        let message = ClientMessage.parse(#"{"type":"unsubscribe","channels":["sensors"]}"#)
        #expect(message == .unsubscribe(["sensors"]))
    }

    @Test func commandIsNotAClientMessage() {
        #expect(ClientMessage.parse(#"{"type":"command","channel":"media","action":"playPause"}"#) == nil)
    }

    @Test func rejectsGarbage() {
        #expect(ClientMessage.parse("nope") == nil)
        #expect(ClientMessage.parse(#"{"type":"dance"}"#) == nil)
        #expect(ClientMessage.parse(#"{"type":"subscribe"}"#) == nil)
    }

    @Test func helloFrameShape() throws {
        let text = WireFrames.hello(channels: ["sensors", "config"], arch: "arm64")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(object["type"] as? String == "hello")
        #expect(object["protocolVersion"] as? Int == 1)
        #expect(object["channels"] as? [String] == ["sensors", "config"])
        #expect(object["arch"] as? String == "arm64")
    }

    @Test func dataFrameEmbedsPayloadVerbatim() throws {
        let text = WireFrames.data(channel: "sensors", payloadJSON: #"{"cpu":{"loadPercent":5}}"#, ts: 123)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(object["type"] as? String == "data")
        #expect(object["channel"] as? String == "sensors")
        #expect(object["ts"] as? Int == 123)
        let payload = try #require(object["payload"] as? [String: Any])
        #expect((payload["cpu"] as? [String: Any])?["loadPercent"] as? Int == 5)
    }

    @Test func errorFrameShape() throws {
        let text = WireFrames.error(code: "unknown-channel", message: "no channel 'foo'")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(object["type"] as? String == "error")
        #expect(object["code"] as? String == "unknown-channel")
    }
}
