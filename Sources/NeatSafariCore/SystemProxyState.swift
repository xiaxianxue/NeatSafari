import Foundation

/// One macOS network service proxy endpoint, as reported by networksetup.
public struct ProxyEndpointState: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var server: String
    public var port: Int
    public var authenticated: Bool

    public init(enabled: Bool, server: String, port: Int, authenticated: Bool = false) {
        self.enabled = enabled
        self.server = server
        self.port = port
        self.authenticated = authenticated
    }
}

public struct NetworkServiceProxyState: Codable, Equatable, Sendable {
    public var name: String
    public var web: ProxyEndpointState
    public var secure: ProxyEndpointState
    public var bypassDomains: [String]

    public init(name: String, web: ProxyEndpointState, secure: ProxyEndpointState, bypassDomains: [String]) {
        self.name = name
        self.web = web
        self.secure = secure
        self.bypassDomains = bypassDomains
    }
}

public struct SystemProxySnapshot: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var createdAt: Date
    public var services: [NetworkServiceProxyState]

    public init(schemaVersion: Int = 1, createdAt: Date = Date(), services: [NetworkServiceProxyState]) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.services = services
    }
}

public enum NetworkSetupParser {
    /// networksetup prints a legend and prefixes disabled services with an asterisk.
    public static func parseServices(_ output: String) -> [String] {
        output.split(whereSeparator: { $0.isNewline }).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("An asterisk"),
                  !line.hasPrefix("*") else { return nil }
            return line
        }
    }

    public static func parseProxy(_ output: String) -> ProxyEndpointState? {
        var values: [String: String] = [:]
        for raw in output.split(whereSeparator: { $0.isNewline }) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            values[key] = value
        }
        guard let enabledText = values["enabled"] else { return nil }
        let enabled = ["1", "yes", "true", "on"].contains(enabledText.lowercased())
        let port = Int(values["port"] ?? "") ?? 0
        let auth = ["1", "yes", "true", "on"].contains((values["authenticated proxy enabled"] ?? "0").lowercased())
        return ProxyEndpointState(enabled: enabled, server: values["server"] ?? "", port: port, authenticated: auth)
    }

    /// Returns an empty array for the common "no bypass domains" response.
    public static func parseBypassDomains(_ output: String) -> [String] {
        output.split(whereSeparator: { $0.isNewline }).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { return nil }
            let lower = line.lowercased()
            if lower.contains("aren't any bypass") || lower.contains("are no bypass") { return nil }
            return line
        }
    }
}
