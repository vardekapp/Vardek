import AppKit
import EdgeShellKit

let shellArguments = ShellArguments.parse(CommandLine.arguments)

if shellArguments.listDisplays {
    let displays = DisplayEnumeration.current()
    if displays.isEmpty {
        print("no displays found")
    }
    for (index, display) in displays.enumerated() {
        let edgeMark = DisplayLocator.findEdgeDisplay(in: [display]) != nil ? "  ← Xeneon Edge" : ""
        print("[\(index)] id=\(display.id)  \(display.pixelWidth)x\(display.pixelHeight)  \(display.name)\(edgeMark)")
    }
    exit(0)
}

// AppKit's process entry runs on the main thread; keep native host state there.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate(arguments: shellArguments)
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
