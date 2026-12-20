import Foundation
import NeatSafariCore
import Security

enum TLSChannelError: LocalizedError {
    case contextCreation
    case contextSetup(String, OSStatus)
    case handshake(OSStatus)
    case trustFailed(String)
    case io(OSStatus)
    case readFailed(OSStatus)
    case writeFailed(OSStatus)
    case timedOut
    case eof

    var errorDescription: String? {
        switch self {
        case .contextCreation: return "Could not create a TLS context."
        case .contextSetup(let step, let status): return "TLS setup failed at \(step) (OSStatus \(status))."
        case .handshake(let status): return "TLS handshake failed (OSStatus \(status))."
        case .trustFailed(let reason): return "The origin certificate was rejected: \(reason)"
        case .io(let status): return "TLS I/O failed (OSStatus \(status))."
        case .readFailed(let status): return "TLS read failed (OSStatus \(status))."
        case .writeFailed(let status): return "TLS write failed (OSStatus \(status))."
        case .timedOut: return "TLS connection timed out."
        case .eof: return "The connection was closed before a complete HTTP head arrived."
        }
    }
}

protocol ByteChannel: AnyObject {
    func readSome(max: Int) throws -> Data
    func writeAll(_ data: Data) throws
    func close()
}

/// A blocking TLS transport over an already-connected TCP socket.
/// SecureTransport is used because Network.framework has no public way to
/// begin TLS after an HTTP CONNECT handshake on the same connection.
final class TLSChannel: ByteChannel {
    private let context: SSLContext
    private let fd: Int32
    private var closed = false
    private var socketReadTimedOut = false

    init(fd: Int32, role: SSLProtocolSide) throws {
        guard let ctx = SSLCreateContext(nil, role, .streamType) else { throw TLSChannelError.contextCreation }
        context = ctx
        self.fd = fd

        let pointer = Unmanaged.passUnretained(self).toOpaque()
        let connectionStatus = SSLSetConnection(ctx, pointer)
        guard connectionStatus == errSecSuccess else { throw TLSChannelError.contextSetup("SSLSetConnection", connectionStatus) }
        let ioStatus = SSLSetIOFuncs(ctx, tlsReadCallback, tlsWriteCallback)
        guard ioStatus == errSecSuccess else { throw TLSChannelError.contextSetup("SSLSetIOFuncs", ioStatus) }
        let versionStatus = SSLSetProtocolVersionMin(ctx, .tlsProtocol12)
        guard versionStatus == errSecSuccess else { throw TLSChannelError.contextSetup("SSLSetProtocolVersionMin", versionStatus) }
        let alpnStatus = SSLSetALPNProtocols(ctx, ["http/1.1"] as NSArray)
        guard alpnStatus == errSecSuccess else { throw TLSChannelError.contextSetup("SSLSetALPNProtocols", alpnStatus) }
    }

    /// Server side after CONNECT: completes the handshake with our per-host cert.
    func handshakeServer(identity: SecIdentity) throws {
        let status = SSLSetCertificate(context, [identity] as CFArray)
        guard status == errSecSuccess else { throw TLSChannelError.contextSetup("SSLSetCertificate", status) }
        let result = SSLHandshake(context)
        guard result == errSecSuccess else { throw TLSChannelError.handshake(result) }
    }

    /// Client side toward the origin. Validates the origin chain and hostname.
    func handshakeClient(hostname: String) throws {
        let peerStatus = hostname.withCString { SSLSetPeerDomainName(context, $0, strlen($0)) }
        guard peerStatus == errSecSuccess else { throw TLSChannelError.handshake(peerStatus) }
        // Stop at the server certificate so the trust check can be done explicitly.
        _ = SSLSetSessionOption(context, .breakOnServerAuth, true)
        var result = SSLHandshake(context)
        if result == errSSLPeerAuthCompleted {
            var trust: SecTrust?
            let copyStatus = SSLCopyPeerTrust(context, &trust)
            if copyStatus != errSecSuccess || trust == nil {
                throw TLSChannelError.trustFailed("no peer trust (OSStatus \(copyStatus))")
            }
            let policy = SecPolicyCreateSSL(true, hostname as CFString)
            SecTrustSetPolicies(trust!, [policy] as CFArray)
            var error: CFError?
            let ok = SecTrustEvaluateWithError(trust!, &error)
            if !ok {
                throw TLSChannelError.trustFailed((error as Error?)?.localizedDescription ?? "unknown")
            }
            result = SSLHandshake(context)
        }
        guard result == errSecSuccess else { throw TLSChannelError.handshake(result) }
    }

    func readSome(max: Int) throws -> Data {
        guard max > 0 else { return Data() }
        var zeroProgressCalls = 0
        while true {
            var buffer = Data(count: max)
            var got = 0
            socketReadTimedOut = false
            let status = buffer.withUnsafeMutableBytes { raw -> OSStatus in
                SSLRead(context, raw.baseAddress!, max, &got)
            }
            switch status {
            case errSecSuccess:
                if got == 0 { throw TLSChannelError.timedOut }
                return buffer.prefix(got)
            case errSSLWouldBlock:
                if got > 0 { return buffer.prefix(got) }
                if socketReadTimedOut { throw TLSChannelError.timedOut }
                zeroProgressCalls += 1
                if zeroProgressCalls > 32 { throw TLSChannelError.timedOut }
                continue
            case errSSLClosedGraceful, errSSLClosedNoNotify, errSSLConnectionRefused:
                if got > 0 { return buffer.prefix(got) }
                return Data()
            default:
                if got > 0 { return buffer.prefix(got) }
                throw TLSChannelError.readFailed(status)
            }
        }
    }

