import Foundation

/// Stores API keys in ~/Library/Application Support/HeyUC/keys.json, readable only by your user (chmod 600).
/// (The macOS Keychain re-prompts and blocks launch after every rebuild of an ad-hoc-signed app,
/// so a private file is the practical choice for a self-built app.)
enum Keychain {
    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HeyUC", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("keys.json")
    }

    private static func load() -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return dict
    }

    static func get(_ account: String) -> String { load()[account] ?? "" }

    static func set(_ value: String, for account: String) {
        var dict = load()
        dict[account] = value.isEmpty ? nil : value
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
