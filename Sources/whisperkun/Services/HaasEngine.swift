import Foundation
import HaasKit
import OSLog
import whisperkunCore

private let haasLog = Log.logger(category: "haas")

/// 使う Haas モデル: 重みファイル、読み込み方（量子化ビット数）、出力スタイル。
struct HaasModelSelection: Sendable, Equatable {
    let url: URL
    let linearBits: Int?
    /// true なら `intended`（フィラーや言い直しを除く）。非対応の版では無視される。
    let intended: Bool

    init(url: URL, version: HaasModelVersion, intended: Bool) {
        self.url = url
        linearBits = version.linearBits
        self.intended = intended && version.supportsIntended
    }
}

/// Haas-ja モデルの読み込みと推論を、専用の直列キュー上で行う actor。
///
/// MLX はスレッド安全ではないため、モデルへのアクセスはすべてこの actor（＝1 本の直列キュー）に閉じる。
/// 録音中のライブ表示では同じ音声の先頭部分を何度も認識し直すため、30 秒区間ごとの結果を
/// セッション単位でキャッシュして、確定済みの区間は再計算しない。
actor HaasEngine {
    private let queue = DispatchSerialQueue(label: "com.mtkg.whisperkun.haas", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var model: HaasModel?
    private var loadedURL: URL?
    private var loadedBits: Int?
    private var cacheSession = -1
    private var cacheIntended = false
    private var cache: [Range<Int>: String] = [:]

    var isLoaded: Bool { model != nil }

    /// モデルを読み込み、ウォームアップまで済ませる。同じファイル・読み込み方で読み込み済みなら何もしない。
    /// 別の版へ切り替えるときは、先に今のモデルを手放してから読み込む（ピークメモリを抑える）。
    func load(_ selection: HaasModelSelection) throws {
        if loadedURL == selection.url, loadedBits == selection.linearBits, model != nil { return }
        unload()
        let start = Date()
        let model = try HaasModel(url: selection.url, linearBits: selection.linearBits)
        model.warmUp()
        self.model = model
        loadedURL = selection.url
        loadedBits = selection.linearBits
        haasLog.notice("model loaded in \(Date().timeIntervalSince(start), format: .fixed(precision: 2), privacy: .public)s")
    }

    /// モデルを解放する（エンジン切り替え・モデル削除時）。
    func unload() {
        guard model != nil else { return }
        model = nil
        loadedURL = nil
        loadedBits = nil
        cache = [:]
        HaasModel.releaseCachedMemory()
        haasLog.info("model unloaded")
    }

    /// 16kHz モノラル波形を文字起こしする。必要ならその場でモデルを読み込む。
    /// 呼び出し元のタスクがキャンセルされると、区間の合間またはデコード途中で `CancellationError` を投げて手放す
    /// （直列 actor なので、停止時の確定認識が途中表示の認識を待たされないようにする）。
    /// - Parameter session: 録音セッションの世代。同じ世代の間は波形の先頭が変わらない前提で区間結果を再利用する。
    func transcribe(_ samples: [Float], model selection: HaasModelSelection, session: Int) throws -> String {
        try Task.checkCancellation()
        try load(selection)
        guard let model else { return "" }
        model.intended = selection.intended
        if session != cacheSession || selection.intended != cacheIntended {
            cacheSession = session
            cacheIntended = selection.intended
            cache = [:]
        }
        let ranges = HaasAudioSegmenter.ranges(samples)
        var parts: [String] = []
        for (index, range) in ranges.enumerated() {
            // 最後の区間は録音が続くと伸びるのでキャッシュしない。
            let isLast = index == ranges.count - 1
            if !isLast, let cached = cache[range] {
                parts.append(cached)
                continue
            }
            try Task.checkCancellation()
            let text = try model.transcribeSegment(Array(samples[range]), isCancelled: { Task.isCancelled })
            if !isLast { cache[range] = text }
            parts.append(text)
        }
        return parts.joined()
    }
}

/// オーディオタップ（リアルタイムスレッド）から書き込み、メインから読み出す 16kHz 波形の蓄積。
final class HaasSampleBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    init() {
        samples.reserveCapacity(HaasModel.sampleRate * 60)
    }

    func append(_ chunk: UnsafeBufferPointer<Float>) {
        lock.lock()
        samples.append(contentsOf: chunk)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples.count
    }

    func snapshot() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }
}
