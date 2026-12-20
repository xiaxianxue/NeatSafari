import Foundation

public struct HTTPHeaderField: Equatable, Sendable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// A parsed HTTP/1.x request or response head. The body is deliberately not held here;
/// the proxy gets the number of bytes consumed from the caller.
public struct HTTPHead: Equatable, Sendable {
    public let startLine: String
    public let fields: [HTTPHeaderField]

    public init?(headerData: Data) {
        guard let end = Self.headerEnd(in: headerData) else { return nil }
        guard let head = Self.parse(Data(headerData[..<end])) else { return nil }
        self = head
    }

    public init?(parsedHeaderText: String) {
        let lf = parsedHeaderText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let normalized = lf.replacingOccurrences(of: "\n", with: "\r\n")
        let lines = normalized.components(separatedBy: "\r\n")
        guard let first = lines.first, !first.isEmpty else { return nil }

        var collected: [HTTPHeaderField] = []
        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            if line.first == " " || line.first == "\t", let last = collected.popLast() {
                collected.append(HTTPHeaderField(name: last.name, value: last.value + " " + line.trimmingCharacters(in: .whitespaces)))
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            collected.append(HTTPHeaderField(name: name, value: value))
        }
        self.startLine = first
        self.fields = collected
    }

    /// Returns the end (upper bound) of the "\r\n\r\n" once it has all arrived.
    public static func headerEnd(in data: Data) -> Int? {
        data.range(of: Data([13, 10, 13, 10]))?.upperBound
    }

    public static func parse(_ data: Data) -> HTTPHead? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return HTTPHead(parsedHeaderText: text)
    }

    public func values(for name: String) -> [String] {
        let key = name.lowercased()
        return fields.filter { $0.name.lowercased() == key }.map(\.value)
    }

    public func value(for name: String) -> String? {
        let list = values(for: name)
        return list.isEmpty ? nil : list.joined(separator: ", ")
    }

    public var headerDictionary: [String: String] {
        var result: [String: String] = [:]
        for field in fields {
            let key = field.name.lowercased()
            if let old = result[key] {
                result[key] = old + ", " + field.value
            } else {
                result[key] = field.value
            }
        }
        return result
    }

    public var isResponse: Bool { startLine.hasPrefix("HTTP/") }
    public var isRequest: Bool { !isResponse }
    public var isInformational: Bool {
        guard let code = statusCode else { return false }
        return (100..<200).contains(code)
    }

    public var statusCode: Int? {
        let parts = startLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/") else { return nil }
        return Int(parts[1])
    }

    public var requestMethod: String? {
        guard isRequest else { return nil }
        return startLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).first.map(String.init)
    }

    public var requestTarget: String? {
        guard isRequest else { return nil }
        let parts = startLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        return String(parts[1])
    }

    public var contentLength: Int? {
        guard let raw = value(for: "content-length") else { return nil }
        return Int(raw.trimmingCharacters(in: .whitespaces))
    }

    public var isChunked: Bool {
        value(for: "transfer-encoding")?.lowercased().contains("chunked") ?? false
    }

    public var contentType: String {
        (value(for: "content-type") ?? "")
            .split(separator: ";", maxSplits: 1).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    }

    /// Rebuilds a head with case-insensitive replacements/removals. Existing field order is kept.
    public func serialized(overrides: [String: String] = [:], removing: Set<String> = []) -> String {
        let lowercaseOverrides = Dictionary(uniqueKeysWithValues: overrides.map { ($0.key.lowercased(), $0.value) })
        let lowercaseRemoving = Set(removing.map { $0.lowercased() })
        var emitted = Set<String>()
        var lines = [startLine]
        for field in fields {
            let key = field.name.lowercased()
            if lowercaseRemoving.contains(key) { continue }
            if let newValue = lowercaseOverrides[key] {
                if emitted.contains(key) { continue }
                emitted.insert(key)
                lines.append("\(field.name): \(newValue)")
            } else {
                lines.append("\(field.name): \(field.value)")
            }
        }
        for key in lowercaseOverrides.keys.sorted() where !emitted.contains(key) && !lowercaseRemoving.contains(key) {
            lines.append("\(key): \(lowercaseOverrides[key]!)")
        }
        return lines.joined(separator: "\r\n") + "\r\n\r\n"
    }
}