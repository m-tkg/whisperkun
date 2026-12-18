import AppKit
import Foundation
import Observation
import OSLog
import whisperkunCore

private let coordLog = Log.logger(category: "coordinator")

/// パイプラインが後処理に使うデータ一式（SwiftDataから供給）。
struct PipelineData: Sendable {
    var dictionaryRules: [DictionaryRule] = []
}

/// ディクテーションの一連の流れを統括する。
///
/// ホットキー → 録音/文字起こし → HUD表示 → 確定テキストの挿入、
/// という流れを束ねる。確定〜挿入の間に辞書置換とAI整形を差し込む。
@MainActor
@Observable
final class DictationCoordinator {
    let transcription: TranscriptionService
    private let insertion: TextInsertionService
    private let ai: AIService
    private let hud: HUDController
    private let hotkey: HotkeyService

    /// AI整形を行うか（ユーザー設定。既定オン）。
    var aiFormattingEnabled = true

    /// 文字起こしの既定ロケール。
    var defaultLocaleID = "ja-JP"

    /// 録音に使う入力デバイスの UID（nil はシステム既定のマイク）。
    var inputDeviceUID: String?

    /// ユーザーが選んだ認識エンジン（実際に使うものは言語・モデル有無で録音開始時に決める）。
    var preferredEngine: TranscriptionEngine = .apple
    /// 使う Haas モデル（選んだ版が未取得なら nil）。
    var haasModel: HaasModelSelection?

    /// 今の設定で実際に使う認識エンジン。
    var resolvedEngine: TranscriptionEngine {
        TranscriptionEngine.resolve(preferred: preferredEngine, localeID: defaultLocaleID, haasModelReady: haasModel != nil)
    }

    /// 録音開始時に SwiftData から最新データを取得するためのプロバイダ。
    var loadPipelineData: (() -> PipelineData)?

    /// 確定テキストを履歴へ保存するためのコールバック（text, appBundleID）。
    var onTranscript: ((String, String?) -> Void)?

    /// 後処理に使うデータ（begin時に loadPipelineData で更新）。
    private var dictionaryRules: [DictionaryRule] = []

    /// 録音開始時に確定した前面アプリ（履歴保存用）。
    private var targetBundleID: String?

    /// 録音セッションが開始済みか（begin/end を同期的に判定するためのフラグ）。
    /// transcription.phase は非同期に更新されるため、それに依存せずここで管理する。
    private var isActive = false

    /// 確定テキストの挿入中など、停止処理が進行中かどうか。
    private(set) var isFinishing = false

    init(
        transcription: TranscriptionService = TranscriptionService(),
        insertion: TextInsertionService = TextInsertionService(),
        ai: AIService = AIService(),
        hud: HUDController = HUDController(),
        hotkey: HotkeyService = HotkeyService()
    ) {
        self.transcription = transcription
        self.insertion = insertion
        self.ai = ai
        self.hud = hud
        self.hotkey = hotkey

        hotkey.onStart = { [weak self] in self?.begin() }
        hotkey.onStop = { [weak self] in self?.end() }
        hud.onCancel = { [weak self] in self?.cancel() }
        // 固着診断の long-hold スナップショット（HotkeyService）に載せるパイプライン状態。
        hotkey.stateSnapshotProvider = { [weak self] in
            guard let self else { return "coordinator=nil" }
            return "phase=\(self.transcription.phase) gen=\(self.transcription.generation) isActive=\(self.isActive) isFinishing=\(self.isFinishing)"
        }
    }

    /// HUD の中止ボタンから呼ぶ。録音を強制停止し、確定テキストは破棄して状態をリセットする。
    /// preparing 中でも止められるよう、開始処理の完了を待たずに stop する
    /// （stop が世代を進めて進行中の開始処理を無効化するため、.listening への遷移は起きない）。
    func cancel() {
        coordLog.debug("cancel -> stop")
        isActive = false
        isFinishing = false
        Task {
            _ = await transcription.stop()
            hud.hide()
        }
    }

    /// AI整形が使えない理由（利用可能なら nil）。設定画面の表示用。
    var aiUnavailableReason: String? { ai.unavailableReason }

    /// ホットキー監視を開始する（アクセシビリティ権限が必要）。
    @discardableResult
    func installHotkey() -> Bool {
        hotkey.install()
    }

    var hotkeyInstalled: Bool { hotkey.isInstalled }

