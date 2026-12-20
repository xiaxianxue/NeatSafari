import Foundation
import NeatSafariCore

struct DownloadCandidate {
    let url: URL
    let requestHeaders: [String: String]
    let suggestedFilename: String
    let contentLength: Int?
    let source: String
}

/// Loopback HTTP proxy. A CONNECT is only decrypted while its host has a
/// one-shot lease; every other tunnel is copied byte-for-byte without inspection.
final class TinyHTTPSProxy {
    private let leases: LeaseStore
    private let ca: CertificateAuthority
    private var listenerFD: Int32 = -1
    private var acceptThread: Thread?
    private let stateLock = NSLock()
    private var running = false
    private var blindTunnels: [String: Set<Int32>] = [:]

    private(set) var port: UInt16 = 0
    /// Returns true only if a download engine accepted the candidate. Returning
    /// false or nil makes the proxy relay the original response (fail open).
    var onCandidate: ((DownloadCandidate) -> Bool)?
    var onLeaseChanged: (() -> Void)?
    var onLog: ((String) -> Void)?

    init(leases: LeaseStore, ca: CertificateAuthority) {
        self.leases = leases
        self.ca = ca
    }

    var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return running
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
        guard listen(fd, 128) == 0 else {
            let e = errno; close(fd); throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        port = UInt16(bigEndian: bound.sin_port)
        listenerFD = fd
        stateLock.lock(); running = true; stateLock.unlock()

        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.name = "neatsafari.proxy.accept"
        thread.start()
        acceptThread = thread
        log("Proxy listening on 127.0.0.1:\(port)")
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

    private func log(_ message: String) {
        onLog?(message)
    }

    private func registerBlindTunnel(host: String, fds: [Int32]) {
        stateLock.lock()
        var set = blindTunnels[host] ?? []
        for fd in fds where fd >= 0 { set.insert(fd) }
        blindTunnels[host] = set
        stateLock.unlock()
    }

    private func unregisterBlindTunnel(host: String, fds: [Int32]) {
        stateLock.lock()
        if var set = blindTunnels[host] {
            for fd in fds { set.remove(fd) }
            if set.isEmpty { blindTunnels.removeValue(forKey: host) } else { blindTunnels[host] = set }
        }
        stateLock.unlock()
    }

    /// Makes existing uninspected CONNECT tunnels for this host reconnect so the
    /// next attempt sees the freshly issued lease. Only shutdown(), never close()
    /// here: the relay threads still own those descriptors.
    func invalidateTunnels(forHost host: String) {
        let normalized = host.lowercased()
        stateLock.lock()
        let fds = blindTunnels[normalized] ?? []
        stateLock.unlock()
        for fd in fds { _ = shutdown(fd, SHUT_RDWR) }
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
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(client)
            }
        }
    }

    // MARK: Per-connection entry points

    private func handleClient(_ fd: Int32) {
        setSocketTimeouts(fd: fd, seconds: 20)
        do {
            guard let (head, leftover) = try readInitialRequest(fd: fd) else {
                close(fd); return
            }
            log("Proxy \(head.requestMethod ?? "?") \(head.requestTarget ?? "?")")
            if head.requestMethod?.uppercased() == "CONNECT" {
                handleConnect(fd: fd, head: head, leftover: leftover)
            } else {
                handlePlainHTTP(fd: fd, head: head, leftover: leftover)
            }
        } catch {
            log("Proxy client read failed: \(error.localizedDescription)")
            close(fd)
        }
    }

    private func handleConnect(fd: Int32, head: HTTPHead, leftover: Data) {
        guard let target = head.requestTarget, let (host, port) = parseAuthority(target) else {
            try? sendAll(fd: fd, data: Data("HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8))
            close(fd); return
        }
        if !leases.isActive(host: host) {
            blindTunnel(clientFD: fd, host: host, port: port, leftover: leftover)
            return
        }

        // TLS starts only after the browser receives the CONNECT 200.
        do { try sendAll(fd: fd, data: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)) }
        catch { close(fd); return }

        let tls: TLSChannel
        do { tls = try TLSChannel(fd: fd, role: .serverSide) }
        catch { log("TLS context failed: \(error.localizedDescription)"); close(fd); return }
        defer { tls.close() }

        do {
            let identity = try ca.identity(forHost: host)
            try tls.handshakeServer(identity: identity)
            let reader = BufferedChannel(channel: tls)
            let request = try reader.readHead()
            try processInspectableRequest(request: request, reader: reader, client: tls, host: host, port: port)
        } catch {
            log("MITM failed for \(host): \(error.localizedDescription)")
        }
    }

    private func blindTunnel(clientFD: Int32, host: String, port: Int, leftover: Data) {
        guard let upstream = connectTCP(host: host, port: port) else {
            try? sendAll(fd: clientFD, data: Data("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8))
            close(clientFD); return
        }
        let trackedFDs = [clientFD, upstream]
        registerBlindTunnel(host: host, fds: trackedFDs)
        defer { unregisterBlindTunnel(host: host, fds: trackedFDs) }
        do { try sendAll(fd: clientFD, data: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)) }
        catch { close(clientFD); close(upstream); return }
        if !leftover.isEmpty { try? sendAll(fd: upstream, data: leftover) }
        relay(clientFD: clientFD, upstreamFD: upstream)
        close(clientFD); close(upstream)
    }

    private func handlePlainHTTP(fd: Int32, head: HTTPHead, leftover: Data) {
        // Safari uses the HTTP proxy for http:// URLs. Absolute-form request targets
        // are accepted. HTTPS is handled through CONNECT above.
        guard let absolute = head.requestTarget.flatMap({ URL(string: $0) }),
              let scheme = absolute.scheme?.lowercased(), scheme == "http",
              let host = absolute.host else {
            try? sendAll(fd: fd, data: Data("HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8))
            close(fd); return
        }
        let port = absolute.port ?? 80
        let channel = PlainSocketChannel(fd: fd)
        defer { channel.close() }
        let reader = BufferedChannel(channel: channel, prefetched: leftover)
        if leases.isActive(host: host) {
            do { try processInspectableRequest(request: head, reader: reader, client: channel, host: host, port: port, scheme: "http") }
            catch { log("HTTP inspection failed: \(error.localizedDescription)") }
            return
        }
        // Plain HTTP without a lease is forwarded directly, not decrypted (it is already plaintext).
        guard let upFD = connectTCP(host: host, port: port) else {
            try? channel.writeAll(Data("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8))
            return
        }
        let upstream = PlainSocketChannel(fd: upFD)
        defer { upstream.close() }
        do {
            try upstream.writeAll(Data(originFormHead(head, url: absolute).utf8))
            let upReader = BufferedChannel(channel: upstream)
            var response = try upReader.readHead()
            while response.isInformational { response = try upReader.readHead() }
            try channel.writeAll(Data(response.serialized(overrides: ["connection": "close"], removing: ["keep-alive"]).utf8))
            let bytes = response.contentLength ?? 0
            _ = try upReader.copyBody(contentLength: head.requestMethod == "HEAD" ? 0 : bytes, to: channel)
        } catch { log("HTTP forwarding failed: \(error.localizedDescription)") }
    }

    // MARK: Inspecting a leased request

    private func processInspectableRequest(request: HTTPHead, reader: BufferedChannel, client: ByteChannel,
                                           host: String, port: Int, scheme: String = "https") throws {
        guard let method = request.requestMethod?.uppercased(), method == "GET" || method == "HEAD" else {
            try client.writeAll(Data("HTTP/1.1 405 Method Not Allowed\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8))
            return
        }
        let target = request.requestTarget ?? "/"
        guard let url = makeURL(scheme: scheme, host: host, port: port, target: target) else {
            try client.writeAll(Data("HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8))
            return
        }

        guard let upFD = connectTCP(host: host, port: port) else {
            try client.writeAll(Data("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8))
            return
        }
        let upstream: ByteChannel
        if scheme == "https" {
            let tls = try TLSChannel(fd: upFD, role: .clientSide)
            try tls.handshakeClient(hostname: host)
            upstream = tls
        } else {
            upstream = PlainSocketChannel(fd: upFD)
        }
        defer { upstream.close() }

        let forward = originFormHead(request, url: url, hostHeader: hostHeader(host, port, scheme: scheme))
        try upstream.writeAll(Data(forward.utf8))

        let upReader = BufferedChannel(channel: upstream)
        var response = try upReader.readHead()
        while response.isInformational { response = try upReader.readHead() }
        let headers = response.headerDictionary
        let isNavigation = isNavigationRequest(request)

        // Only a top-level/document navigation may turn into a download.
        // Subresources on a leased host (images, scripts, video fragments) are
        // always relayed untouched, and never consume the navigation's lease.
        if isNavigation, DownloadPolicies.isDownloadResponse(url: url, headers: headers) {
            let filename = DownloadPolicies.safeFilename(url: url, contentDisposition: headers["content-disposition"])
            var pass: [String: String] = [:]
            for key in ["cookie", "user-agent", "referer", "origin", "accept-language", "authorization", "accept"] {
                if let value = request.value(for: key) { pass[key] = value }
            }
            let candidate = DownloadCandidate(url: url, requestHeaders: pass, suggestedFilename: filename,
                                              contentLength: response.contentLength, source: "https-inspection")
            if onCandidate?(candidate) == true {
                log("Download accepted: \(url.host ?? "")/\(filename)")
                try? client.writeAll(Data("HTTP/1.1 204 No Content\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8))
                _ = leases.consume(host: host)
                onLeaseChanged?()
                return
            }
            log("Candidate declined; relaying \(url.host ?? "")/\(filename)")
        }

        // A redirect from the clicked URL continues the chain. Keep or move the
        // lease to the redirect host (again, in memory only) so the final response
        // can be inspected once; otherwise consume the lease after this response.
        var keepLease = false
        let code = response.statusCode ?? 0
        if isNavigation, (300..<400).contains(code), let loc = response.value(for: "location"),
           let next = URL(string: loc, relativeTo: url)?.absoluteURL,
           let nextHost = next.host?.lowercased(), !nextHost.isEmpty {
            if nextHost == host {
                _ = leases.issue(host: host)
                keepLease = true
                onLeaseChanged?()
            } else if isAllowedHostname(nextHost) {
                _ = leases.issue(host: nextHost)
                _ = leases.consume(host: host)
                keepLease = true
                log("Redirect lease moved to \(nextHost)")
                onLeaseChanged?()
            }
        }

        let responseText = response.serialized(overrides: ["connection": "close"], removing: ["keep-alive"])
        try client.writeAll(Data(responseText.utf8))
        let bodyLength = (method == "HEAD" || code == 204 || code == 304) ? 0 : response.contentLength
        _ = try upReader.copyBody(contentLength: bodyLength, to: client)

        if isNavigation && !keepLease {
            _ = leases.consume(host: host)
            onLeaseChanged?()
        }
    }

    private func isNavigationRequest(_ request: HTTPHead) -> Bool {
        if let dest = request.value(for: "sec-fetch-dest")?.lowercased() {
            return dest == "document" || dest == "iframe" || dest == "frame"
        }
        return request.value(for: "accept")?.lowercased().contains("text/html") ?? false
    }

    // MARK: Headers and URL helpers

    private func hostHeader(_ host: String, _ port: Int, scheme: String) -> String {
        let defaultPort = scheme == "https" ? 443 : 80
        return port == defaultPort ? host : "\(host):\(port)"
    }

    private func originFormHead(_ head: HTTPHead, url: URL, hostHeader: String? = nil) -> String {
        var text = head.serialized(overrides: ["connection": "close", "host": hostHeader ?? url.host ?? ""],
                                   removing: ["proxy-connection", "proxy-authorization", "keep-alive"])
        guard let method = head.requestMethod else { return text }
        let target = url.path.isEmpty ? "/" : url.path + (url.query.map { "?" + $0 } ?? "")
        let parts = text.components(separatedBy: "\r\n")
        if !parts.isEmpty {
            let tail = Array(parts.dropFirst()).joined(separator: "\r\n")
            text = "\(method) \(target) HTTP/1.1" + (tail.isEmpty ? "" : "\r\n" + tail)
        }
        return text
    }

    private func makeURL(scheme: String, host: String, port: Int, target: String) -> URL? {
        if let absolute = URL(string: target), absolute.scheme != nil { return absolute }
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = host
        comps.port = (scheme == "https" && port == 443) || (scheme == "http" && port == 80) ? nil : port
        let pieces = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        comps.percentEncodedPath = String(pieces[0]).isEmpty ? "/" : String(pieces[0])
        if pieces.count > 1 { comps.percentEncodedQuery = String(pieces[1]) }
        return comps.url
    }

    private func isAllowedHostname(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        return host.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-").contains($0) }
    }

    private func parseAuthority(_ raw: String) -> (String, Int)? {
        if raw.hasPrefix("[") { return nil } // IPv6 literals are not in v1's hostname lease model.
        let parts = raw.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first else { return nil }
        let host = String(first).lowercased()
        guard isAllowedHostname(host) else { return nil }
        let port = parts.count > 1 ? (Int(parts[1]) ?? 0) : 443
        guard port > 0, port <= 65535 else { return nil }
        return (host, port)
    }

    private func readInitialRequest(fd: Int32) throws -> (HTTPHead, Data)? {
        var buffer = Data()
        while true {
            if let end = HTTPHead.headerEnd(in: buffer) {
                let headerBytes = Data(buffer.prefix(end))
                let rest = Data(buffer.dropFirst(end))
                guard let head = HTTPHead(headerData: headerBytes) else { throw TLSChannelError.eof }
                return (head, rest)
            }
            if buffer.count > 128 * 1024 { throw TLSChannelError.eof }
            let capacity = 16 * 1024
            var chunk = Data(count: capacity)
            let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress!, capacity, 0) }
            if n > 0 { buffer.append(chunk.prefix(n)) }
            else if n == 0 { return nil }
            else if errno == EINTR { continue }
            else if errno == EAGAIN || errno == EWOULDBLOCK { throw TLSChannelError.timedOut }
            else { throw TLSChannelError.io(errno) }
        }
    }

    // MARK: TCP helpers

    private func connectTCP(host: String, port: Int) -> Int32? {
        var hints = addrinfo()
        hints.ai_flags = 0
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, String(port), &hints, &result)
        guard rc == 0, let first = result else { return nil }
        defer { freeaddrinfo(first) }
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let ai = cursor {
            let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
            if fd >= 0 {
                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                let outcome = connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen)
                var ok = outcome == 0
                if !ok && errno == EINPROGRESS {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&pfd, 1, 12_000) > 0 {
                        var soError: Int32 = 0
                        var soLen = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen)
                        ok = soError == 0
                    }
                }
                if ok {
                    _ = fcntl(fd, F_SETFL, flags)
                    setSocketTimeouts(fd: fd, seconds: 30)
                    return fd
                }
                close(fd)
            }
            cursor = ai.pointee.ai_next
        }
        return nil
    }

    private func relay(clientFD: Int32, upstreamFD: Int32) {
        var openA = true, openB = true
        var pfd = [pollfd(), pollfd()]
        while openA || openB {
            pfd[0] = pollfd(fd: clientFD, events: Int16(openA ? POLLIN : 0), revents: 0)
            pfd[1] = pollfd(fd: upstreamFD, events: Int16(openB ? POLLIN : 0), revents: 0)
            let rc = poll(&pfd, 2, 60_000)
            if rc <= 0 { if rc < 0 && errno == EINTR { continue }; break }
            if openA && (pfd[0].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                if !relayChunk(from: clientFD, to: upstreamFD) { openA = false; shutdown(upstreamFD, SHUT_WR) }
            }
            if openB && (pfd[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                if !relayChunk(from: upstreamFD, to: clientFD) { openB = false; shutdown(clientFD, SHUT_WR) }
            }
        }
    }

    private func relayChunk(from: Int32, to: Int32) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        let n = recv(from, &buffer, buffer.count, 0)
        if n > 0 {
            do { try sendAll(fd: to, data: Data(buffer[0..<n])); return true }
            catch { return false }
        }
        return false
    }
}

