import Foundation

public enum DownloadPolicies {
    /// Link extensions that the content script is allowed to take over before navigation.
    public static let likelyExtensions: Set<String> = [
        "zip", "dmg", "pkg", "tar", "gz", "7z", "rar", "iso", "img", "exe", "msi", "apk",
        "xz", "bz2", "tbz2", "mp4", "mkv", "mov", "avi", "webm", "mp3", "flac", "pdf"
    ]

    private static let inlineTypes: Set<String> = [
        "text/html", "application/xhtml+xml", "text/css", "text/javascript",
        "application/javascript", "application/x-javascript", "application/json",
        "text/plain", "text/xml", "application/xml", "text/csv"
    ]

    private static let embeddedTypes: Set<String> = [
        "image/jpeg", "image/png", "image/gif", "image/webp", "image/svg+xml", "image/avif",
        "font/woff", "font/woff2", "font/ttf", "font/otf",
        "audio/mpeg", "audio/mp4", "audio/ogg", "audio/wav",
        "video/mp4", "video/webm", "video/ogg"
    ]

    public static func isLikelyDownloadURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        let ext = url.pathExtension.lowercased()
        return likelyExtensions.contains(ext)
    }

    /// Classifies a response after a bounded HTTPS inspection. The only signal used
    /// from the body is Content-Type; no response body is read by the proxy.
    public static func isDownloadResponse(url: URL, headers: [String: String]) -> Bool {
        var h: [String: String] = [:]
        for (key, value) in headers { h[key.lowercased()] = value }

        let disposition = (h["content-disposition"] ?? "").lowercased()
        if disposition.contains("attachment") { return true }

        let ct = (h["content-type"] ?? "").split(separator: ";", maxSplits: 1).first
            .map(String.init)?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""

        // A page, JSON document or inline text is not a download, even when its URL
        // happens to end in a download-like suffix.
        if inlineTypes.contains(ct) { return false }
        if embeddedTypes.contains(ct) { return true }
        if ct.isEmpty { return isLikelyDownloadURL(url) }

        if isLikelyDownloadURL(url) { return true }

        let downloadTypes = ["application/octet-stream", "application/zip", "application/gzip",
                             "application/x-gzip", "application/x-7z-compressed", "application/x-rar-compressed",
                             "application/pdf", "application/x-apple-diskimage", "application/x-msdownload",
                             "application/vnd.android.package-archive", "application/x-tar"]
        if downloadTypes.contains(ct) { return true }
        if ct.contains("compressed") || ct.contains("diskimage") { return true }
        return false
    }

    public static func filename(fromContentDisposition raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        // Split on semicolons outside quoted strings.
        var pieces: [String] = []
        var current = ""
        var quoted = false
        var escaped = false
        for ch in raw {
            if escaped { current.append(ch); escaped = false; continue }
            if ch == "\\" && quoted { escaped = true; current.append(ch); continue }
            if ch == "\"" { quoted.toggle(); current.append(ch); continue }
            if ch == ";" && !quoted { pieces.append(current); current = ""; continue }
            current.append(ch)
        }
        pieces.append(current)

        var regular: String?
        var extended: String?
        for piece in pieces.dropFirst() {
            guard let eq = piece.firstIndex(of: "=") else { continue }
            let key = piece[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var value = piece[piece.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
                value = value.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            }
            if key == "filename*" {
                // RFC 5987: charset'language'percent-encoded-value
                let parts = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                if parts.count == 3 {
                    let encoded = String(parts[2])
                    extended = encoded.removingPercentEncoding ?? encoded
                } else {
                    extended = value.removingPercentEncoding ?? value
                }
            } else if key == "filename" {
                regular = value
            }
        }
        let chosen = extended ?? regular
        guard let chosen, !chosen.isEmpty else { return nil }
        return sanitizeFilename(chosen)
    }

    public static func sanitizeFilename(_ input: String) -> String {
        let banned = CharacterSet(charactersIn: "/\\:\0")
        var value = input.components(separatedBy: banned).joined(separator: "_")
        value = value.components(separatedBy: .controlCharacters).joined()
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value == "." || value == ".." { return "download" }
        // Preserve the suffix if truncation is required.
        if value.count > 180 {
            let ext = (value as NSString).pathExtension
            let prefix = value.prefix(170 - ext.count)
            value = ext.isEmpty ? String(prefix) : String(prefix) + "." + ext
        }
        return value
    }

    public static func safeFilename(url: URL, contentDisposition: String?) -> String {
        if let fromHeader = filename(fromContentDisposition: contentDisposition) { return fromHeader }
        let decoded = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        return sanitizeFilename(decoded)
    }
}