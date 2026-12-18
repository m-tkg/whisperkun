import AVFoundation
import Foundation
import HaasKit
import Observation
import OSLog
import Speech
import whisperkunCore

private let txLog = Log.logger(category: "transcription")

enum TranscriptionError: Error {
    case audioFormatUnavailable
}

/// マイク入力を取り込み、Speech framework の `SpeechAnalyzer` + `SpeechTranscriber`
/// でリアルタイム文字起こしする中核サービス。
///
/// `recognitionEngine` が `.haas` のときは Haas-ja（MLX によるオンデバイス推論）で認識する。
/// こちらは 16kHz に変換した波形を蓄積し、録音中は一定間隔で全体を認識し直してライブ表示、
/// 停止時に全体を認識して確定する（モデルが十分速いため逐次デコードは行わない）。
///
/// 取り込み(AVAudioEngine)→`AnalyzerInputConverter`で要求フォーマットへ変換→
/// `SpeechAnalyzer`へ投入、という流れを一手に担う。変換器が両者の間に必要なため、
/// マイク取り込みと解析を本クラスへ統合している。
@MainActor
@Observable
final class TranscriptionService {
    /// 確定済み＋暫定の表示用テキスト。HUDのライブ表示に使う。
    private(set) var liveText: String = ""
    private(set) var phase: TranscriptionPhase = .idle {
        didSet {
            guard phase != oldValue else { return }
            // phase 遷移の背骨ログ。「認識中」固着時に、どこで遷移が止まったかを
            // Console.app（subsystem:com.mtkg.whisperkun）で時系列に追える。
            txLog.debug("phase: \(String(describing: oldValue), privacy: .public) -> \(String(describing: self.phase), privacy: .public) gen=\(self.session.generation, privacy: .public)")
        }
    }

    /// 文字起こしに使うロケール。
    var locale: Locale

    /// 録音に使う入力デバイスの UID。nil ならシステム既定のマイクを使う。
    /// 指定デバイスが見つからない場合も既定へフォールバックする（録音は必ず行う）。
    var inputDeviceUID: String?

    /// 使う認識エンジン（呼び出し側で言語・モデル有無から解決済みの値を入れる）。
    var recognitionEngine: TranscriptionEngine = .apple
    /// 使う Haas モデル（ファイル・読み込み方・出力スタイル）。`recognitionEngine == .haas` のとき必須。
    var haasModel: HaasModelSelection?
    /// Haas の推論 actor（モデルを保持し続け、セッションをまたいで再利用する）。
    let haas = HaasEngine()
    /// 録音中のライブ表示で Haas に認識させる間隔（前回の認識が終わってから次までの待ち）。
    /// 認識は 30 秒区間でも数十 ms で終わるため、短くして表示の遅れを抑える。
    private static let haasPreviewInterval: Duration = .milliseconds(200)
    /// 停止時の最終認識の上限（モデル未読み込みからの読み込みも含む）。
    private static let haasFinalTimeout: Double = 20

    /// 今のセッションが Haas で動いているか（stop の分岐に使う）。
    private var haasSamples: HaasSampleBuffer?
    private var haasPreviewTask: Task<Void, Never>?
    private var haasSessionModel: HaasModelSelection?

    /// 取り込み用エンジン。セッションごとに作り直す（使い回さない）。
    /// 単一インスタンスを使い回すと、開始/停止サイクルをまたいでリアルタイム状態が
    /// 持ち越され、停止時に CoreAudio の IO スレッドが解放済み IOProc を呼ぶ競合
    /// （EXC_BAD_ACCESS）を誘発するため。
    private var engine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?

    /// 認識結果（確定/暫定）からのテキスト組み立て（純ロジックは Core 側）。
    private var assembler = TranscriptAssembler()

    /// 世代（generation）と phase 遷移判断の状態機械（純ロジックは Core 側でテスト済み）。
    /// beginSession で世代を進め、stop でも進める。進行中の runSession は自分の世代と
    /// 一致しなくなったら中断して .listening へ遷移しない。
    /// 遷移のたびに `syncPhase()` で公開プロパティ `phase` へ反映する。
    private var session = TranscriptionSession()

    init(locale: Locale = Locale(identifier: "ja-JP")) {
        self.locale = locale
    }

    var isRunning: Bool { session.isRunning }

    /// 現在のセッション世代（診断スナップショット用の読み取り専用公開）。
    var generation: Int { session.generation }

    /// 状態機械の phase を公開プロパティへ反映する（didSet の遷移ログもここで発火する）。
    private func syncPhase() {
        phase = session.phase
    }

