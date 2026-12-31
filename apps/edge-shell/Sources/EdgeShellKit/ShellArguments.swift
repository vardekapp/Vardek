public struct ShellArguments: Equatable {
    public var displayPreference: DisplayPreference? = nil
    public var listDisplays: Bool = false
    public var windowed: Bool = false
    public var development: Bool = false

    public static func parse(_ arguments: [String]) -> ShellArguments {
        var result = ShellArguments()
        var i = 1
        while i < arguments.count {
            switch arguments[i] {
            case "--development":
                #if DEBUG
                result.development = true
                #endif
            case "--list-displays":
                result.listDisplays = true
            case "--windowed":
                result.windowed = true
            case "--display":
                i += 1
                guard i < arguments.count else { return result }
                switch arguments[i] {
                case "auto": result.displayPreference = .auto
                case "edge": result.displayPreference = .edgeOnly
                default:
                    if let index = Int(arguments[i]) { result.displayPreference = .index(index) }
                }
            default:
                break
            }
            i += 1
        }
        return result
    }
}
