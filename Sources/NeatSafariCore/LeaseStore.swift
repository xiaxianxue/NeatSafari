import Foundation

public struct DownloadLease: Equatable, Sendable {
    public let id: UUID
    public let host: String
    public let issuedAt: Date
    public let expiresAt: Date

    public init(id: UUID = UUID(), host: String, issuedAt: Date, expiresAt: Date) {
        self.id = id
        self.host = host
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
    }
}

/// A short-lived, in-memory allowlist for exactly one host. This is the gate
/// that makes the HTTPS proxy inspect only hosts the user just asked to download.
public final class LeaseStore: @unchecked Sendable {
    public let ttl: TimeInterval
    private var leases: [DownloadLease] = []
    private let lock = NSLock()

    public init(ttl: TimeInterval = 8) {
        self.ttl = max(1, ttl)
    }

    public static func normalizeHost(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix(".") { value.removeLast() }
        if let port = value.firstIndex(of: ":") {
            // Hostnames only. IPv6 hosts are not accepted by the extension flow in v1.
            if value[value.startIndex..<port].contains(".") || !value.contains("::") {
                value = String(value[..<port])
            }
        }
        return value
    }

    @discardableResult
    public func issue(host: String, now: Date = Date()) -> DownloadLease? {
        let normalized = Self.normalizeHost(host)
        guard !normalized.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        leases.removeAll { $0.expiresAt <= now }
        if let existing = leases.first(where: { $0.host == normalized }) {
            let refreshed = DownloadLease(id: existing.id, host: normalized, issuedAt: now, expiresAt: now.addingTimeInterval(ttl))
            leases.removeAll { $0.id == existing.id }
            leases.append(refreshed)
            return refreshed
        }
        let lease = DownloadLease(host: normalized, issuedAt: now, expiresAt: now.addingTimeInterval(ttl))
        leases.append(lease)
        return lease
    }

    public func isActive(host: String, now: Date = Date()) -> Bool {
        let normalized = Self.normalizeHost(host)
        lock.lock()
        defer { lock.unlock() }
        leases.removeAll { $0.expiresAt <= now }
        return leases.contains { $0.host == normalized }
    }

    public func activeHosts(now: Date = Date()) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        leases.removeAll { $0.expiresAt <= now }
        return leases.map(\.host)
    }

    public func snapshot(now: Date = Date()) -> [DownloadLease] {
        lock.lock()
        defer { lock.unlock() }
        leases.removeAll { $0.expiresAt <= now }
        return leases
    }

    /// Consumes a host after its download was handed to the native downloader.
    /// Existing tunneled connections are closed by the caller separately.
    public func consume(host: String, now: Date = Date()) -> DownloadLease? {
        let normalized = Self.normalizeHost(host)
        lock.lock()
        defer { lock.unlock() }
        leases.removeAll { $0.expiresAt <= now }
        guard let found = leases.first(where: { $0.host == normalized }) else { return nil }
        leases.removeAll { $0.host == normalized }
        return found
    }

    public func revoke(id: UUID) {
        lock.lock()
        leases.removeAll { $0.id == id }
        lock.unlock()
    }

    public func purgeExpired(now: Date = Date()) -> [DownloadLease] {
        lock.lock()
        defer { lock.unlock() }
        let expired = leases.filter { $0.expiresAt <= now }
        leases.removeAll { $0.expiresAt <= now }
        return expired
    }
}
