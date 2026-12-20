import Foundation
import NeatSafariCore
import Security
import CryptoKit

enum CertificateAuthorityError: LocalizedError {
    case commandFailed(String, Int32, String)
    case missingOpenSSL
    case invalidHost
    case certificateInvalid
    case pkcs12Failed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let command, let code, let detail):
            return "\(command) failed (\(code)): \(detail.prefix(500))"
        case .missingOpenSSL: return "The system OpenSSL command was not found."
        case .invalidHost: return "The TLS hostname is not valid."
        case .certificateInvalid: return "The CA certificate could not be loaded."
        case .pkcs12Failed(let status): return "Could not create a TLS identity (OSStatus \(status))."
        }
    }
}

/// Owns the local CA and mints a short-lived certificate for one leased host.
/// Everything is local; no CA private key leaves the Application Support directory.
final class CertificateAuthority {
    let directory: URL
    private var identities: [String: (identity: SecIdentity, expires: Date)] = [:]
    private let lock = NSLock()
    private let openssl: String

    init(directory: URL, opensslPath: String? = nil) {
        self.directory = directory
        if let opensslPath { self.openssl = opensslPath }
        else if FileManager.default.isExecutableFile(atPath: "/usr/bin/openssl") { self.openssl = "/usr/bin/openssl" }
        else if FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/openssl") { self.openssl = "/opt/homebrew/bin/openssl" }
        else { self.openssl = "/usr/bin/openssl" }
    }

    var caCertificateURL: URL { directory.appendingPathComponent("ca.crt") }
    var caKeyURL: URL { directory.appendingPathComponent("ca.key") }
    private var leafKeyURL: URL { directory.appendingPathComponent("leaf.key") }
    private var caConfigURL: URL { directory.appendingPathComponent("ca.cnf") }
    private var leafDirectory: URL { directory.appendingPathComponent("leaves", isDirectory: true) }

    func prepare() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        if fm.fileExists(atPath: caCertificateURL.path) && fm.fileExists(atPath: caKeyURL.path) {
            guard let data = try? Data(contentsOf: caCertificateURL),
                  SecCertificateCreateWithData(nil, data as CFData) != nil else {
                throw CertificateAuthorityError.certificateInvalid
            }
            return
        }
        guard fm.isExecutableFile(atPath: openssl) else { throw CertificateAuthorityError.missingOpenSSL }
        try fm.createDirectory(at: leafDirectory, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: leafDirectory.path)

