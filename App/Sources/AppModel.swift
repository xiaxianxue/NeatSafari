import Foundation
import NeatSafariCore
import AppKit
import Combine

/// The app's one coordinator: it owns the CA, lease store, loopback proxy,
/// download manager, system proxy controller and the authenticated control
/// server read by SafariWebExtensionHandler.
final class AppModel: NSObject, ObservableObject {
    let supportDirectory: URL
    let certificateAuthority: CertificateAuthority
    let leases: LeaseStore
    let proxy: TinyHTTPSProxy
    let systemProxy: SystemProxyController
    let downloads: DownloadManager
    let control: ControlServer
    let token: String

    @Published private(set) var isStarted = false
    @Published private(set) var enhancedEnabled = false
    @Published private(set) var caTrusted = false
    @Published private(set) var isBusy = false
    @Published private(set) var proxyPort: UInt16 = 0
    @Published private(set) var controlPort: UInt16 = 0
    @Published private(set) var activeLeases: [DownloadLease] = []
    @Published private(set) var caFingerprint = ""
    @Published private(set) var lastError: String?
    @Published var logs: [String] = []

    private var started = false
    private var didShutdown = false
    private var leaseTimer: Timer?
    private let maxLogLines = 500

    override init() {
        let support = NeatSafariShared.dataDirectory(create: true)
        self.supportDirectory = support
        self.certificateAuthority = CertificateAuthority(directory: support.appendingPathComponent("CA", isDirectory: true))
        self.leases = LeaseStore(ttl: 8)
        self.proxy = TinyHTTPSProxy(leases: self.leases, ca: self.certificateAuthority)
        self.downloads = DownloadManager(supportDirectory: support)
        self.systemProxy = SystemProxyController(supportDirectory: support)
        let generatedToken = ControlServer.randomToken()
        self.token = generatedToken
        self.control = ControlServer(token: generatedToken)
        super.init()

        proxy.onCandidate = { [weak self] candidate in
            guard let self else { return false }
            return self.syncOnMain { self.acceptCandidate(candidate) }
        }
        proxy.onLeaseChanged = { [weak self] in
            self?.onMain { self?.refreshLeaseState() }
        }
        proxy.onLog = { [weak self] message in
            self?.onMain { self?.appendLog("Proxy: " + message) }
        }
        control.onLog = { [weak self] message in
            self?.onMain { self?.appendLog("Control: " + message) }
        }
        control.handler = { [weak self] request in
            guard let self else { return ["ok": false, "error": "app_unavailable"] }
            return self.syncOnMain { self.handleControl(request) }
        }
    }

    private func syncOnMain<T>(_ body: () -> T) -> T {
        if Thread.isMainThread { return body() }
        return DispatchQueue.main.sync(execute: body)
    }

