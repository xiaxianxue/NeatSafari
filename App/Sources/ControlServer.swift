import Foundation
import NeatSafariCore
import Security

struct ControlRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    var jsonObject: [String: Any]? {
        guard !body.isEmpty else { return [:] }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }
}

/// A deliberately tiny HTTP/1.1 JSON server bound only to 127.0.0.1. It is
/// called by the SafariWebExtensionHandler with a per-launch random bearer token.
final class ControlServer: @unchecked Sendable {
    private let token: String
    private var listenerFD: Int32 = -1
    private var acceptThread: Thread?
    private let stateLock = NSLock()
    private var running = false
    private(set) var port: UInt16 = 0

    var handler: ((ControlRequest) -> [String: Any])?
    var onLog: ((String) -> Void)?

    init(token: String) { self.token = token }

    static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let e = errno; close(fd); throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EADDRINUSE)
        }
        guard listen(fd, 32) == 0 else {
            let e = errno; close(fd); throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        port = UInt16(bigEndian: bound.sin_port)
        listenerFD = fd
        stateLock.lock(); running = true; stateLock.unlock()
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.name = "neatsafari.control.accept"
        thread.start()
        acceptThread = thread
        log("Control server listening on 127.0.0.1:\(port)")
    }

    func stop() {
        stateLock.lock()
        let wasRunning = running
        running = false
        let fd = listenerFD
        listenerFD = -1
        stateLock.unlock()
        if wasRunning, fd >= 0 { close(fd) }
    }

    private func acceptLoop() {
        while true {
            stateLock.lock(); let fd = listenerFD; let active = running; stateLock.unlock()
            guard active, fd >= 0 else { break }
            var remote = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &remote) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &len) }
            }
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in self?.handleClient(client) }
        }
    }

    private func log(_ message: String) { onLog?(message) }

    private func handleClient(_ fd: Int32) {
        setSocketTimeouts(fd: fd, seconds: 8)
        defer { close(fd) }
        do {
            guard let request = try readRequest(fd: fd) else {
                try? sendJSON(fd: fd, status: 400, object: ["ok": false, "error": "bad_request"])
                return
            }
            if request.method == "OPTIONS" {
                try? sendJSON(fd: fd, status: 405, object: ["ok": false, "error": "method_not_allowed"])
                return
            }
            if request.path != "/health", request.headers["authorization"] != "Bearer \(token)" {
                try? sendJSON(fd: fd, status: 401, object: ["ok": false, "error": "unauthorized"])
                return
            }
            guard let handler else {
                try? sendJSON(fd: fd, status: 503, object: ["ok": false, "error": "not_ready"])
                return
            }
            let object = handler(request)
            try sendJSON(fd: fd, status: 200, object: object)
        } catch {
            log("Control client error: \(error.localizedDescription)")
            try? sendJSON(fd: fd, status: 500, object: ["ok": false, "error": "internal"])
        }
    }

    private func readRequest(fd: Int32) throws -> ControlRequest? {
        let limit = 512 * 1024
        var data = Data()
        while HTTPHead.headerEnd(in: data) == nil {
            guard data.count < limit else { return nil }
            var chunk = Data(count: 16 * 1024)
            let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress!, 16 * 1024, 0) }
            if n > 0 {
                data.append(chunk.prefix(n))
            } else if n == 0 { return nil }
            else if errno == EINTR { continue }
            else { return nil }
        }
        guard let end = HTTPHead.headerEnd(in: data),
              let head = HTTPHead(headerData: data.prefix(end)) else { return nil }
        let bodyLength = min(max(0, head.contentLength ?? 0), limit - end)
        let total = end + bodyLength
        while data.count < total {
            let want = min(16 * 1024, total - data.count)
            var chunk = Data(count: want)
            let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress!, want, 0) }
            if n > 0 { data.append(chunk.prefix(n)) }
            else if n == 0 { break }
            else if errno == EINTR { continue }
            else { break }
        }
        guard let method = head.requestMethod, let target = head.requestTarget else { return nil }
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return ControlRequest(method: method.uppercased(), path: path, headers: head.headerDictionary,
                              body: data.subdata(in: end..<min(total, data.count)))
    }

    private func sendJSON(fd: Int32, status: Int, object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 405: reason = "Method Not Allowed"
        case 500: reason = "Internal Server Error"
        case 503: reason = "Service Unavailable"
        default: reason = "Response"
        }
        var response = Data("HTTP/1.1 \(status) \(reason)\r\n".utf8)
        response.append(Data("Content-Type: application/json; charset=utf-8\r\n".utf8))
        response.append(Data("Content-Length: \(data.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n".utf8))
        response.append(data)
        try sendAll(fd: fd, data: response)
    }
}
