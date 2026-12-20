import Foundation
import NeatSafariCore
import Combine

enum DownloadState: String, Codable, Sendable {
    case queued, downloading, completed, failed, cancelled
}

struct DownloadRecord: Codable, Identifiable, Sendable {
    var id: UUID
    var url: String
    var filename: String
    var host: String
    var state: DownloadState
    var receivedBytes: Int64
    var totalBytes: Int64?
    var destinationPath: String?
    var errorMessage: String?
    var createdAt: Date
    var updatedAt: Date
    var source: String

    var progress: Double {
        guard let total = totalBytes, total > 0 else { return 0 }
        return min(1, max(0, Double(receivedBytes) / Double(total)))
    }

    var isActive: Bool { state == .queued || state == .downloading }
}

/// Native URLSession downloader. It never uses the system proxy (the proxy is for
/// Safari only), so retries after a 204 handoff go straight to the origin server.
final class DownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var records: [DownloadRecord] = []

    private var session: URLSession!
    private let lock = NSLock()
    private var idByTask: [Int: UUID] = [:]
    private var taskByID: [UUID: URLSessionDownloadTask] = [:]
    private let recordsURL: URL
    private let progressLock = NSLock()
    private var lastProgressUI: [UUID: Date] = [:]

    init(supportDirectory: URL) {
        self.recordsURL = supportDirectory.appendingPathComponent("downloads.json")
        super.init()
        loadRecords()
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 86400
        config.httpMaximumConnectionsPerHost = 4
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    var downloadDirectory: URL {
        let base = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        if !FileManager.default.fileExists(atPath: base.path) {
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }
        return base
    }

    private func loadRecords() {
        guard let data = try? Data(contentsOf: recordsURL),
              var loaded = try? JSONDecoder().decode([DownloadRecord].self, from: data) else { return }
        var changed = false
        for i in loaded.indices where loaded[i].isActive {
            loaded[i].state = .failed
            loaded[i].errorMessage = "Interrupted by a previous session"
            loaded[i].updatedAt = Date()
            changed = true
        }
        records = loaded
        if changed { saveRecords() }
    }

    private func saveRecords() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.saveRecords() }
            return
        }
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: recordsURL, options: .atomic)
        }
    }

    private func onMain<T>(_ body: () -> T) -> T {
        if Thread.isMainThread { return body() }
        return DispatchQueue.main.sync(execute: body)
    }

    private func taskID(for task: URLSessionTask) -> UUID? {
        lock.lock(); defer { lock.unlock() }
        return idByTask[task.taskIdentifier]
    }

    // MARK: Enqueue

    /// Called by the proxy callback and by the extension control API.
    /// The returned record is non-nil only when a URLSession task was started.
    @discardableResult
    func enqueue(url: URL, filename: String? = nil, headers: [String: String] = [:],
                 contentLength: Int? = nil, source: String = "extension") -> DownloadRecord? {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return nil }
        let resolvedName = filename.flatMap { $0.isEmpty ? nil : $0 }
            ?? DownloadPolicies.safeFilename(url: url, contentDisposition: nil)

        return onMain {
            let record = DownloadRecord(id: UUID(), url: url.absoluteString, filename: resolvedName,
                                        host: host, state: .queued, receivedBytes: 0,
                                        totalBytes: contentLength.map(Int64.init), destinationPath: nil, errorMessage: nil,
                                        createdAt: Date(), updatedAt: Date(), source: source)
            records.insert(record, at: 0)
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            for (key, value) in headers where !key.isEmpty && !value.isEmpty {
                request.setValue(value, forHTTPHeaderField: key)
            }
            if request.value(forHTTPHeaderField: "User-Agent") == nil {
                request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
            }
            let task = session.downloadTask(with: request)
            lock.lock()
            idByTask[task.taskIdentifier] = record.id
            taskByID[record.id] = task
            lock.unlock()
            task.resume()
            update(record.id) { r in r.state = .downloading }
            saveRecords()
            return records.first(where: { $0.id == record.id })
        }
    }

    // MARK: Progress / completion

    private func update(_ id: UUID, _ body: (inout DownloadRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        body(&records[index])
        records[index].updatedAt = Date()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let id = taskID(for: downloadTask) else { return }
        let now = Date()
        progressLock.lock()
        let shouldUI = lastProgressUI[id].map { now.timeIntervalSince($0) > 0.15 } ?? true
        if shouldUI { lastProgressUI[id] = now }
        progressLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let index = self.records.firstIndex(where: { $0.id == id }) else { return }
            var changedState = false
            if self.records[index].state == .queued { self.records[index].state = .downloading; changedState = true }
            if shouldUI || self.records[index].receivedBytes == 0 {
                self.records[index].receivedBytes = totalBytesWritten
                if totalBytesExpectedToWrite > 0 {
                    self.records[index].totalBytes = totalBytesExpectedToWrite
                }
                self.records[index].updatedAt = now
            }
            if changedState { self.saveRecords() }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let id = taskID(for: downloadTask) else { return }
        onMain {
            guard let index = records.firstIndex(where: { $0.id == id }) else { return }
            let record = records[index]
            let suggested: String
            if let response = downloadTask.response as? HTTPURLResponse,
               let disposition = response.value(forHTTPHeaderField: "Content-Disposition") {
                suggested = DownloadPolicies.safeFilename(url: URL(string: record.url) ?? URL(fileURLWithPath: "/"),
                                                           contentDisposition: disposition)
            } else if let response = downloadTask.response as? HTTPURLResponse,
                      let responseName = response.suggestedFilename, !responseName.isEmpty {
                suggested = DownloadPolicies.sanitizeFilename(responseName)
            } else {
                suggested = record.filename
            }
            do {
                let destination = uniqueDestination(filename: suggested.isEmpty ? record.filename : suggested)
                try FileManager.default.moveItem(at: location, to: destination)
                records[index].filename = destination.lastPathComponent
                records[index].destinationPath = destination.path
                records[index].state = .completed
                if let total = records[index].totalBytes, total > 0 { records[index].receivedBytes = total }
                records[index].errorMessage = nil
                records[index].updatedAt = Date()
                records[index].updatedAt = Date()
                saveRecords()
            } catch {
                records[index].state = .failed
                records[index].errorMessage = "Could not move the downloaded file: \(error.localizedDescription)"
                records[index].updatedAt = Date()
                saveRecords()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = taskID(for: task) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let index = self.records.firstIndex(where: { $0.id == id }) else { return }
            if let http = task.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode),
               self.records[index].state != .completed {
                self.records[index].state = .failed
                self.records[index].errorMessage = "HTTP \(http.statusCode)"
                self.records[index].updatedAt = Date()
            } else if let error, self.records[index].state != .completed {
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                    if self.records[index].state != .cancelled { self.records[index].state = .cancelled }
                } else {
                    self.records[index].state = .failed
                    self.records[index].errorMessage = error.localizedDescription
                }
                self.records[index].updatedAt = Date()
            } else if self.records[index].state == .downloading || self.records[index].state == .queued {
                self.records[index].state = .failed
                self.records[index].errorMessage = "The download finished without a file"
                self.records[index].updatedAt = Date()
            }
            if let idx = self.records.firstIndex(where: { $0.id == id }) {
                self.records[idx].updatedAt = Date()
            }
            self.lock.lock()
            self.idByTask.removeValue(forKey: task.taskIdentifier)
            self.taskByID.removeValue(forKey: id)
            self.lock.unlock()
            self.lastProgressUI.removeValue(forKey: id)
            self.saveRecords()
        }
    }

    // MARK: User actions

    func cancel(_ id: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let index = self.records.firstIndex(where: { $0.id == id }) else { return }
            guard self.records[index].isActive else { return }
            self.lock.lock(); let task = self.taskByID[id]; self.lock.unlock()
            task?.cancel()
            self.records[index].state = .cancelled
            self.records[index].updatedAt = Date()
            self.saveRecords()
        }
    }

    func remove(_ id: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let index = self.records.firstIndex(where: { $0.id == id }) else { return }
            if self.records[index].isActive {
                self.lock.lock(); let task = self.taskByID[id]; self.lock.unlock()
                task?.cancel()
            }
            self.records.remove(at: index)
            self.saveRecords()
        }
    }

    private func uniqueDestination(filename: String) -> URL {
        let dir = downloadDirectory
        let safe = DownloadPolicies.sanitizeFilename(filename.isEmpty ? "download" : filename)
        let ns = safe as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        var candidate = dir.appendingPathComponent(safe)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            candidate = dir.appendingPathComponent(name)
            counter += 1
        }
        return candidate
    }
}