    /// セッションを同期的に開始する。世代を進め `.preparing` にし、その世代を返す。
    /// 実際の非同期セットアップは `runSession(generation:)` で行う。
    @discardableResult
    func beginSession() -> Int {
        let generation = session.begin()
        syncPhase()
        liveText = ""
        assembler = TranscriptAssembler()
        return generation
    }

    /// `beginSession` で得た世代でセットアップを行う。途中で世代が変わっていたら
    /// （stop / 新しい beginSession が走ったら）中断し、`.listening` へは遷移しない。
    func runSession(generation gen: Int) async {
        if recognitionEngine == .haas, let model = haasModel {
            await runHaasSession(generation: gen, model: model)
            return
        }
        do {
            // .volatileResults 単独だと暫定結果が約12秒周期のバッチでしか届かず、
            // 短い発話では停止まで liveText が空のまま（HUD が「…」固定）になる。
            // .fastResults を足すと発話開始 約1秒から連続ストリームになりライブ表示が成立する。
            // 速報ドラフトは後続の暫定/確定で置き換わるため、挿入テキストの品質には影響しない。
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults],
                attributeOptions: []
            )
            let analyzer = SpeechAnalyzer(modules: [transcriber])

            // 言語アセットが未インストールならダウンロードする。
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            guard session.isCurrent(gen) else { return }  // 既に停止/再開された

