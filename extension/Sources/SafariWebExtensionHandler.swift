import Foundation
import NeatSafariCore
import SafariServices

/// The Safari Web Extension's native half. Safari only delivers
/// runtime.sendNativeMessage() here after the user invokes the extension. The
/// handler reads the app-group control descriptor and forwards a tiny JSON API
/// call to the app's per-launch loopback server. It deliberately bypasses any
/// system HTTP proxy: with Enhanced HTTPS on, the proxy belongs to our own app.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        guard let item = context.inputItems.first as? NSExtensionItem,
              let message = item.userInfo?[SFExtensionMessageKey] as? [String: Any],
              let kind = message["kind"] as? String, kind == "api",
              let action = message["request"] as? String else {
            respond(context, ["ok": false, "error": "bad_request"])
            return
        }

        let endpoint: String
        let method: String
        switch action {
        case "state":
            endpoint = "/v1/state"
            method = "GET"
        case "enqueue":
            endpoint = "/v1/enqueue"
            method = "POST"
        case "lease":
            endpoint = "/v1/lease"
            method = "POST"
        case "open":
            endpoint = "/v1/ui/open"
            method = "POST"
        default:
            respond(context, ["ok": false, "error": "unknown_request"])
            return
        }

        guard let descriptor = NeatSafariShared.readControlDescriptor(),
              let port = (descriptor["port"] as? NSNumber)?.intValue,
              port > 0, port < 65536,
              let token = descriptor["token"] as? String, !token.isEmpty else {
            respond(context, ["ok": false, "error": "native_unavailable"])
            return
        }

        guard let url = URL(string: "http://127.0.0.1:\(port)\(endpoint)") else {
            respond(context, ["ok": false, "error": "native_unavailable"])
            return
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if method == "POST" {
            let body = message["body"] as? [String: Any] ?? [:]
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }

        let configuration = URLSessionConfiguration.ephemeral
        // Never route this request through the app's own system proxy. Explicit
        // zeroes also override a proxy set by another app (for example Pipe).
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0,
            "HTTPSEnable": 0,
            "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0,
            "ProxyAutoDiscoveryEnable": 0
        ]
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 5

        let session = URLSession(configuration: configuration)
        let task = session.dataTask(with: request) { [weak context] data, response, error in
            defer { session.finishTasksAndInvalidate() }
            guard let context, error == nil,
                  let data,
                  let http = response as? HTTPURLResponse,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                self.respond(context, ["ok": false, "error": "native_unavailable"])
                return
            }
            if http.statusCode == 401 {
                self.respond(context, ["ok": false, "error": "unauthorized"])
            } else {
                self.respond(context, object)
            }
        }
        task.resume()
    }

    private func respond(_ context: NSExtensionContext?, _ object: [String: Any]) {
        guard let context else { return }
        let item = NSExtensionItem()
        item.userInfo = [SFExtensionMessageKey: object]
        context.completeRequest(returningItems: [item], completionHandler: nil)
    }
}
