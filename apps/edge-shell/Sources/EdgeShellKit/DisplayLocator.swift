public struct DisplayDescriptor: Equatable {
    public let id: UInt32
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let name: String

    public init(id: UInt32, pixelWidth: Int, pixelHeight: Int, name: String) {
        self.id = id
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.name = name
    }
}

public enum DisplayPreference: Equatable {
    case auto            // Edge if present, else the first display (dev fallback)
    case edgeOnly        // Edge or nothing
    case index(Int)      // n-th enumerated display (dev flag)
    case displayID(UInt32)   // explicit CGDirectDisplayID from config.json
}

public enum DisplayLocator {
    public static let edgePixelWidth = 2560
    public static let edgePixelHeight = 720

    public static func findEdgeDisplay(in displays: [DisplayDescriptor]) -> DisplayDescriptor? {
        displays.first {
            ($0.pixelWidth == edgePixelWidth && $0.pixelHeight == edgePixelHeight) ||
            ($0.pixelWidth == edgePixelHeight && $0.pixelHeight == edgePixelWidth)
        }
    }

    public static func selectTarget(in displays: [DisplayDescriptor], preference: DisplayPreference) -> DisplayDescriptor? {
        switch preference {
        case .auto:
            return findEdgeDisplay(in: displays) ?? displays.first
        case .edgeOnly:
            return findEdgeDisplay(in: displays)
        case .index(let i):
            return displays.indices.contains(i) ? displays[i] : nil
        case .displayID(let id):
            // macOS can renumber displays across a restart or reconnect, so a stale ID falls back to the Edge.
            // ponytail: matched by ID only; if macOS hands the saved ID to another display, that display
            // is used. Upgrade: save the display's name or serial with the ID and match on it (issue #5).
            return displays.first { $0.id == id } ?? findEdgeDisplay(in: displays)
        }
    }

    /// `display` value in config.json → preference. Unknown values degrade to auto.
    public static func preference(fromConfigValue value: String) -> DisplayPreference {
        switch value {
        case "auto": return .auto
        case "edge": return .edgeOnly
        default: return UInt32(value).map(DisplayPreference.displayID) ?? .auto
        }
    }
}
