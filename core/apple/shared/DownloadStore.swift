import Combine
import CryptoKit
import Foundation
import WebKit

/// Every WebKit download in this browser session: page-started (a link or
/// response the site serves as a file) and agent-started (`download`).
///
/// A download runs inside the WKWebView that started it, so it carries that
/// tab's website data store — its cookies and sign-ins, including partitions.
/// Files go to the user's Downloads directory under a unique name. A download
/// is reported `complete` only after the file is on disk with its size and
/// SHA-256; any refusal or interruption is `failed` with a reason, and its
/// partial file is removed.
@MainActor
final class DownloadStore: NSObject, ObservableObject, WKDownloadDelegate {
    static let shared = DownloadStore()

    enum Origin: String { case page, agent }
    enum State: String { case inProgress = "in-progress", complete, failed }

    struct Record {
        let id: String
        let url: String
        let tabId: String?
        let origin: Origin
        let startedAt: Date
        var state: State = .inProgress
        var filename: String?
        var path: String?
        var mimeType: String?
        var bytesReceived: Int64 = 0
        var totalBytes: Int64?
        var sha256: String?
        var error: String?
        var finishedAt: Date?
    }

    /// Bounded so a long-running browser does not grow without limit; only
    /// finished records are dropped, oldest first.
    static let recordLimit = 200

    /// Where new downloads are saved; a host can choose it through `KelpieBrowserSession`.
    var directoryProvider: () -> URL
    private let fileManager = FileManager.default
    @Published private var records: [Record] = []
    private var active: [String: WKDownload] = [:]
    private var ids: [ObjectIdentifier: String] = [:]
    private var reserved: Set<String> = []
    private var measuring: Set<String> = []

    init(directory: @escaping () -> URL = DownloadStore.userDownloadsDirectory) {
        directoryProvider = directory
        super.init()
    }

    nonisolated static func userDownloadsDirectory() -> URL {
        #if os(iOS)
        return URL.documentsDirectory.appendingPathComponent("Downloads", isDirectory: true)
        #else
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        #endif
    }

    var hasDownloads: Bool { !records.isEmpty }

    func hasActiveDownload(tabId: String) -> Bool {
        records.contains { $0.state == .inProgress && $0.tabId == tabId }
    }

    func clearFinished() {
        records.removeAll { $0.state != .inProgress }
    }

    // MARK: - Tracking

    /// Takes ownership of a download WebKit has just created.
    @discardableResult
    func track(_ download: WKDownload, tabId: String?, origin: Origin) -> Record {
        let record = Record(
            id: UUID().uuidString,
            url: download.originalRequest?.url?.absoluteString ?? "",
            tabId: tabId,
            origin: origin,
            startedAt: Date()
        )
        download.delegate = self
        ids[ObjectIdentifier(download)] = record.id
        active[record.id] = download
        records.append(record)
        trimFinished()
        return record
    }

