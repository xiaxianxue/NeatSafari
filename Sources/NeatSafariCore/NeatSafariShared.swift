import Foundation

/// Shared locations between the app and the sandboxed Safari extension.
/// The app group is the macOS "TEAMID.name" form (never "group.name") so a
/// Developer ID build is authorized by its code-signing team alone.
public enum NeatSafariShared {
    public static let appGroupInfoKey = "NeatSafariAppGroup"
    public static let appGroupName = "com.neatsafari.shared"

    public static func appGroupIdentifier(bundle: Bundle = .main) -> String? {
        guard let raw = bundle.object(forInfoDictionaryKey: appGroupInfoKey) as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains("$("), value.contains("."),
              !value.hasPrefix(".") else { return nil }
        return value
    }

    public static func appGroupDirectory(bundle: Bundle = .main) -> URL? {
        guard let id = appGroupIdentifier(bundle: bundle) else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
    }

    public static var fallbackDataDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NeatSafari", isDirectory: true)
    }

    /// App-owned data (CA, download history, proxy snapshot). When the app group
    /// is available this also becomes the extension-readable directory.
    public static func dataDirectory(create: Bool = true) -> URL {
        let url = appGroupDirectory() ?? fallbackDataDirectory
        if create { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        return url
    }

    public static func controlDescriptorURL() -> URL {
        dataDirectory(create: false).appendingPathComponent("control.json")
    }

    /// The one file the Safari Web Extension handler reads before calling the
    /// loopback ControlServer. It is not in a world-readable directory.
    public static func writeControlDescriptor(_ object: [String: Any]) throws {
        let directory = dataDirectory(create: true)
        let url = directory.appendingPathComponent("control.json")
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func readControlDescriptor() -> [String: Any]? {
        guard let data = try? Data(contentsOf: controlDescriptorURL()),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }
}
