import XCTest
@testable import NeatSafariCore

final class CoreTests: XCTestCase {
    func testParsesRequestAndHeaderValues() {
        let raw = "GET /file.zip?token=1 HTTP/1.1\r\nHost: Example.com:443\r\nX-Test: one\r\nx-test: two\r\n\r\n"
        let head = HTTPHead(parsedHeaderText: raw.replacingOccurrences(of: "\r\n\r\n", with: ""))!
        XCTAssertEqual(head.requestMethod, "GET")
        XCTAssertEqual(head.requestTarget, "/file.zip?token=1")
        XCTAssertEqual(head.value(for: "X-TEST"), "one, two")
        XCTAssertFalse(head.isResponse)
    }

    func testHeaderEndAndStatus() {
        let data = Data("HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Length: 12\r\n\r\nbody".utf8)
        XCTAssertEqual(HTTPHead.headerEnd(in: data), data.count - 4)
        let head = HTTPHead(headerData: data)!
        XCTAssertEqual(head.statusCode, 200)
        XCTAssertEqual(head.contentLength, 12)
        XCTAssertEqual(head.contentType, "application/zip")
    }

    func testSerializationReplacesAndRemovesCaseInsensitively() {
        let h = HTTPHead(parsedHeaderText: "HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nContent-Type: text/html\r\nSet-Cookie: a=b\r\n")!
        let s = h.serialized(overrides: ["connection": "close"], removing: ["SET-COOKIE"])
        XCTAssertTrue(s.contains("Connection: close"))
        XCTAssertFalse(s.lowercased().contains("set-cookie"))
        XCTAssertFalse(s.contains("keep-alive"))
        XCTAssertTrue(s.hasSuffix("\r\n\r\n"))
    }

    func testDownloadClassification() {
        let zip = URL(string: "https://example.com/a/file.zip")!
        XCTAssertTrue(DownloadPolicies.isDownloadResponse(url: zip, headers: ["Content-Type": "application/zip"]))
        XCTAssertFalse(DownloadPolicies.isDownloadResponse(url: zip, headers: ["Content-Type": "text/html; charset=utf-8"]))
        XCTAssertTrue(DownloadPolicies.isDownloadResponse(url: URL(string: "https://x.test/get?id=1")!, headers: ["content-disposition": "attachment; filename=photo.jpg"]))
        XCTAssertTrue(DownloadPolicies.isDownloadResponse(url: URL(string: "https://x.test/object")!, headers: ["Content-Type": "application/octet-stream"]))
        XCTAssertFalse(DownloadPolicies.isDownloadResponse(url: URL(string: "https://x.test/app.js")!, headers: ["Content-Type": "application/javascript"]))
        XCTAssertFalse(DownloadPolicies.isLikelyDownloadURL(URL(string: "https://example.com/doc.html")!))
        XCTAssertTrue(DownloadPolicies.isLikelyDownloadURL(zip))
    }

    func testContentDispositionFilenames() {
        XCTAssertEqual(DownloadPolicies.filename(fromContentDisposition: "attachment; filename=\"report 2026.zip\""), "report 2026.zip")
        XCTAssertEqual(DownloadPolicies.filename(fromContentDisposition: "attachment; filename*=UTF-8''%E6%B8%AC%E8%A9%A6.zip"), "測試.zip")
        XCTAssertEqual(DownloadPolicies.filename(fromContentDisposition: "attachment; filename=\"../evil.zip\""), ".._evil.zip")
        XCTAssertEqual(DownloadPolicies.safeFilename(url: URL(string: "https://x.test/%E8%B3%87%E6%96%99.pdf")!, contentDisposition: nil), "資料.pdf")
    }

    func testLeaseIsSingleUseAndExpires() {
        let now = Date(timeIntervalSince1970: 1_000)
        let store = LeaseStore(ttl: 5)
        let lease = store.issue(host: "Example.COM:8443", now: now)!
        XCTAssertEqual(lease.host, "example.com")
        XCTAssertEqual(store.activeHosts(now: now.addingTimeInterval(1)), ["example.com"])
        XCTAssertNotNil(store.consume(host: "example.com", now: now.addingTimeInterval(2)))
        XCTAssertFalse(store.isActive(host: "example.com", now: now.addingTimeInterval(2)))
        _ = store.issue(host: "other.test", now: now)!
        XCTAssertFalse(store.isActive(host: "other.test", now: now.addingTimeInterval(6)))
        XCTAssertNil(store.consume(host: "other.test", now: now.addingTimeInterval(6)))
        _ = store.issue(host: "third.test", now: now)!
        XCTAssertNotNil(store.consume(host: "third.test", now: now.addingTimeInterval(4)))
    }

    func testLeaseIssueRefreshesSameHost() {
        let now = Date(timeIntervalSince1970: 2_000)
        let store = LeaseStore(ttl: 6)
        let a = store.issue(host: "a.test", now: now)!
        let b = store.issue(host: "a.test", now: now.addingTimeInterval(1))!
        XCTAssertEqual(a.id, b.id, "refreshing an existing host keeps the same lease id")
        XCTAssertEqual(b.expiresAt, now.addingTimeInterval(7))
        XCTAssertEqual(store.activeHosts(now: now.addingTimeInterval(1)).count, 1)
    }

    func testParseNetworkServicesAndProxy() {
        let services = NetworkSetupParser.parseServices("An asterisk (*) denotes that a network service is disabled.\nWi-Fi\n* Bluetooth PAN\nThunderbolt Bridge\n")
        XCTAssertEqual(services, ["Wi-Fi", "Thunderbolt Bridge"])
        XCTAssertEqual(NetworkSetupParser.parseProxy("Enabled: Yes\nServer: 127.0.0.1\nPort: 8080\nAuthenticated Proxy Enabled: 0\n"),
                       ProxyEndpointState(enabled: true, server: "127.0.0.1", port: 8080, authenticated: false))
        XCTAssertEqual(NetworkSetupParser.parseProxy("Enabled: No\nServer: \nPort: 0\nAuthenticated Proxy Enabled: 0\n"),
                       ProxyEndpointState(enabled: false, server: "", port: 0, authenticated: false))
        XCTAssertNil(NetworkSetupParser.parseProxy("unexpected output"))
    }

    func testParseProxyBypassDomains() {
        XCTAssertEqual(NetworkSetupParser.parseBypassDomains("There aren't any bypass domains set up on this computer.\n"), [])
        XCTAssertEqual(NetworkSetupParser.parseBypassDomains("\n*.local\n169.254/16\n"), ["*.local", "169.254/16"])
    }

    func testSystemProxySnapshotCodableRoundTrip() throws {
        let snapshot = SystemProxySnapshot(createdAt: Date(timeIntervalSince1970: 42), services: [
            NetworkServiceProxyState(name: "Wi-Fi",
                                     web: ProxyEndpointState(enabled: false, server: "", port: 0),
                                     secure: ProxyEndpointState(enabled: true, server: "127.0.0.1", port: 8080),
                                     bypassDomains: ["*.local"]),
        ])
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let restored = try decoder.decode(SystemProxySnapshot.self, from: try encoder.encode(snapshot))
        XCTAssertEqual(restored, snapshot)
    }

    func testLeaseHostNormalizationEdges() {
        XCTAssertEqual(LeaseStore.normalizeHost(" Example.COM. "), "example.com")
        XCTAssertEqual(LeaseStore.normalizeHost("example.com:443"), "example.com")
        XCTAssertEqual(LeaseStore.normalizeHost("localhost:8080"), "localhost")
    }
}