        let config = """
        [req]
        distinguished_name = dn
        x509_extensions = v3_ca
        prompt = no
        [dn]
        CN = NeatSafari Local HTTPS CA
        O = NeatSafari
        [v3_ca]
        basicConstraints = critical,CA:TRUE
        keyUsage = critical,keyCertSign,cRLSign
        subjectKeyIdentifier = hash
        authorityKeyIdentifier = keyid:always
        """
        try config.write(to: caConfigURL, atomically: true, encoding: .utf8)
        _ = try run([
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "3650",
            "-keyout", caKeyURL.path, "-out", caCertificateURL.path, "-config", caConfigURL.path
        ])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: caKeyURL.path)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: leafKeyURL.path)

        if !fm.fileExists(atPath: leafKeyURL.path) {
            _ = try run(["genrsa", "-out", leafKeyURL.path, "2048"])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: leafKeyURL.path)
        }
        try fm.createDirectory(at: leafDirectory, withIntermediateDirectories: true)
    }

    func ensureLeafKey() throws {
        guard FileManager.default.isExecutableFile(atPath: openssl) else { throw CertificateAuthorityError.missingOpenSSL }
        if !FileManager.default.fileExists(atPath: leafKeyURL.path) {
            _ = try run(["genrsa", "-out", leafKeyURL.path, "2048"])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: leafKeyURL.path)
        }
    }

    func certificateDER() throws -> Data {
        guard let cert = SecCertificateCreateWithData(nil, try Data(contentsOf: caCertificateURL) as CFData),
              let der = SecCertificateCopyData(cert) as Data? else { throw CertificateAuthorityError.certificateInvalid }
        return der
    }

    func fingerprint() -> String? {
        guard let data = try? certificateDER() else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    func certificateDerURL() throws -> URL {
        let der = try certificateDER()
        let url = directory.appendingPathComponent("NeatSafari Root CA.cer")
        try der.write(to: url, options: .atomic)
        return url
    }

    /// Returns a server identity for a host. Certificates are kept in RAM only and
    /// are signed by the local CA for one week (the cache is dropped sooner).
    func identity(forHost rawHost: String) throws -> SecIdentity {
        let host = rawHost.lowercased()
        guard Self.isValidHost(host) else { throw CertificateAuthorityError.invalidHost }

        lock.lock()
        defer { lock.unlock() }
        if let cached = identities[host], cached.expires > Date() { return cached.identity }
        try ensureLeafKey()
        try FileManager.default.createDirectory(at: leafDirectory, withIntermediateDirectories: true)

        let safe = host.replacingOccurrences(of: ".", with: "_").replacingOccurrences(of: ":", with: "_")
        let stem = leafDirectory.appendingPathComponent(safe)
        let csr = stem.appendingPathExtension("csr")
        let cert = stem.appendingPathExtension("crt")
        let p12 = stem.appendingPathExtension("p12")
        let ext = stem.appendingPathExtension("cnf")
        let config = """
        [v3_leaf]
        basicConstraints = CA:FALSE
        keyUsage = digitalSignature,keyEncipherment
        extendedKeyUsage = serverAuth
        subjectAltName = DNS:\(host)
        """
        try config.write(to: ext, atomically: true, encoding: .utf8)

        _ = try run(["req", "-new", "-key", leafKeyURL.path, "-subj", "/CN=\(host)", "-out", csr.path])
        let serial = UInt64.random(in: 1...UInt64.max / 2)
        _ = try run([
            "x509", "-req", "-in", csr.path, "-CA", caCertificateURL.path, "-CAkey", caKeyURL.path,
            "-set_serial", "0x" + String(serial, radix: 16), "-days", "7", "-sha256",
            "-extfile", ext.path, "-extensions", "v3_leaf", "-out", cert.path
        ])
        let password = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))
        _ = try run([
            "pkcs12", "-export", "-out", p12.path, "-inkey", leafKeyURL.path, "-in", cert.path,
            "-certfile", caCertificateURL.path, "-passout", "pass:" + password
        ])

        guard let data = try? Data(contentsOf: p12) else { throw CertificateAuthorityError.pkcs12Failed(-1) }
        var imported: CFArray?
        let options = [kSecImportExportPassphrase as String: password] as CFDictionary
        let status = SecPKCS12Import(data as CFData, options, &imported)
        guard status == errSecSuccess,
              let rows = imported as? [[String: Any]],
              let row = rows.first,
              let value = row[kSecImportItemIdentity as String] else {
            throw CertificateAuthorityError.pkcs12Failed(status)
        }
        let identity = value as! SecIdentity
        identities[host] = (identity, Date().addingTimeInterval(6 * 24 * 3600))
        // Remove the on-disk PKCS#12 copy; the in-memory identity is enough for SecureTransport.
        try? FileManager.default.removeItem(at: p12)
        return identity
    }

    private static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        return !host.hasPrefix(".") && !host.hasSuffix(".") && !host.contains("..")
    }

    private func run(_ args: [String]) throws -> String {
        guard FileManager.default.isExecutableFile(atPath: openssl) else { throw CertificateAuthorityError.missingOpenSSL }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: openssl)
        process.arguments = args
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw CertificateAuthorityError.commandFailed("openssl " + (args.first ?? ""), process.terminationStatus, String(decoding: errData, as: UTF8.self))
        }
        return String(decoding: outData, as: UTF8.self)
    }

    // MARK: Trust commands (macOS Security framework CLI)

    private func adminShell(_ shell: String) throws -> String {
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return try runSystem("/usr/bin/osascript", ["-e", "do shell script \"\(escaped)\" with administrator privileges"])
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func installTrust() throws {
        try prepare()
        let derURL = directory.appendingPathComponent("NeatSafari Root CA.cer")
        _ = try derURL.write(from: try certificateDER()) // overwrite with current DER
        _ = try adminShell("/usr/bin/security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain " + Self.shellQuote(derURL.path))
    }

    func uninstallTrust() throws {
        _ = try adminShell("/usr/bin/security delete-certificate -c 'NeatSafari Local HTTPS CA' /Library/Keychains/System.keychain")
    }

    func isTrusted() -> Bool {
        guard FileManager.default.fileExists(atPath: caCertificateURL.path) else { return false }
        // A self-signed root is verified with the basic policy. The previous
        // \"-p ssl\" form rejected a CA certificate even after it was trusted.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["verify-cert", "-c", caCertificateURL.path, "-p", "basic"]
        p.standardOutput = Pipe(); p.standardError = Pipe()
        do {
            try p.run(); p.waitUntilExit()
            if p.terminationStatus == 0 { return true }
        } catch { return false }
        // Some macOS versions omit a root from verify-cert output even though the
        // trust setting exists. A System-keychain trust-settings entry is the
        // durable signal used by security add-trusted-cert above.
        let dump = Process()
        dump.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        dump.arguments = ["dump-trust-settings", "-d"]
        let out = Pipe(); dump.standardOutput = out; dump.standardError = Pipe()
        do {
            try dump.run()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            dump.waitUntilExit()
            return text.contains("NeatSafari Local HTTPS CA")
        } catch { return false }
    }

    private func runSystem(_ path: String, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let out = Pipe(), err = Pipe()
        process.standardOutput = out; process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw CertificateAuthorityError.commandFailed(path, process.terminationStatus, String(decoding: errData, as: UTF8.self))
        }
        return String(decoding: outData, as: UTF8.self)
    }
}

private extension URL {
    func write(from data: Data) throws -> Int {
        try data.write(to: self, options: .atomic)
        return data.count
    }
}