    func record(id: String) -> Record? {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return nil }
        return refreshedProgress(records[index])
    }

    /// Newest first, with live byte counts for transfers still running.
    func list() -> [Record] {
        records.reversed().map(refreshedProgress)
    }

    // MARK: - WKDownloadDelegate

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String
    ) async -> URL? {
        guard let id = ids[ObjectIdentifier(download)] else { return nil }
        let status = (response as? HTTPURLResponse)?.statusCode
        if let refusal = DownloadPolicy.refusal(forHTTPStatus: status) {
            // Returning nil cancels the transfer; WebKit then reports the failure.
            update(id) { $0.error = refusal }
            return nil
        }
        return destination(
            id: id,
            suggestedName: suggestedFilename,
            mimeType: response.mimeType,
            expectedLength: response.expectedContentLength
        )
    }

    private func destination(id: String, suggestedName: String, mimeType: String?, expectedLength: Int64) -> URL? {
        let directory = directoryProvider()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            update(id) { $0.error = "Cannot create the downloads directory: \(error.localizedDescription)" }
            return nil
        }
        let destination = DownloadPolicy.uniqueDestination(for: suggestedName, in: directory) { candidate in
            reserved.contains(candidate.path) || fileManager.fileExists(atPath: candidate.path)
        }
        reserved.insert(destination.path)
        update(id) {
            $0.filename = destination.lastPathComponent
            $0.path = destination.path
            $0.mimeType = mimeType
            $0.totalBytes = expectedLength >= 0 ? expectedLength : nil
        }
        return destination
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let id = ids.removeValue(forKey: ObjectIdentifier(download)) else { return }
        active.removeValue(forKey: id)
        measureCompletedFile(id)
    }

    private func measureCompletedFile(_ id: String) {
        guard let path = record(id: id)?.path else {
            finish(id, failure: "WebKit finished without a destination")
            return
        }
        guard measuring.insert(id).inserted else { return }
        Task.detached(priority: .utility) {
            let result = Self.measure(path: path)
            await MainActor.run { self.complete(id, path: path, measurement: result) }
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let id = ids.removeValue(forKey: ObjectIdentifier(download)) else { return }
        active.removeValue(forKey: id)
        let existing = record(id: id)?.error
        finish(id, failure: existing ?? error.localizedDescription)
    }

    #if os(macOS)
    private struct ChromiumDownloadWaiter {
        let token: UUID
        let url: String
        let tabId: String?
        let continuation: CheckedContinuation<Record?, Never>
    }

    private var pendingChromiumWaiters: [ChromiumDownloadWaiter] = []

    func beginChromium(
        id: String,
        url: String,
        suggestedName: String,
        tabId: String? = nil,
        mimeType: String? = nil,
        origin: Origin = .page
    ) -> URL? {
        records.append(Record(id: id, url: url, tabId: tabId, origin: origin, startedAt: Date()))
        trimFinished()
        let file = destination(id: id, suggestedName: suggestedName, mimeType: mimeType, expectedLength: -1)
        if file == nil { finish(id, failure: record(id: id)?.error ?? "Cannot save download") }
        if let created = record(id: id),
           let waiterIndex = pendingChromiumWaiters.firstIndex(where: {
               ($0.tabId == nil || $0.tabId == tabId) && ($0.url == url || origin == .agent)
           }) {
            let waiter = pendingChromiumWaiters.remove(at: waiterIndex)
            waiter.continuation.resume(returning: created)
        }
        return file
    }

    func awaitChromiumStart(url: String, tabId: String?, trigger: () -> Void) async -> Record {
        let token = UUID()
        let matched: Record? = await withCheckedContinuation { continuation in
            pendingChromiumWaiters.append(
                ChromiumDownloadWaiter(token: token, url: url, tabId: tabId, continuation: continuation)
            )
            trigger()
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self,
                      let index = self.pendingChromiumWaiters.firstIndex(where: { $0.token == token }) else { return }
                let expired = self.pendingChromiumWaiters.remove(at: index)
                expired.continuation.resume(returning: nil)
            }
        }
        if let matched { return matched }
        let record = Record(id: UUID().uuidString, url: url, tabId: tabId, origin: .agent, startedAt: Date())
        records.append(record)
        finish(record.id, failure: "Download did not start within 3 seconds")
        trimFinished()
        return self.record(id: record.id) ?? record
    }

    func updateChromium(id: String, received: Int64, total: Int64, complete: Bool, interrupted: Bool) {
        guard !measuring.contains(id), record(id: id)?.state == .inProgress else { return }
        update(id) {
            $0.bytesReceived = received
            $0.totalBytes = total >= 0 ? total : nil
        }
        if complete {
            measureCompletedFile(id)
        } else if interrupted {
            finish(id, failure: "Download interrupted")
        }
    }
    #endif

    // MARK: - Completion

    nonisolated private static func measure(path: String) -> Result<(size: Int64, sha256: String), Error> {
        Result {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            var hasher = SHA256()
            var size: Int64 = 0
            while true {
                let count = try autoreleasepool { () throws -> Int in
                    guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else {
                        return 0
                    }
                    hasher.update(data: chunk)
                    return chunk.count
                }
                guard count > 0 else { break }
                size += Int64(count)
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return (size, digest)
        }
    }

    private func complete(_ id: String, path: String, measurement: Result<(size: Int64, sha256: String), Error>) {
        measuring.remove(id)
        defer { trimFinished() }
        reserved.remove(path)
        switch measurement {
        case .success(let value):
            update(id) {
                $0.state = .complete
                $0.bytesReceived = value.size
                $0.totalBytes = value.size
                $0.sha256 = value.sha256
                $0.finishedAt = Date()
            }
        case .failure(let error):
            finish(id, failure: "The saved file could not be read: \(error.localizedDescription)")
        }
    }

    /// A failed download never leaves a partial file that looks like a result.
    private func finish(_ id: String, failure: String) {
        guard let current = record(id: id) else { return }
        defer { trimFinished() }
        if let path = current.path {
            reserved.remove(path)
            try? fileManager.removeItem(atPath: path)
        }
        update(id) {
            $0.state = .failed
            $0.error = failure
            $0.path = nil
            $0.finishedAt = Date()
        }
    }

    private func update(_ id: String, _ change: (inout Record) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        change(&records[index])
    }

    private func refreshedProgress(_ record: Record) -> Record {
        guard record.state == .inProgress, let download = active[record.id] else { return record }
        var live = record
        live.bytesReceived = max(record.bytesReceived, download.progress.completedUnitCount)
        if live.totalBytes == nil, download.progress.totalUnitCount > 0 {
            live.totalBytes = download.progress.totalUnitCount
        }
        return live
    }

    private func trimFinished() {
        var excess = records.count - Self.recordLimit
        guard excess > 0 else { return }
        records.removeAll { record in
            guard excess > 0, record.state != .inProgress else { return false }
            excess -= 1
            return true
        }
    }
}

extension DownloadStore.Record {
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    /// The wire shape shared by `download` and `get-downloads`; absent values are JSON null.
    var json: [String: Any] {
        let iso = Self.isoFormatter
        func value(_ optional: Any?) -> Any { optional ?? NSNull() }
        return [
            "id": id,
            "url": url,
            "tabId": value(tabId),
            "origin": origin.rawValue,
            "state": state.rawValue,
            "filename": value(filename),
            "path": value(path),
            "mimeType": value(mimeType),
            "bytesReceived": bytesReceived,
            "totalBytes": value(totalBytes),
            "sha256": value(sha256),
            "error": value(error),
            "startedAt": iso.string(from: startedAt),
            "finishedAt": value(finishedAt.map { iso.string(from: $0) })
        ]
    }
}
