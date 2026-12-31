import Foundation
import VardekIPC

/// The shell reads `display` straight from config.json because the daemon may not be up yet.
/// The file is untrusted input here too: a FIFO or an enormous file at that path must not hang
/// or exhaust the app at launch, so it goes through the same bounded reader the daemon uses.
public enum ConfigDisplay {
    /// nil when the file or the field is unreadable.
    public static func preference(configURL: URL) -> DisplayPreference? {
        struct MinimalConfig: Decodable { var display: String }
        guard let data = try? BoundedFile.read(configURL, maxBytes: BoundedFile.configLimit),
              let config = try? JSONDecoder().decode(MinimalConfig.self, from: data) else { return nil }
        return DisplayLocator.preference(fromConfigValue: config.display)
    }
}
