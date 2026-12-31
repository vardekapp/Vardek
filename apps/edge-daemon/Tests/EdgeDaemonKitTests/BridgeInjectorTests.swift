import Testing
@testable import EdgeDaemonKit

struct BridgeInjectorTests {
    @Test func injectsAfterHeadTag() {
        let html = "<!doctype html><html><head><title>W</title></head><body></body></html>"
        let out = BridgeInjector.inject(into: html)
        #expect(out.contains("<head><script src=\"/vardek.js\"></script><title>W</title>"))
    }

    @Test func injectsAfterHeadTagWithAttributes() {
        let html = "<HTML><HEAD lang=\"en\"><title>W</title></HEAD></HTML>"
        let out = BridgeInjector.inject(into: html)
        #expect(out.contains("<HEAD lang=\"en\"><script src=\"/vardek.js\"></script><title>W</title>"))
    }

    @Test func prependsWhenNoHead() {
        let html = "<p>bare widget</p>"
        let out = BridgeInjector.inject(into: html)
        #expect(out.hasPrefix("<script src=\"/vardek.js\"></script>"))
        #expect(out.hasSuffix("<p>bare widget</p>"))
    }

    @Test func doesNotMatchHeader() {
        let html = "<body><header>x</header></body>"
        let out = BridgeInjector.inject(into: html)
        #expect(out.hasPrefix("<script src=\"/vardek.js\"></script>"))
    }

    @Test func injectsExtraScriptsAfterBridgeInHead() {
        let html = "<!doctype html><html><head><title>W</title></head><body></body></html>"
        let out = BridgeInjector.inject(
            into: html,
            extraScripts: [BridgeInjector.icueScriptTag])
        #expect(out.contains(
            "<head><script src=\"/vardek.js\"></script><script src=\"/sdk/icue-shim.js\"></script><title>W</title>"))
    }

    @Test func noExtraScriptsPreservesOriginalBehavior() {
        let html = "<!doctype html><html><head></head><body></body></html>"
        let withExtra = BridgeInjector.inject(into: html, extraScripts: [])
        let withoutExtra = BridgeInjector.inject(into: html)
        #expect(withExtra == withoutExtra)
    }
}
