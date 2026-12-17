import CryptoKit
import Foundation
import Observation
import OSLog
import whisperkunCore

private let storeLog = Log.logger(category: "haas-model")

/// Haas-ja モデルファイル（約 175MB）の取得・検証・削除を管理する。
///
/// 取得元は Hugging Face のコミット固定 URL。ダウンロード後に SHA-256 を照合し、
/// 一致したものだけを Application Support に置く（途中のファイルは残さない）。
@MainActor
@Observable
final class HaasModelStore {
    enum State: Equatable {
        case notDownloaded
        case downloading(progress: Double)
        case verifying
        case ready
        case failed(String)
    }

    private(set) var state: State = .notDownloaded

    /// 取得済み・削除後など、利用可否が変わったときに呼ぶ（AppState が設定を再適用する）。
    var onAvailabilityChanged: (() -> Void)?

    private var downloadTask: Task<Void, Never>?

    /// モデルの保存先（`~/Library/Application Support/<bundle id>/Models/`）。
    let modelURL: URL

    init(fileManager: FileManager = .default) {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let folder = support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.mtkg.whisperkun", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
        modelURL = folder.appendingPathComponent(HaasModelInfo.fileName)
        // 起動時はサイズだけ確認する（ハッシュは取得時に照合済み）。
        let size = (try? fileManager.attributesOfItem(atPath: modelURL.path)[.size] as? Int64) ?? nil
        state = size == HaasModelInfo.byteCount ? .ready : .notDownloaded
    }

    var isReady: Bool { state == .ready }

    /// 利用可能ならモデルファイルの URL。
    var readyURL: URL? { isReady ? modelURL : nil }

    func download() {
        guard downloadTask == nil else { return }
        state = .downloading(progress: 0)
        let destination = modelURL
        downloadTask = Task { [weak self] in
            do {
                let temporary = try await Self.fetch { progress in
                    Task { @MainActor in
                        if case .downloading = self?.state { self?.state = .downloading(progress: progress) }
                    }
                }
                self?.state = .verifying
                try await Self.verifyAndInstall(temporary, to: destination)
                self?.state = .ready
                storeLog.info("model downloaded and verified")
                self?.onAvailabilityChanged?()
            } catch where error is CancellationError || (error as? URLError)?.code == .cancelled {
                // URLSession はタスクのキャンセルを URLError.cancelled で返す。
                self?.state = .notDownloaded
            } catch {
                storeLog.error("model download failed: \(error.localizedDescription, privacy: .public)")
                self?.state = .failed(error.localizedDescription)
            }
            self?.downloadTask = nil
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    func delete() {
        try? FileManager.default.removeItem(at: modelURL)
        state = .notDownloaded
        onAvailabilityChanged?()
    }

    // MARK: - 取得・検証（メインスレッド外）

    enum StoreError: LocalizedError {
        case badResponse(Int)
        case checksumMismatch

        var errorDescription: String? {
            switch self {
            case .badResponse(let code): String(localized: "ダウンロードに失敗しました（HTTP \(code)）")
            case .checksumMismatch: String(localized: "ダウンロードしたファイルが壊れています（ハッシュ不一致）")
            }
        }
    }

    private nonisolated static func fetch(progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let downloader = ModelDownloader(progress: progress)
        return try await withTaskCancellationHandler {
            try await downloader.run(HaasModelInfo.downloadURL)
        } onCancel: {
            downloader.cancel()
        }
    }

    private nonisolated static func verifyAndInstall(_ file: URL, to destination: URL) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == HaasModelInfo.sha256 else { throw StoreError.checksumMismatch }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: file, to: destination)
    }
}

/// 進捗つきでファイルをダウンロードする。
///
/// async 版の `URLSession.download(from:delegate:)` はタスク単位のデリゲートに進捗
/// （`didWriteData`）を通知しないため、専用セッションのデリゲートで受ける。
private final class ModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var downloaded: URL?
    private var failure: Error?
    private var cancelled = false
    private var lastReported = -1.0

    init(progress: @escaping @Sendable (Double) -> Void) {
        self.progress = progress
    }

    func run(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            let task = session.downloadTask(with: url)
            lock.lock()
            self.continuation = continuation
            self.session = session
            self.task = task
            let cancelled = self.cancelled
            lock.unlock()
            if cancelled { task.cancel() }
            task.resume()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : HaasModelInfo.byteCount
        let value = min(Double(totalBytesWritten) / Double(total), 1)
        // UI 更新を間引く（1% 刻み）。
        guard value - lastReported >= 0.01 || value >= 1 else { return }
        lastReported = value
        progress(value)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // location はこのコールバックを抜けると消えるため、ここで自分の一時領域へ移す。
        do {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw HaasModelStore.StoreError.badResponse(http.statusCode)
            }
            let kept = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: location, to: kept)
            lock.lock()
            downloaded = kept
            lock.unlock()
        } catch {
            lock.lock()
            failure = error
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let result: Result<URL, Error>
        if let error = error ?? failure {
            result = .failure(error)
        } else if let downloaded {
            result = .success(downloaded)
        } else {
            result = .failure(URLError(.unknown))
        }
        lock.unlock()
        session.finishTasksAndInvalidate()
        continuation?.resume(with: result)
    }
}
