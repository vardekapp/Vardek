import Testing
@testable import EdgeShellKit

struct ShellArgumentsTests {
    @Test func defaults() {
        let args = ShellArguments.parse(["edge-shell"])
        #expect(args.displayPreference == nil)
        #expect(!args.listDisplays)
    }

    @Test func displayEdge() {
        #expect(ShellArguments.parse(["x", "--display", "edge"]).displayPreference == .edgeOnly)
    }

    @Test func displayAuto() {
        #expect(ShellArguments.parse(["x", "--display", "auto"]).displayPreference == .auto)
    }

    @Test func displayNumericIndex() {
        #expect(ShellArguments.parse(["x", "--display", "1"]).displayPreference == .index(1))
    }

    @Test func listDisplaysFlag() {
        #expect(ShellArguments.parse(["x", "--list-displays"]).listDisplays)
    }

    @Test func trailingOptionWithoutValueKeepsDefaults() {
        #expect(ShellArguments.parse(["x", "--display"]).displayPreference == nil)
    }

    @Test func removedDashboardOverrideIsIgnored() {
        #expect(ShellArguments.parse(["x", "--dashboard", "/tmp/page.html"]) == ShellArguments.parse(["x", "/tmp/page.html"]))
    }

    @Test func displayPreferenceNilWhenFlagAbsent() {
        #expect(ShellArguments.parse(["edge-shell"]).displayPreference == nil)
    }

    @Test func windowedFlag() {
        #expect(ShellArguments.parse(["x", "--windowed"]).windowed)
        #expect(!ShellArguments.parse(["x"]).windowed)
    }

    @Test func windowedCombinedWithDisplay() {
        let args = ShellArguments.parse(["x", "--display", "0", "--windowed"])
        #expect(args.windowed)
        #expect(args.displayPreference == .index(0))
    }

    @Test func displayPreferenceSetWhenFlagPresent() {
        #expect(ShellArguments.parse(["edge-shell", "--display", "auto"]).displayPreference == .auto)
        #expect(ShellArguments.parse(["edge-shell", "--display", "1"]).displayPreference == .index(1))
    }
}