    /// ホットキーの方式と修飾キーを反映する。`modifiers` が空なら監視を停止する。
    /// （設定がある場合の監視開始は権限を知る AppState 側で行う。）
    func applyHotkeySettings(mode: HotkeyMode, modifiers: Set<HotkeyModifier>) {
        hotkey.mode = mode
        hotkey.modifiers = modifiers
        if modifiers.isEmpty {
            hotkey.uninstall()
        }
    }

    private func begin() {
        // isActive を同期的に判定。短い発話で begin/end が交錯しても破綻しない。
        guard !isActive, !isFinishing else {
            coordLog.debug("begin dropped: isActive=\(self.isActive, privacy: .public) isFinishing=\(self.isFinishing, privacy: .public)")
            return
        }
        coordLog.debug("begin")
        isActive = true

        // 最新の辞書を取り込む。
        if let data = loadPipelineData?() {
            dictionaryRules = data.dictionaryRules
        }

        // 録音開始時点の前面アプリを確定（履歴保存用）。
        // 自分（メニュー/HUD）は非アクティブ化のため前面に出ず、ターゲットは維持される。
        targetBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        transcription.locale = Locale(identifier: defaultLocaleID)
        transcription.inputDeviceUID = inputDeviceUID
        transcription.recognitionEngine = resolvedEngine
        transcription.haasModel = haasModel

        // AI整形を使うなら、発話中にモデルを読み込んでおき確定後のレイテンシを下げる。
        if aiFormattingEnabled {
            ai.prewarm()
        }

        hud.show(transcription)
        // セッションの世代を同期的に確定してから非同期セットアップを走らせる。
        let generation = transcription.beginSession()
        Task { await transcription.runSession(generation: generation) }
    }

    private func end() {
        guard isActive, !isFinishing else {
            coordLog.debug("end dropped: isActive=\(self.isActive, privacy: .public) isFinishing=\(self.isFinishing, privacy: .public)")
            return
        }
        coordLog.debug("end -> stop")
        isActive = false
        isFinishing = true
        let engine = transcription.recognitionEngine
        Task {
            // 開始処理の完了は待たない。stop が世代を進めて進行中の開始処理を無効化するため、
            // preparing 中に止めても .listening へ遷移して固着することはない。
            let clock = ContinuousClock()
            let started = clock.now
            let text = await transcription.stop()
            let recognized = clock.now
            let processed = await process(text)
            let formatted = clock.now
            hud.hide()
            if !processed.isEmpty {
                insertion.insert(processed)
                onTranscript?(processed, targetBundleID)
            }
            isFinishing = false
            // キーを離してから入力までの内訳（どこで待っているかの切り分け用）。本文は記録しない。
            func ms(_ d: Duration) -> Int { Int(d / .milliseconds(1)) }
            coordLog.notice("timing: engine=\(engine.rawValue, privacy: .public) recognize=\(ms(recognized - started), privacy: .public)ms format=\(ms(formatted - recognized), privacy: .public)ms total=\(ms(clock.now - started), privacy: .public)ms chars=\(processed.count, privacy: .public)")
        }
    }

    /// AI整形の待ち時間上限。オンデバイスモデルの応答が稀に返らなくても、
    /// ここで打ち切って挿入フロー（`isFinishing` / HUD の後始末）を固着させない。
    /// 超過時は整形前テキストで確定する（内容は欠けない）。
    private static let aiFormatTimeout: Double = 10

    /// 確定テキストの後処理パイプライン: trim → 辞書置換 → AI整形。
    /// 辞書を AI より前に適用する（AI に正しい語を見せる）順序は `TranscriptPostProcessor` が固定する。
    private func process(_ text: String) async -> String {
        guard var result = TranscriptPostProcessor.prepare(text, rules: dictionaryRules) else { return "" }

        // AI整形（既定の軽整形）。整形中は HUD にスピナーを表示。利用不可なら整形せずそのまま入力する。
        if aiFormattingEnabled, ai.isAvailable {
            hud.state.isFormatting = true
            // ai は @MainActor（暗黙 Sendable）なので @Sendable クロージャから呼べる。
            let ai = self.ai
            let input = result
            if let formatted = await withTimeout(seconds: Self.aiFormatTimeout, operation: { await ai.format(input) }) {
                result = formatted
            } else {
                coordLog.warning("ai.format timed out after \(Self.aiFormatTimeout, privacy: .public)s; using unformatted text")
            }
            hud.state.isFormatting = false
        }

        return result
    }
}
