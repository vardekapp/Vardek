import Foundation

public struct EdgeConfig: Codable, Equatable, Sendable {
    public struct Grid: Codable, Equatable, Sendable {
        public var columns: Int
        public var rows: Int
        public var gutterPx: Int
        public init(columns: Int, rows: Int, gutterPx: Int) {
            self.columns = columns; self.rows = rows; self.gutterPx = gutterPx
        }
    }

    public struct Slot: Codable, Equatable, Sendable {
        public var col: Int
        public var row: Int
        public var cols: Int
        public var rows: Int
        public init(col: Int, row: Int, cols: Int, rows: Int) {
            self.col = col; self.row = row; self.cols = cols; self.rows = rows
        }
    }

    public struct WidgetInstance: Codable, Equatable, Sendable {
        public var widgetId: String
        public var instanceId: String
        public var enabled: Bool
        public var slot: Slot
        public var settings: [String: JSONValue]
        public var page: Int

        public init(widgetId: String, instanceId: String, enabled: Bool, slot: Slot,
                    settings: [String: JSONValue], page: Int = 0) {
            self.widgetId = widgetId; self.instanceId = instanceId
            self.enabled = enabled; self.slot = slot; self.settings = settings
            self.page = page
        }

        enum CodingKeys: String, CodingKey {
            case widgetId, instanceId, enabled, slot, settings, page
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            widgetId = try c.decode(String.self, forKey: .widgetId)
            instanceId = try c.decode(String.self, forKey: .instanceId)
            enabled = try c.decode(Bool.self, forKey: .enabled)
            slot = try c.decode(Slot.self, forKey: .slot)
            settings = try c.decode([String: JSONValue].self, forKey: .settings)
            page = try c.decodeIfPresent(Int.self, forKey: .page) ?? 0
        }
    }

    public struct Daemon: Codable, Equatable, Sendable {
        public var port: Int
        public init(port: Int) { self.port = port }
    }

    public struct Carousel: Codable, Equatable, Sendable {
        public var intervalSec: Int
        public init(intervalSec: Int) { self.intervalSec = intervalSec }
    }

    public struct Background: Codable, Equatable, Sendable {
        public var color: String?
        public var image: String?
        public init(color: String? = nil, image: String? = nil) {
            self.color = color; self.image = image
        }
    }

    /// Owner-authored touch action (Phase 9). Command text lives ONLY here —
    /// widgets reference actions by id; the daemon resolves id → command.
    public struct ActionSpec: Codable, Equatable, Sendable {
        public var id: String
        public var label: String
        public var icon: String?
        public var type: String   // "open" | "shell" | "applescript"
        public var command: String
        public init(id: String, label: String, icon: String? = nil,
                    type: String, command: String) {
            self.id = id; self.label = label; self.icon = icon
            self.type = type; self.command = command
        }
    }

    public var version: Int
    public var display: String
    public var daemon: Daemon
    public var grid: Grid
    public var widgets: [WidgetInstance]
    /// Named layout snapshot (Phase 10). Activation copies widgets+carousel
    /// into the live set — the top-level keys stay the single source the
    /// runtime renders from.
    public struct Profile: Codable, Equatable, Sendable {
        public var name: String
        public var widgets: [WidgetInstance]
        public var carousel: Carousel
        public init(name: String, widgets: [WidgetInstance], carousel: Carousel) {
            self.name = name; self.widgets = widgets; self.carousel = carousel
        }
    }

    /// Auto-brightness schedule (Phase 12). Two levels applied at wall-clock
    /// boundaries; nil = feature off (panel brightness left alone).
    public struct Brightness: Codable, Equatable, Sendable {
        public var day: Int
        public var night: Int
        public var dayStart: String    // "HH:MM"
        public var nightStart: String  // "HH:MM"
        public init(day: Int, night: Int, dayStart: String, nightStart: String) {
            self.day = day; self.night = night
            self.dayStart = dayStart; self.nightStart = nightStart
        }
    }

    public var carousel: Carousel
    public var background: Background?
    public var actions: [ActionSpec]
    public var profiles: [Profile]
    public var activeProfile: String?
    public var brightness: Brightness?

    public init(version: Int, display: String, daemon: Daemon, grid: Grid,
                widgets: [WidgetInstance], carousel: Carousel = Carousel(intervalSec: 30),
                background: Background? = nil, actions: [ActionSpec] = [],
                profiles: [Profile] = [], activeProfile: String? = nil,
                brightness: Brightness? = nil) {
        self.version = version; self.display = display; self.daemon = daemon
        self.grid = grid; self.widgets = widgets; self.carousel = carousel
        self.background = background
        self.actions = actions
        self.profiles = profiles
        self.activeProfile = activeProfile
        self.brightness = brightness
    }

    enum CodingKeys: String, CodingKey {
        case version, display, daemon, grid, widgets, carousel, background, actions,
             profiles, activeProfile, brightness
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        display = try c.decode(String.self, forKey: .display)
        daemon = try c.decode(Daemon.self, forKey: .daemon)
        grid = try c.decode(Grid.self, forKey: .grid)
        widgets = try c.decode([WidgetInstance].self, forKey: .widgets)
        carousel = try c.decodeIfPresent(Carousel.self, forKey: .carousel) ?? Carousel(intervalSec: 30)
        background = try c.decodeIfPresent(Background.self, forKey: .background)
        actions = try c.decodeIfPresent([ActionSpec].self, forKey: .actions) ?? []
        profiles = try c.decodeIfPresent([Profile].self, forKey: .profiles) ?? []
        activeProfile = try c.decodeIfPresent(String.self, forKey: .activeProfile)
        brightness = try c.decodeIfPresent(Brightness.self, forKey: .brightness)
    }

    public static let `default` = EdgeConfig(
        version: 1,
        display: "auto",
        daemon: Daemon(port: 8137),
        grid: Grid(columns: 8, rows: 2, gutterPx: 8),
        widgets: [
            WidgetInstance(
                widgetId: "com.vardek.system-sensors",
                instanceId: "sensors-1",
                enabled: true,
                slot: Slot(col: 0, row: 0, cols: 3, rows: 2),
                settings: [:]
            )
        ],
        carousel: Carousel(intervalSec: 30)
    )

    /// Copy with every action's command text cleared. Command text is Admin-authored shell or
    /// AppleScript and only Admin reads it back, so non-Admin reads and live config frames use this form.
    public func redactingActionCommands() -> EdgeConfig {
        var copy = self
        copy.actions = actions.map { var action = $0; action.command = ""; return action }
        return copy
    }

    /// The payload of a `config` hub frame. A frame reaches every subscriber, so it is always redacted.
    public var broadcastPayload: String? {
        (try? JSONEncoder().encode(redactingActionCommands())).flatMap { String(data: $0, encoding: .utf8) }
    }
}