    private func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }

    func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = formatter.string(from: Date()) + "  " + message
        if Thread.isMainThread {
            logs.append(line)
            if logs.count > maxLogLines { logs.removeFirst(logs.count - maxLogLines) }
        } else {
            onMain { [weak self] in self?.appendLog(message) }
        }
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        appendLog("NeatSafari starting (v\(appVersion))")
        do {
            try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
            try certificateAuthority.prepare()
            caFingerprint = certificateAuthority.fingerprint() ?? ""
            caTrusted = certificateAuthority.isTrusted()
            try proxy.start()
            proxyPort = proxy.port
            try control.start()
            controlPort = control.port
            writeControlDescriptor()
            isStarted = true
            appendLog("Loopback proxy listening on 127.0.0.1:\(proxyPort); control on 127.0.0.1:\(controlPort)")

            // A snapshot without a running owner means the previous process died.
            // Restore it before doing anything else. Enhanced mode is always
            // switched on deliberately by the user, never silently across launches.
            if systemProxy.hasSnapshot {
                do {
                    try systemProxy.restore()
                    appendLog("Restored the system proxy from an earlier unfinished session.")
                } catch {
                    lastError = "Could not restore the previous system proxy: \(error.localizedDescription)"
                    appendLog(lastError ?? "")
                }
            }

            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refreshLeaseState() }
            RunLoop.main.add(timer, forMode: .common)
            leaseTimer = timer
        } catch {
            lastError = error.localizedDescription
            appendLog("Startup failed: \(error.localizedDescription)")
        }
    }

    func shutdown() {
        guard !didShutdown else { return }
        didShutdown = true
        leaseTimer?.invalidate(); leaseTimer = nil
        if enhancedEnabled || systemProxy.hasSnapshot {
            do {
                try systemProxy.restore()
                appendLog("System proxy restored on quit.")
            } catch {
                appendLog("Could not restore the system proxy on quit: \(error.localizedDescription)")
            }
        }
        revokeAllLeases()
        proxy.stop()
        control.stop()
        removeControlDescriptorIfOwned()
    }

    private func writeControlDescriptor() {
        let object: [String: Any] = [
            "schema": 1,
            "port": Int(control.port),
            "token": token,
            "pid": Int(getpid()),
            "version": appVersion as String
        ]
        do {
            try NeatSafariShared.writeControlDescriptor(object)
        } catch {
            lastError = "Could not write the extension control descriptor: \(error.localizedDescription)"
            appendLog(lastError ?? "")
        }
    }

    private func removeControlDescriptorIfOwned() {
        guard let object = NeatSafariShared.readControlDescriptor() else { return }
        let owner = (object["pid"] as? NSNumber)?.intValue ?? -1
        if owner == Int(getpid()) {
            try? FileManager.default.removeItem(at: NeatSafariShared.controlDescriptorURL())
        }
    }

    var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.1.0"
    }

    // MARK: Enhanced HTTPS mode

    /// Synchronous on purpose: the administrator prompt is a modal action started
    /// from an explicit user click. No network or request state is changed until
    /// the CA is installed and the verified system proxy change succeeds.
    func setEnhanced(_ enabled: Bool) {
        guard !isBusy, isStarted else { return }
        guard enabled != enhancedEnabled else { return }
        isBusy = true
        lastError = nil
        defer { isBusy = false; refreshLeaseState() }

        do {
            if enabled {
                if !caTrusted {
                    appendLog("Installing the local CA into the System keychain…")
                    try certificateAuthority.installTrust()
                    caTrusted = true
                    appendLog("Local CA trust command completed.")
                }
                if systemProxy.hasSnapshot {
                    try systemProxy.restore()
                }
                try systemProxy.apply(port: Int(proxyPort))
                enhancedEnabled = true
                appendLog("Enhanced HTTPS mode enabled (leases only; every other host is a blind tunnel).")
            } else {
                if systemProxy.hasSnapshot {
                    try systemProxy.restore()
                    appendLog("System proxy restored from snapshot.")
                }
                revokeAllLeases()
                enhancedEnabled = false
            }
        } catch {
            lastError = error.localizedDescription
            appendLog("Enhanced mode change failed: \(error.localizedDescription)")
        }
    }

    private func revokeAllLeases() {
        let before = leases.snapshot()
        for lease in before { proxy.invalidateTunnels(forHost: lease.host); leases.revoke(id: lease.id) }
        activeLeases = []
    }

    func removeCertificateTrust() {
        guard !isBusy else { return }
        guard !enhancedEnabled else {
            lastError = "Turn off Enhanced HTTPS mode before removing the certificate."
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            try certificateAuthority.uninstallTrust()
        } catch {
            // The certificate may already be absent; re-check actual trust below.
            appendLog("Certificate removal returned: \(error.localizedDescription)")
        }
        caTrusted = certificateAuthority.isTrusted()
        appendLog(caTrusted ? "Certificate is still trusted." : "Local CA is not trusted.")
    }

    func recheckCertificateTrust() {
        caTrusted = certificateAuthority.isTrusted()
    }

    private func refreshLeaseState() {
        let current = leases.snapshot()
        if current != activeLeases { activeLeases = current }
    }

    // MARK: Proxy callback

    private func acceptCandidate(_ candidate: DownloadCandidate) -> Bool {
        let record = downloads.enqueue(url: candidate.url,
                                       filename: candidate.suggestedFilename,
                                       headers: candidate.requestHeaders,
                                       contentLength: candidate.contentLength,
                                       source: "enhanced-https")
        if record != nil {
            appendLog("Accepted via one-shot HTTPS lease: \(candidate.url.host ?? "?")")
            return true
        }
        return false
    }

    // MARK: Control HTTP API (used only by SafariWebExtensionHandler)

    private func handleControl(_ request: ControlRequest) -> [String: Any] {
        switch (request.method, request.path) {
        case ("GET", "/v1/state"), ("POST", "/v1/state"):
            return statePayload()
        case ("POST", "/v1/enqueue"):
            return handleEnqueue(request)
        case ("POST", "/v1/lease"):
            return handleLease(request)
        case ("POST", "/v1/ui/open"):
            onMain { NSApp.activate(ignoringOtherApps: true); NSApp.windows.first?.makeKeyAndOrderFront(nil) }
            return ["ok": true]
        default:
            return ["ok": false, "error": "not_found"]
        }
    }

    private func statePayload() -> [String: Any] {
        let leaseRows: [[String: Any]] = leases.snapshot().map { lease in
            ["id": lease.id.uuidString,
             "host": lease.host,
             "expiresAt": lease.expiresAt.timeIntervalSince1970,
             "expiresIn": max(0, lease.expiresAt.timeIntervalSinceNow)]
        }
        let activeDownloads = downloads.records.filter { $0.isActive }.count
        return [
            "ok": true,
            "version": appVersion,
            "enhancedEnabled": enhancedEnabled,
            "caTrusted": caTrusted,
            "proxyPort": Int(proxyPort),
            "controlPort": Int(controlPort),
            "leaseTTL": Int(leases.ttl),
            "leases": leaseRows,
            "activeDownloads": activeDownloads,
            "downloadCount": downloads.records.count
        ]
    }

    private func parsedBody(_ request: ControlRequest) -> [String: Any]? {
        guard let object = request.jsonObject else { return nil }
        return object
    }

    private func handleEnqueue(_ request: ControlRequest) -> [String: Any] {
        guard let object = parsedBody(request) else { return ["ok": false, "error": "bad_json"] }
        guard let rawURL = object["url"] as? String, let url = parsedHTTPURL(rawURL) else {
            return ["ok": false, "error": "invalid_url"]
        }
        var headers: [String: String] = [:]
        if let cookie = object["cookieHeader"] as? String, !cookie.isEmpty {
            headers["Cookie"] = cleanHeaderValue(cookie)
        }
        if let referrer = object["referrer"] as? String, !referrer.isEmpty {
            headers["Referer"] = cleanHeaderValue(referrer)
        }
        if let userAgent = object["userAgent"] as? String, !userAgent.isEmpty {
            headers["User-Agent"] = cleanHeaderValue(userAgent)
        }
        var filename: String?
        if let rawName = object["filename"] as? String, !rawName.isEmpty {
            filename = DownloadPolicies.sanitizeFilename(rawName)
        }
        let length = (object["contentLength"] as? NSNumber)?.intValue
        let record = downloads.enqueue(url: url, filename: filename, headers: headers,
                                       contentLength: length, source: "safari-extension")
        guard let record else { return ["ok": false, "error": "could_not_enqueue"] }
        appendLog("Enqueued from Safari extension: \(url.host ?? "?")")
        return ["ok": true, "id": record.id.uuidString, "filename": record.filename]
    }

    private func handleLease(_ request: ControlRequest) -> [String: Any] {
        guard enhancedEnabled else { return ["ok": false, "error": "enhanced_disabled"] }
        guard let object = parsedBody(request), let rawURL = object["url"] as? String,
              let url = parsedHTTPURL(rawURL), let host = url.host else {
            return ["ok": false, "error": "invalid_url"]
        }
        let lower = host.lowercased()
        guard !lower.isEmpty,
              lower.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-").contains($0) }) else {
            return ["ok": false, "error": "unsupported_host"]
        }
        // Swift's Character check above is on unicode scalars, so IDNs are refused in v1.
        guard let lease = leases.issue(host: lower) else { return ["ok": false, "error": "lease_failed"] }
        proxy.invalidateTunnels(forHost: lower)
        refreshLeaseState()
        appendLog("Issued 8-second HTTPS lease for \(lower)")
        return ["ok": true, "host": lease.host, "id": lease.id.uuidString,
                "expiresAt": lease.expiresAt.timeIntervalSince1970,
                "expiresIn": max(0, lease.expiresAt.timeIntervalSinceNow)]
    }

    private func parsedHTTPURL(_ raw: String) -> URL? {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else { return nil }
        var copy = components
        copy.fragment = nil
        return copy.url
    }

    private func cleanHeaderValue(_ value: String) -> String {
        value.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
    }
}
