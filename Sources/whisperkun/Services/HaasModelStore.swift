import CryptoKit
import Foundation
import Observation
import OSLog
import whisperkunCore

private let storeLog = Log.logger(category: "haas-model")

/// Haas-ja モデルの取得・検証・削除を版（`HaasModelVersion`）ごとに管理する。
///
/// 取得元は Hugging Face のコミット固定 URL。版を構成するファイルを順にダウンロードして SHA-256 を照合し、
/// すべて一致したものだけを Application Support に置く（途中のファイルは残さない）。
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

    private(set) var states: [HaasModelVersion: State] = [:]

    /// 取得済み・削除後など、利用可否が変わったときに呼ぶ（AppState が設定を再適用する）。
    var onAvailabilityChanged: (() -> Void)?

    private var downloadTasks: [HaasModelVersion: Task<Void, Never>] = [:]

    /// モデルの保存先（`~/Library/Application Support/<bundle id>/Models/`）。
    let modelsFolder: URL

    init(fileManager: FileManager = .default) {
        modelsFolder = Self.defaultModelsFolder(fileManager: fileManager)
        // 起動時はサイズだけ確認する（ハッシュは取得時に照合済み）。
        for version in HaasModelVersion.allCases {
            states[version] = Self.isInstalled(version, in: modelsFolder, fileManager: fileManager) ? .ready : .notDownloaded
        }
    }

    nonisolated static func defaultModelsFolder(fileManager: FileManager = .default) -> URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.mtkg.whisperkun", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    /// 版のファイルを置くフォルダ。
    nonisolated static func folder(for version: HaasModelVersion, in models: URL) -> URL {
        version.subfolder.map { models.appendingPathComponent($0, isDirectory: true) } ?? models
    }

    /// 版のファイルがすべて正しいサイズで置かれているか。
    nonisolated static func isInstalled(_ version: HaasModelVersion, in models: URL, fileManager: FileManager = .default) -> Bool {
        let folder = folder(for: version, in: models)
        return version.files.allSatisfy { file in
            let path = folder.appendingPathComponent(file.name).path
            return (try? fileManager.attributesOfItem(atPath: path)[.size] as? Int64) == file.byteCount
        }
    }

    func state(_ version: HaasModelVersion) -> State {
        states[version] ?? .notDownloaded
    }

    func isReady(_ version: HaasModelVersion) -> Bool { state(version) == .ready }

    /// 利用可能なら、その版の重みファイルの URL。
    func readyURL(_ version: HaasModelVersion) -> URL? {
        guard isReady(version) else { return nil }
        return Self.folder(for: version, in: modelsFolder).appendingPathComponent(version.weightsFileName)
    }

    func download(_ version: HaasModelVersion) {
        guard downloadTasks[version] == nil else { return }
        states[version] = .downloading(progress: 0)
        let destination = Self.folder(for: version, in: modelsFolder)
        downloadTasks[version] = Task { [weak self] in
            var fetched: [(HaasModelVersion.File, URL)] = []
            defer { for (_, url) in fetched { try? FileManager.default.removeItem(at: url) } }
            do {
                // ファイルを順に取得し、進捗はバイト数で全体に按分する。
                var done: Int64 = 0
                for file in version.files {
                    let offset = done
                    let temporary = try await Self.fetch(file) { fraction in
                        let progress = (Double(offset) + fraction * Double(file.byteCount)) / Double(version.totalBytes)
                        Task { @MainActor in
                            if case .downloading = self?.states[version] { self?.states[version] = .downloading(progress: progress) }
                        }
                    }
                    fetched.append((file, temporary))
                    done += file.byteCount
                }
                self?.states[version] = .verifying
                try await Self.verifyAndInstall(fetched, to: destination)
                fetched = []
                self?.states[version] = .ready
                storeLog.info("model \(version.rawValue, privacy: .public) downloaded and verified")
                self?.onAvailabilityChanged?()
            } catch where error is CancellationError || (error as? URLError)?.code == .cancelled {
                // URLSession はタスクのキャンセルを URLError.cancelled で返す。
                self?.states[version] = .notDownloaded
            } catch {
                storeLog.error("model \(version.rawValue, privacy: .public) download failed: \(error.localizedDescription, privacy: .public)")
                self?.states[version] = .failed(error.localizedDescription)
            }
            self?.downloadTasks[version] = nil
        }
    }

    func cancelDownload(_ version: HaasModelVersion) {
        downloadTasks[version]?.cancel()
    }

    func delete(_ version: HaasModelVersion) {
        let folder = Self.folder(for: version, in: modelsFolder)
        for file in version.files {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(file.name))
        }
        if version.subfolder != nil { try? FileManager.default.removeItem(at: folder) }
        states[version] = .notDownloaded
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

    private nonisolated static func fetch(_ file: HaasModelVersion.File,
                                          progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let downloader = ModelDownloader(expectedBytes: file.byteCount, progress: progress)
        return try await withTaskCancellationHandler {
            try await downloader.run(file.downloadURL)
        } onCancel: {
            downloader.cancel()
        }
    }

    /// すべてのファイルのハッシュを照合してから、まとめて保存先へ移す（一部だけ置かれた状態を作らない）。
    private nonisolated static func verifyAndInstall(_ files: [(HaasModelVersion.File, URL)], to folder: URL) async throws {
        for (file, url) in files {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
                try Task.checkCancellation()
                hasher.update(data: chunk)
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard digest == file.sha256 else { throw StoreError.checksumMismatch }
        }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for (file, url) in files {
            let destination = folder.appendingPathComponent(file.name)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: url, to: destination)
        }
    }
}

/// 進捗つきでファイルをダウンロードする。
///
/// async 版の `URLSession.download(from:delegate:)` はタスク単位のデリゲートに進捗
/// （`didWriteData`）を通知しないため、専用セッションのデリゲートで受ける。
private final class ModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Double) -> Void
    private let expectedBytes: Int64
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var downloaded: URL?
    private var failure: Error?
    private var cancelled = false
    private var lastReported = -1.0

    init(expectedBytes: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.expectedBytes = expectedBytes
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
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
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
