import Testing
@testable import EdgeShellKit

struct DisplayLocatorTests {
    private let builtIn = DisplayDescriptor(id: 1, pixelWidth: 3456, pixelHeight: 2234, name: "Built-in Retina Display")
    private let edge = DisplayDescriptor(id: 2, pixelWidth: 2560, pixelHeight: 720, name: "LS14201")
    private let ultrawide = DisplayDescriptor(id: 3, pixelWidth: 2560, pixelHeight: 1440, name: "DELL U2515H")
    private let rotatedEdge = DisplayDescriptor(id: 4, pixelWidth: 720, pixelHeight: 2560, name: "LS14201")

    @Test func findsEdgeByExactPixelResolution() {
        #expect(DisplayLocator.findEdgeDisplay(in: [builtIn, ultrawide, edge]) == edge)
    }

    @Test func doesNotMatchOtherResolutions() {
        #expect(DisplayLocator.findEdgeDisplay(in: [builtIn, ultrawide]) == nil)
    }

    @Test func autoPrefersEdge() {
        #expect(DisplayLocator.selectTarget(in: [builtIn, edge], preference: .auto) == edge)
    }

    @Test func autoFallsBackToFirstDisplay() {
        #expect(DisplayLocator.selectTarget(in: [builtIn, ultrawide], preference: .auto) == builtIn)
    }

    @Test func edgeOnlyReturnsNilWithoutEdge() {
        #expect(DisplayLocator.selectTarget(in: [builtIn], preference: .edgeOnly) == nil)
    }

    @Test func indexSelectsByPosition() {
        #expect(DisplayLocator.selectTarget(in: [builtIn, ultrawide], preference: .index(1)) == ultrawide)
    }

    @Test func outOfRangeIndexReturnsNil() {
        #expect(DisplayLocator.selectTarget(in: [builtIn], preference: .index(5)) == nil)
    }

    @Test func emptyDisplayListReturnsNil() {
        #expect(DisplayLocator.selectTarget(in: [], preference: .auto) == nil)
    }

    @Test func edgeOnlyReturnsEdgeWhenPresent() {
        #expect(DisplayLocator.selectTarget(in: [builtIn, edge], preference: .edgeOnly) == edge)
    }

    @Test func findsEdgeWhenRotatedToPortrait() {
        #expect(DisplayLocator.findEdgeDisplay(in: [builtIn, ultrawide, rotatedEdge]) == rotatedEdge)
    }

    @Test func autoPrefersRotatedEdgeOverOtherDisplays() {
        #expect(DisplayLocator.selectTarget(in: [builtIn, rotatedEdge], preference: .auto) == rotatedEdge)
    }

    @Test func selectsByDisplayID() {
        let displays = [
            DisplayDescriptor(id: 10, pixelWidth: 2560, pixelHeight: 1080, name: "LG"),
            DisplayDescriptor(id: 42, pixelWidth: 2560, pixelHeight: 720, name: "Edge"),
        ]
        #expect(DisplayLocator.selectTarget(in: displays, preference: .displayID(42))?.id == 42)
    }

    // macOS renumbers displays across restarts; a stale saved ID falls back to the Edge.
    @Test func staleDisplayIDFallsBackToEdge() {
        let displays = [
            DisplayDescriptor(id: 4, pixelWidth: 5120, pixelHeight: 2880, name: "Studio Display"),
            DisplayDescriptor(id: 3, pixelWidth: 2560, pixelHeight: 720, name: "Edge"),
        ]
        #expect(DisplayLocator.selectTarget(in: displays, preference: .displayID(1))?.id == 3)
        #expect(DisplayLocator.selectTarget(in: [displays[0]], preference: .displayID(1)) == nil)
    }

    @Test func configValueParsing() {
        #expect(DisplayLocator.preference(fromConfigValue: "auto") == .auto)
        #expect(DisplayLocator.preference(fromConfigValue: "edge") == .edgeOnly)
        #expect(DisplayLocator.preference(fromConfigValue: "42") == .displayID(42))
        #expect(DisplayLocator.preference(fromConfigValue: "wat") == .auto)
    }
}
