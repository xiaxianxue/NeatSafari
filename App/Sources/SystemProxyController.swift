import Foundation
import NeatSafariCore

enum SystemProxyError: Error, LocalizedError {
    case noEnabledServices
    case parseFailed(String)
    case snapshotAlreadyExists
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .noEnabledServices: return "No enabled network services were found."
        case .parseFailed(let name): return "Could not parse networksetup output for \(name)."
        case .snapshotAlreadyExists: return "A previous system proxy snapshot still exists. Restore it first."
        case .commandFailed(let detail): return detail
        }
    }
}

/// Snapshots and changes the user's macOS system proxies. The snapshot is written
/// before any change and is restored on disable, normal quit, and after a crash
/// (a small detached watchdog invokes the same restore AppleScript).
final class SystemProxyController: @unchecked Sendable {
    private let supportDirectory: URL
    private let snapshotURL: URL
    private let restoreAppleScriptURL: URL
    private let watchdogScriptURL: URL
    private let watchdogPIDURL: URL
    private let watchdogLogURL: URL

    init(supportDirectory: URL) {
        self.supportDirectory = supportDirectory
        self.snapshotURL = supportDirectory.appendingPathComponent("system-proxy-snapshot.json")
        self.restoreAppleScriptURL = supportDirectory.appendingPathComponent("restore-system-proxy.applescript")
        self.watchdogScriptURL = supportDirectory.appendingPathComponent("system-proxy-watchdog.sh")
        self.watchdogPIDURL = supportDirectory.appendingPathComponent("watchdog.pid")
        self.watchdogLogURL = supportDirectory.appendingPathComponent("watchdog.log")
    }

    var hasSnapshot: Bool {
        FileManager.default.fileExists(atPath: snapshotURL.path)
    }

    func loadSnapshot() throws -> SystemProxySnapshot? {
        guard FileManager.default.fileExists(atPath: snapshotURL.path) else { return nil }
        let data = try Data(contentsOf: snapshotURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SystemProxySnapshot.self, from: data)
    }

