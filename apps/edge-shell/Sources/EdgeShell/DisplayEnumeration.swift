import AppKit
import EdgeShellKit

enum DisplayEnumeration {
    private static func displayID(of screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func current() -> [DisplayDescriptor] {
        NSScreen.screens.compactMap { screen in
            guard let id = displayID(of: screen),
                  let mode = CGDisplayCopyDisplayMode(CGDirectDisplayID(id)) else { return nil }
            return DisplayDescriptor(
                id: id,
                pixelWidth: mode.pixelWidth,
                pixelHeight: mode.pixelHeight,
                name: screen.localizedName
            )
        }
    }

    static func screen(for id: UInt32) -> NSScreen? {
        NSScreen.screens.first { displayID(of: $0) == id }
    }
}