            // 解析器が要求する最適フォーマットを取得し、その形式へ変換する。
            guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                throw TranscriptionError.audioFormatUnavailable
            }
            guard session.isCurrent(gen) else { return }

            let bufferConverter = BufferConverter(outputFormat: analyzerFormat)
            let (inputStream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)

            // マイクのネイティブフォーマットでタップを張り、コールバック内で変換して投入する。
            // タップはオーディオのリアルタイムスレッドで呼ばれる。`@Sendable` を付けて
            // クロージャを非隔離にしないと、@MainActor 隔離と推論されオーディオスレッド上で
            // 実行時の隔離アサーション（SIGTRAP）でクラッシュする。捕捉する値はいずれも
            // Sendable（continuation / @unchecked Sendable な bufferConverter）。
            // セッションごとに新しいエンジンを生成する（使い回しによるリアルタイム状態の
            // 持ち越し＝停止時の IO スレッド競合を断つ）。コミットするまで self には載せない。
            let engine = AVAudioEngine()
            // 取り込みフォーマットを読む前に入力デバイスを差し替える（デバイスごとに
            // サンプルレート/チャンネル数が異なるため、順序を逆にすると誤ったフォーマットで
            // タップを張ることになる）。
            selectInputDevice(on: engine)
            let recordingFormat = engine.inputNode.outputFormat(forBus: 0)
            engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: recordingFormat) { @Sendable buffer, _ in
                if let converted = try? bufferConverter.convert(buffer) {
                    continuation.yield(AnalyzerInput(buffer: converted))
                }
            }

            try await analyzer.start(inputSequence: inputStream)
            // ここから .listening 確定までは同期処理のみ（await を挟まない）＝世代チェックと原子的。
            guard session.isCurrent(gen) else {
                engine.inputNode.removeTap(onBus: 0)
                continuation.finish()
                return
            }
            engine.prepare()
            try engine.start()

            self.engine = engine
            self.transcriber = transcriber
            self.analyzer = analyzer
            self.inputContinuation = continuation

            // 結果ストリームを購読（@MainActor を継承するため UI 状態を直接更新できる）。
            resultsTask = Task { [weak self] in
                guard let self else { return }
                do {
                    for try await result in transcriber.results {
                        self.apply(text: result.text, isFinal: result.isFinal)
                    }
                } catch {
                    // 従来から世代によらず失敗を反映する（結果ストリームのエラー）。
                    self.session.forceFail(message: error.localizedDescription)
                    self.syncPhase()
                }
            }

            session.commitListening(gen)
            syncPhase()
        } catch {
            // 自分の世代のときだけ失敗を反映（古い世代なら stop 側が状態を持つ）。
            if session.fail(gen, message: error.localizedDescription) {
                cleanup()
                syncPhase()
            }
        }
    }

    // MARK: - Haas

    /// Haas で録音セッションを始める。録音はモデルの読み込みを待たずに始め、
    /// 読み込み（初回のみ数秒）はライブ表示・最終認識の側で待つ。
    private func runHaasSession(generation gen: Int, model: HaasModelSelection) async {
        do {
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: Double(HaasModel.sampleRate), channels: 1, interleaved: false)
            else { throw TranscriptionError.audioFormatUnavailable }
            let converter = BufferConverter(outputFormat: format)
            let samples = HaasSampleBuffer()

            let engine = AVAudioEngine()
            selectInputDevice(on: engine)
            let recordingFormat = engine.inputNode.outputFormat(forBus: 0)
            // タップはオーディオのリアルタイムスレッドで呼ばれるため @Sendable で非隔離にする。
            engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: recordingFormat) { @Sendable buffer, _ in
                guard let converted = try? converter.convert(buffer),
                      let channel = converted.floatChannelData else { return }
                samples.append(UnsafeBufferPointer(start: channel[0], count: Int(converted.frameLength)))
            }
            guard session.isCurrent(gen) else {
                engine.inputNode.removeTap(onBus: 0)
                return
            }
            engine.prepare()
            try engine.start()

            self.engine = engine
            haasSamples = samples
            haasSessionModel = model
            haasPreviewTask = Task { [weak self] in
                await self?.runHaasPreview(generation: gen, samples: samples, model: model)
            }
            session.commitListening(gen)
            syncPhase()
        } catch {
            if session.fail(gen, message: error.localizedDescription) {
                cleanup()
                syncPhase()
            }
        }
    }

    /// 録音中、一定間隔で録音済み全体を認識し直してライブ表示を更新する。
    /// 1 回ごとの所要時間と、録音開始から最初に文字が出るまでの時間をログに残す（遅い環境の切り分け用）。
    private func runHaasPreview(generation gen: Int, samples: HaasSampleBuffer, model: HaasModelSelection) async {
        let sessionStart = ContinuousClock.now
        var lastCount = 0
        var shownFirstText = false
        while !Task.isCancelled, session.isCurrent(gen) {
            try? await Task.sleep(for: Self.haasPreviewInterval)
            let count = samples.count
            // 0.3 秒未満や増えていないときは認識しない。
            guard count > lastCount, count >= HaasModel.sampleRate * 3 / 10 else { continue }
            lastCount = count
            let snapshot = samples.snapshot()
            let started = ContinuousClock.now
            do {
                let text = try await haas.transcribe(snapshot, model: model, session: gen)
                guard !Task.isCancelled, session.isCurrent(gen) else { return }
                let ms = (ContinuousClock.now - started) / .milliseconds(1)
                txLog.notice("timing: haas preview \(Int(ms), privacy: .public)ms for \(Self.seconds(snapshot.count), format: .fixed(precision: 1), privacy: .public)s audio")
                if !shownFirstText, !text.isEmpty {
                    shownFirstText = true
                    let sinceStart = (ContinuousClock.now - sessionStart) / .milliseconds(1)
                    txLog.notice("timing: haas first text \(Int(sinceStart), privacy: .public)ms after listening")
                }
                liveText = text
            } catch is CancellationError {
                return
            } catch {
                txLog.error("haas preview failed: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
    }

    private static func seconds(_ sampleCount: Int) -> Double {
        Double(sampleCount) / Double(HaasModel.sampleRate)
    }

    /// Haas セッションを止めて、録音全体を認識した確定テキストを返す。
    private func stopHaas(samples: HaasSampleBuffer, model: HaasModelSelection, generation gen: Int) async -> String {
        // 途中表示の認識はキャンセルすると区間の合間・デコード途中で actor を手放すので、確定認識がすぐ始まる。
        haasPreviewTask?.cancel()
        let snapshot = samples.snapshot()
        guard snapshot.count >= HaasModel.sampleRate / 10 else { return "" }
        let haas = self.haas
        let started = ContinuousClock.now
        defer {
            let ms = (ContinuousClock.now - started) / .milliseconds(1)
            txLog.notice("timing: haas final \(Int(ms), privacy: .public)ms for \(Self.seconds(snapshot.count), format: .fixed(precision: 1), privacy: .public)s audio")
        }
        let result = await withTimeout(seconds: Self.haasFinalTimeout) {
            do {
                return Result<String, Error>.success(try await haas.transcribe(snapshot, model: model, session: gen))
            } catch {
                return .failure(error)
            }
        }
        switch result {
        case .success(let text)?:
            liveText = text
            return text
        case .failure(let error)?:
            txLog.error("haas final transcription failed: \(error.localizedDescription, privacy: .public)")
            return liveText
        case nil:
            txLog.warning("haas final transcription timed out; using preview text")
            return liveText
        }
    }

    /// Haas のモデルを先読みする（設定で Haas を選んだとき・起動時）。録音開始時の待ちをなくす。
    func prewarmHaas(_ model: HaasModelSelection) {
        let haas = self.haas
        Task {
            do {
                try await haas.load(model)
            } catch {
                txLog.error("haas prewarm failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Haas のモデルを解放する（Apple へ切り替えたとき・モデル削除時）。
    func unloadHaas() {
        let haas = self.haas
        Task { await haas.unload() }
    }

    // MARK: - 停止

    /// 録音を停止し、確定テキストを返す。
    @discardableResult
    func stop() async -> String {
        // 進行中の runSession を無効化する（preparing 中でも .listening 化を止める）。
        // stop() は世代を進め、停止処理が必要（＝進行中だった）かを返す。
        let stoppingGeneration = session.generation
        guard session.stop() else { return assembler.finalizedText }
        // 録音中だったなら「確定中」を表示する（確定テキストを待つ間、録音中に見えないように）。
        syncPhase()

        if let samples = haasSamples, let model = haasSessionModel {
            defer {
                cleanup()
                session.finishStop()
                syncPhase()
            }
            engine?.stop()
            engine?.inputNode.removeTap(onBus: 0)
            return await stopHaas(samples: samples, model: model, generation: stoppingGeneration)
        }

        // どの経路で抜けても必ずリソースを解放し phase を idle に戻す（「認識中」固着の保険）。
        // 現状 engine.stop()/removeTap は throws ではないが、将来の早期 return / await
        // キャンセル追加でも復帰を保証するため defer に集約する。
        defer {
            cleanup()
            session.finishStop()
            syncPhase()
        }

        // IO スレッドを先に静止させてから tap を外す。リアルタイムスレッド稼働中に
        // tap を解放すると、CoreAudio の IO スレッドが解放済み IOProc を呼んで
        // クラッシュ（EXC_BAD_ACCESS at 0x0）することがあるため、順序が重要。
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        inputContinuation?.finish()

        // 末尾まで解析を確定させ結果購読の完了を待つ。ただし Speech 側の確定処理は短い発話でも
        // 一定時間返らないことがあり、その間 phase が .listening のままで「認識中」が居残って見える。
        // 待ち過ぎを避けるため短い上限で打ち切る（超過分は liveText フォールバックで補うので内容は欠けない）。
        let finished = await finishWithTimeout(seconds: 1.0)

        // 正常確定なら確定テキスト、タイムアウト時は暫定込みの表示テキストで代替する。
        return assembler.finalText(finished: finished)
    }

    /// 確定処理（finalize＋結果購読の完了）を待つ。期限内に終われば true、超過なら false。
    /// 超過時は残りの処理を諦めて呼び出し元を進める（固着防止）。
    ///
    /// `finalizeAndFinishThroughEndOfInput()` は Speech 側で稀にキャンセルにも応答せず返らず、
    /// 構造化タスクで待つと task group ごと固着する（「認識中」のまま停止できない不具合）。
    /// `withTimeout` は遅れた処理を待たずに必ず期限内で返すため、固着を確実に防ぐ。
    private func finishWithTimeout(seconds: Double) async -> Bool {
        // self を跨がせないよう、必要な値はローカルに取り出してから渡す。
        let analyzer = self.analyzer
        let resultsTask = self.resultsTask
        let finished = await withTimeout(seconds: seconds) {
            try? await analyzer?.finalizeAndFinishThroughEndOfInput()
            await resultsTask?.value
            return true
        }
        if finished == nil {
            txLog.warning("finalize timed out after \(seconds, privacy: .public)s; forcing stop")
        }
        return finished ?? false
    }

    /// 設定された入力デバイスをエンジンへ適用する。未設定・未接続・失敗時は
    /// 何もせずシステム既定の入力デバイスのまま続行する。
    private func selectInputDevice(on engine: AVAudioEngine) {
        guard let uid = inputDeviceUID, !uid.isEmpty else { return }
        guard let deviceID = AudioInputDeviceService.deviceID(forUID: uid) else {
            txLog.warning("input device not connected: \(uid, privacy: .public); using system default")
            return
        }
        do {
            try engine.inputNode.auAudioUnit.setDeviceID(deviceID)
        } catch {
            txLog.warning("failed to set input device \(uid, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func apply(text: AttributedString, isFinal: Bool) {
        // 属性は使わないため String に落として組み立てる（組み立て規則は Core 側でテスト済み）。
        assembler.apply(text: String(text.characters), isFinal: isFinal)
        liveText = assembler.liveText
    }

    private func cleanup() {
        haasPreviewTask?.cancel()
        haasPreviewTask = nil
        haasSamples = nil
        haasSessionModel = nil
        resultsTask?.cancel()
        resultsTask = nil
        inputContinuation = nil
        analyzer = nil
        transcriber = nil
        engine = nil
    }
}