    func writeAll(_ data: Data) throws {
        var offset = 0
        while offset < data.count {
            var written = 0
            let status = data.withUnsafeBytes { raw -> OSStatus in
                SSLWrite(context, raw.baseAddress!.advanced(by: offset), data.count - offset, &written)
            }
            if written > 0 { offset += written }
            if status == errSecSuccess { continue }
            if status == errSSLWouldBlock, written > 0 { continue }
            throw TLSChannelError.writeFailed(status)
        }
    }

    func close() {
        if closed { return }
        closed = true
        _ = SSLClose(context)
        Darwin.close(fd)
    }

    fileprivate func readFromSocket(_ destination: UnsafeMutableRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
        let requested = length.pointee
        if requested <= 0 { length.pointee = 0; return errSecSuccess }
        let n = recv(fd, destination, requested, 0)
        if n > 0 {
            length.pointee = n
            socketReadTimedOut = false
            return n < requested ? errSSLWouldBlock : errSecSuccess
        }
        if n == 0 { length.pointee = 0; return errSSLClosedGraceful }
        if errno == EAGAIN || errno == EWOULDBLOCK {
            length.pointee = 0
            socketReadTimedOut = true
            return errSSLWouldBlock
        }
        return errSSLInternal
    }

    fileprivate func writeToSocket(_ source: UnsafeRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
        let requested = length.pointee
        let n = send(fd, source, requested, 0)
        if n >= 0 {
            length.pointee = n
            return n < requested ? errSSLWouldBlock : errSecSuccess
        }
        if errno == EAGAIN || errno == EWOULDBLOCK { length.pointee = 0; return errSSLWouldBlock }
        return errSSLInternal
    }
}

private func tlsReadCallback(_ connection: SSLConnectionRef, _ data: UnsafeMutableRawPointer, _ dataLength: UnsafeMutablePointer<Int>) -> OSStatus {
    let channel = Unmanaged<TLSChannel>.fromOpaque(connection).takeUnretainedValue()
    return channel.readFromSocket(data, dataLength)
}

private func tlsWriteCallback(_ connection: SSLConnectionRef, _ data: UnsafeRawPointer, _ dataLength: UnsafeMutablePointer<Int>) -> OSStatus {
    let channel = Unmanaged<TLSChannel>.fromOpaque(connection).takeUnretainedValue()
    return channel.writeToSocket(data, dataLength)
}

/// A plain TCP channel used by the HTTP (non-CONNECT) forwarding path.
final class PlainSocketChannel: ByteChannel {
    let fd: Int32
    private var closed = false

    init(fd: Int32) {
        self.fd = fd
    }

    func readSome(max: Int) throws -> Data {
        var buffer = Data(count: max)
        let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress!, max, 0) }
        if n > 0 { return buffer.prefix(n) }
        if n == 0 { return Data() }
        if errno == EAGAIN || errno == EWOULDBLOCK { throw TLSChannelError.timedOut }
        throw TLSChannelError.io(errno)
    }

    func writeAll(_ data: Data) throws {
        try sendAll(fd: fd, data: data)
    }

    func close() {
        if closed { return }
        closed = true
        Darwin.close(fd)
    }
}

/// Buffered head reader that preserves any read-ahead bytes for body streaming.
final class BufferedChannel {
    let channel: ByteChannel
    private(set) var buffer: Data

    init(channel: ByteChannel, prefetched: Data = Data()) {
        self.channel = channel
        self.buffer = prefetched
    }

    func readHead(limit: Int = 128 * 1024) throws -> HTTPHead {
        while true {
            if let end = HTTPHead.headerEnd(in: buffer) {
                let headBytes = Data(buffer.prefix(end))
                buffer.removeFirst(end)
                guard let head = HTTPHead(headerData: headBytes) else { throw TLSChannelError.eof }
                return head
            }
            if buffer.count > limit { throw TLSChannelError.eof }
            let more = try channel.readSome(max: 16 * 1024)
            if more.isEmpty { throw TLSChannelError.eof }
            buffer.append(more)
        }
    }

    func takeBuffered(_ max: Int) -> Data {
        let take = min(max, buffer.count)
        let out = Data(buffer.prefix(take))
        buffer.removeFirst(take)
        return out
    }

    /// Streams exactly Content-Length bytes, if present. Returns the bytes actually sent.
    func copyBody(contentLength: Int?, to destination: ByteChannel) throws -> Int {
        if let length = contentLength {
            var sent = 0
            while sent < length {
                if buffer.isEmpty {
                    let more = try channel.readSome(max: min(16 * 1024, length - sent))
                    if more.isEmpty { break }
                    buffer.append(more)
                }
                let piece = takeBuffered(min(buffer.count, length - sent))
                try destination.writeAll(piece)
                sent += piece.count
            }
            return sent
        }
        var sent = 0
        while true {
            if buffer.isEmpty {
                let more = try channel.readSome(max: 32 * 1024)
                if more.isEmpty { break }
                buffer.append(more)
            }
            let piece = takeBuffered(buffer.count)
            try destination.writeAll(piece)
            sent += piece.count
        }
        return sent
    }
}

func setSocketTimeouts(fd: Int32, seconds: Int = 20) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
}

func sendAll(fd: Int32, data: Data) throws {
    var offset = 0
    while offset < data.count {
        let n = data.withUnsafeBytes { send(fd, $0.baseAddress!.advanced(by: offset), data.count - offset, 0) }
        if n > 0 { offset += n; continue }
        if n < 0 && errno == EINTR { continue }
        throw TLSChannelError.io(errno)
    }
}