    private func saveSnapshot(_ snapshot: SystemProxySnapshot) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(snapshot).write(to: snapshotURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshotURL.path)
    }

    // MARK: networksetup

    @discardableResult
    private func runNetworksetup(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw SystemProxyError.commandFailed(message.isEmpty ? "networksetup exited with status \(process.terminationStatus)" : message)
        }
        return String(decoding: outData, as: UTF8.self)
    }

    private func captureSnapshot() throws -> SystemProxySnapshot {
        let serviceOutput = try runNetworksetup(["-listallnetworkservices"])
        let names = NetworkSetupParser.parseServices(serviceOutput)
        guard !names.isEmpty else { throw SystemProxyError.noEnabledServices }
        var states: [NetworkServiceProxyState] = []
        for name in names {
            let webOutput = try runNetworksetup(["-getwebproxy", name])
            let secureOutput = try runNetworksetup(["-getsecurewebproxy", name])
            guard let web = NetworkSetupParser.parseProxy(webOutput),
                  let secure = NetworkSetupParser.parseProxy(secureOutput) else {
                throw SystemProxyError.parseFailed(name)
            }
            let bypassOutput = (try? runNetworksetup(["-getproxybypassdomains", name])) ?? ""
            states.append(NetworkServiceProxyState(name: name, web: web, secure: secure,
                                                    bypassDomains: NetworkSetupParser.parseBypassDomains(bypassOutput)))
        }
        return SystemProxySnapshot(services: states)
    }

    // MARK: Script construction

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func lines(_ commands: [String], setErrorExit: Bool = true) -> [String] {
        (setErrorExit ? ["set -e"] : []) + commands
    }

    private func applyShellScript(snapshot: SystemProxySnapshot, port: Int) -> String {
        var commands: [String] = []
        for service in snapshot.services {
            let name = Self.quote(service.name)
            commands.append("/usr/sbin/networksetup -setwebproxy \(name) 127.0.0.1 \(port)")
            commands.append("/usr/sbin/networksetup -setwebproxystate \(name) on")
            commands.append("/usr/sbin/networksetup -setsecurewebproxy \(name) 127.0.0.1 \(port)")
            commands.append("/usr/sbin/networksetup -setsecurewebproxystate \(name) on")
        }
        return Self.lines(commands).joined(separator: "\n")
    }

    private func restoreShellScript(snapshot: SystemProxySnapshot) -> String {
        var commands: [String] = []
        for service in snapshot.services {
            let name = Self.quote(service.name)
            if service.web.enabled {
                commands.append("/usr/sbin/networksetup -setwebproxy \(name) \(Self.quote(service.web.server)) \(service.web.port)")
                commands.append("/usr/sbin/networksetup -setwebproxystate \(name) on")
            } else {
                commands.append("/usr/sbin/networksetup -setwebproxystate \(name) off")
            }
            if service.secure.enabled {
                commands.append("/usr/sbin/networksetup -setsecurewebproxy \(name) \(Self.quote(service.secure.server)) \(service.secure.port)")
                commands.append("/usr/sbin/networksetup -setsecurewebproxystate \(name) on")
            } else {
                commands.append("/usr/sbin/networksetup -setsecurewebproxystate \(name) off")
            }
        }
        return Self.lines(commands).joined(separator: "\n")
    }

    private func applescriptDoShell(_ shell: String) -> String {
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "do shell script \"\(escaped)\" with administrator privileges\n"
    }

    private func runAdminShell(_ shell: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", String(applescriptDoShell(shell).dropLast())]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SystemProxyError.commandFailed(String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(decoding: outData, as: UTF8.self)
    }

    // MARK: Watchdog

    private struct WatchdogRecord: Codable {
        let pid: Int32
    }

    private func writeWatchdogFilesAndStart(snapshot: SystemProxySnapshot) throws {
        let restoreScript = restoreShellScript(snapshot: snapshot)
        try applescriptDoShell(restoreScript).write(to: restoreAppleScriptURL, atomically: true, encoding: .utf8)

        let watchdog = """
        #!/bin/sh
        APP_PID="$1"
        SNAP="$2"
        AS="$3"
        LOG="$4"
        while /bin/kill -0 "$APP_PID" 2>/dev/null; do /bin/sleep 1; done
        if [ -f "$SNAP" ]; then
          echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) app exited; restoring system proxy" >> "$LOG"
          /usr/bin/osascript "$AS" >> "$LOG" 2>&1 && /bin/rm -f "$SNAP"
        fi
        """
        try watchdog.write(to: watchdogScriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: watchdogScriptURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [watchdogScriptURL.path, String(getpid()), snapshotURL.path,
                             restoreAppleScriptURL.path, watchdogLogURL.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let record = WatchdogRecord(pid: process.processIdentifier)
        if let data = try? JSONEncoder().encode(record) {
            try? data.write(to: watchdogPIDURL, options: .atomic)
        }
    }

    private func stopWatchdog() {
        if let data = try? Data(contentsOf: watchdogPIDURL),
           let record = try? JSONDecoder().decode(WatchdogRecord.self, from: data) {
            _ = kill(record.pid, SIGTERM)
        }
        try? FileManager.default.removeItem(at: watchdogPIDURL)
    }

    // MARK: Public lifecycle

    func apply(port: Int) throws {
        guard port > 0, port <= 65535 else { throw SystemProxyError.commandFailed("Invalid proxy port \(port).") }
        guard !hasSnapshot else { throw SystemProxyError.snapshotAlreadyExists }
        let snapshot = try captureSnapshot()
        try saveSnapshot(snapshot)
        do {
            try writeWatchdogFilesAndStart(snapshot: snapshot)
            _ = try runAdminShell(applyShellScript(snapshot: snapshot, port: port))
        } catch {
            // Best effort: remove the half-applied setting before surfacing the error.
            stopWatchdog()
            _ = try? runAdminShell(restoreShellScript(snapshot: snapshot))
            try? FileManager.default.removeItem(at: snapshotURL)
            throw error
        }
    }

    /// Restores exactly the service states saved before apply. Stops the watchdog
    /// and removes the snapshot only after the privileged command succeeded.
    func restore() throws {
        guard let snapshot = try loadSnapshot() else { return }
        let shell = restoreShellScript(snapshot: snapshot)
        _ = try runAdminShell(shell)
        stopWatchdog()
        try? FileManager.default.removeItem(at: snapshotURL)
        try? FileManager.default.removeItem(at: restoreAppleScriptURL)
    }
}
