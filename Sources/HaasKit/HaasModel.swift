import Foundation
import MLX
import whisperkunCore

/// Haas-ja による日本語音声認識（オンデバイス・MLX）。v1.0-Ternary（redux 形式）と v1.5（mlx 形式）に対応する。
///
/// 16kHz モノラルの Float 波形を受け取り、30 秒以下の区間に分けて文字起こしする。
/// MLX はスレッド安全ではないため、1 インスタンスは常に同じ直列実行文脈から使うこと
/// （アプリ側では専用キューを持つ actor から呼ぶ）。
public final class HaasModel {
    public static let sampleRate = HaasEncoder.sampleRate

    private let encoder: HaasEncoder
    private let decoder: HaasDecoder
    private let vocabulary: SentencePieceDecoder

    /// - Parameters:
    ///   - url: モデルの safetensors の場所（mlx 形式は同じフォルダに `tokenizer.model` が要る）。
    ///   - precision: エンコーダの計算精度。既定は float16。
    ///   - linearBits: 浮動小数の重みを持つモデルで、エンコーダの線形層を読み込み時に量子化するビット数
    ///     （4 / 8 など。nil なら量子化しない）。三値モデルでは無視する。
    public init(url: URL, precision: DType = .float16, linearBits: Int? = nil) throws {
        let weights = try HaasWeights(url: url)
        vocabulary = try SentencePieceDecoder(modelProto: try weights.vocabulary())
        decoder = try HaasDecoder(weights: weights)
        encoder = try HaasEncoder(weights: weights, dtype: precision, linearBits: linearBits)
        encoder.materialize()
    }

    /// `intended` 出力（フィラーや言い直しを除く）に対応しているか（v1.5 以降）。
    public var supportsIntended: Bool { decoder.intendedTerm != nil }

    /// true なら `intended`、false なら `verbatim`（既定）で書き起こす。非対応のモデルでは効かない。
    public var intended: Bool {
        get { decoder.intended }
        set { decoder.intended = newValue }
    }

    /// GPU カーネルの準備を済ませるため、短い無音で 1 回推論しておく（初回だけ数秒かかるため）。
    public func warmUp() {
        _ = transcribeSegment([Float](repeating: 0, count: Self.sampleRate))
    }

    /// MLX が保持している再利用用の GPU バッファを解放する。
    public static func releaseCachedMemory() {
        MLX.Memory.clearCache()
    }

    /// 波形全体を文字起こしする（長い入力は区間ごとに処理して連結）。
    public func transcribe(_ samples: [Float]) -> String {
        HaasAudioSegmenter.ranges(samples)
            .map { transcribeSegment(Array(samples[$0])) }
            .joined()
    }

    /// 30 秒以下の 1 区間を文字起こしする（区間分けは `HaasAudioSegmenter`）。
    public func transcribeSegment(_ samples: [Float]) -> String {
        (try? transcribeSegment(samples, isCancelled: { false })) ?? ""
    }

    /// 中断できる版。`isCancelled` が true を返すと、エンコード前またはデコードの途中で
    /// `CancellationError` を投げて打ち切る（録音停止時に途中表示用の認識を早く手放すため）。
    public func transcribeSegment(_ samples: [Float], isCancelled: () -> Bool) throws -> String {
        defer { MLX.Memory.clearCache() }
        if isCancelled() { throw CancellationError() }
        let (encoded, length) = encoder.encode(samples)
        let frames = encoded.asArray(Float.self)  // [n, 640]
        let width = HaasDecoder.hidden
        let tokens = try frames.withUnsafeBufferPointer { audio in
            try TDTGreedyDecoder.decode(
                frames: length,
                blank: HaasDecoder.blank,
                initial: decoder.initialState(),
                joint: { t, state in
                    if isCancelled() { throw CancellationError() }
                    return decoder.choose(audio: audio.baseAddress! + t * width, state: state)
                },
                advance: { state, token in decoder.step(state, token: token) })
        }
        return vocabulary.decode(tokens)
    }
}
