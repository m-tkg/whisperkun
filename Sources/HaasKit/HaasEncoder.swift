import Foundation
import MLX

/// Haas-ja の前処理（log-mel）とエンコーダ（FastConformer 24 層）を MLX で計算する。
///
/// 参照実装（haas.py `frontend` / `encode` / `encoder_block`）を 1 発話（バッチ 1）向けに移植したもの。
/// 線形層は `LinearWeight`（三値なら 2bit 量子化行列積、浮動小数の重みは指定ビットで量子化するか
/// そのまま）で計算し、その他（畳み込み・正規化など）は `dtype` で計算する。
/// 出力は joint.enc で 640 次元へ射影済みのフレーム列（Float32）。
final class HaasEncoder {
    static let layers = 24
    static let model = 1024
    static let heads = 8
    static let headDim = 128
    static let sampleRate = 16_000
    static let hop = 160
    static let nFFT = 512
    static let windowLength = 400
    static let minSamples = 480

    private struct Block {
        let ff1Norm: (MLXArray, MLXArray), ff1a: LinearWeight, ff1b: LinearWeight
        let attNorm: (MLXArray, MLXArray), q: LinearWeight, k: LinearWeight, v: LinearWeight
        let pos: LinearWeight, out: LinearWeight, biasU: MLXArray, biasV: MLXArray
        let convNorm: (MLXArray, MLXArray), pw1: LinearWeight, dw: MLXArray
        let bnScale: MLXArray, bnShift: MLXArray, pw2: LinearWeight
        let ff2Norm: (MLXArray, MLXArray), ff2a: LinearWeight, ff2b: LinearWeight
        let outNorm: (MLXArray, MLXArray)
    }

    let dtype: DType
    private let window: MLXArray        // [512]（400 点窓を中央寄せでゼロ詰め）
    private let melBank: MLXArray       // [257, 128]
    private let preConv: [(weight: MLXArray, bias: MLXArray)]  // NHWC 用 [O, kh, kw, I]
    private let preOut: MLXArray        // [4096, 1024]（転置済み）
    private let preOutBias: MLXArray
    private let blocks: [Block]
    private let jointEnc: MLXArray      // [1024, 640]（転置済み・Float32）
    private let jointEncBias: MLXArray

    /// - Parameter linearBits: 浮動小数の重みを持つモデルで線形層を量子化するビット数（nil なら量子化しない）。
    ///   三値モデルでは無視する（常に 2bit）。
    init(weights w: HaasWeights, dtype: DType, linearBits: Int? = nil) throws {
        self.dtype = dtype
        let scaleType: DType = dtype == .float32 ? .float32 : .float16

        let win = try w.rawFloats("preprocessor.featurizer.window")
        let left = (Self.nFFT - Self.windowLength) / 2
        var padded = [Float](repeating: 0, count: Self.nFFT)
        for i in 0..<Self.windowLength { padded[left + i] = win[i] }
        window = MLXArray(padded)
        melBank = MLXArray(try w.rawFloats("preprocessor.featurizer.fb"), [128, 257]).transposed()

        // 畳み込みの重み: redux は torch のレイアウト、mlx は MLX のレイアウトで保存されている
        let torchLayout = w.format == .redux
        var preConv: [(MLXArray, MLXArray)] = []
        for j in [0, 2, 3, 5, 6] {
            let p = "encoder.pre_encode.conv.\(j)"
            var weight = try w.array(p + ".weight", dtype: dtype)
            if torchLayout { weight = weight.transposed(0, 2, 3, 1) }
            preConv.append((weight, try w.array(p + ".bias", dtype: dtype)))
        }
        self.preConv = preConv
        preOut = try w.array("encoder.pre_encode.out.weight", dtype: dtype).transposed()
        preOutBias = try w.array("encoder.pre_encode.out.bias", dtype: dtype)

        func norm(_ p: String) throws -> (MLXArray, MLXArray) {
            (try w.array(p + ".weight", dtype: dtype), try w.array(p + ".bias", dtype: dtype))
        }
        var blocks: [Block] = []
        for i in 0..<Self.layers {
            let p = "encoder.layers.\(i)."
            func q(_ name: String) throws -> LinearWeight {
                try w.linear(p + name + ".weight", dtype: dtype, scaleType: scaleType, bits: linearBits)
            }
            let depthwise = try w.array(p + "conv.depthwise_conv.weight", dtype: dtype)
            let mean = try w.rawFloats(p + "conv.batch_norm.running_mean")
            let variance = try w.rawFloats(p + "conv.batch_norm.running_var")
            let gamma = try w.rawFloats(p + "conv.batch_norm.weight")
            let beta = try w.rawFloats(p + "conv.batch_norm.bias")
            // 推論時 BatchNorm を 1 次変換へ畳み込む: y = x·scale + shift
            let bnScale = zip(gamma, variance).map { $0 / ($1 + 1e-5).squareRoot() }
            let bnShift = (0..<mean.count).map { beta[$0] - mean[$0] * bnScale[$0] }
            blocks.append(Block(
                ff1Norm: try norm(p + "norm_feed_forward1"),
                ff1a: try q("feed_forward1.linear1"), ff1b: try q("feed_forward1.linear2"),
                attNorm: try norm(p + "norm_self_att"),
                q: try q("self_attn.linear_q"), k: try q("self_attn.linear_k"), v: try q("self_attn.linear_v"),
                pos: try q("self_attn.linear_pos"), out: try q("self_attn.linear_out"),
                biasU: try w.array(p + "self_attn.pos_bias_u", dtype: dtype).reshaped(Self.heads, 1, Self.headDim),
                biasV: try w.array(p + "self_attn.pos_bias_v", dtype: dtype).reshaped(Self.heads, 1, Self.headDim),
                convNorm: try norm(p + "norm_conv"),
                pw1: try q("conv.pointwise_conv1"),
                // torch [C, 1, K] → MLX conv1d [C_out, K, C_in/groups]
                dw: torchLayout ? depthwise.transposed(0, 2, 1) : depthwise,
                bnScale: MLXArray(bnScale).asType(dtype), bnShift: MLXArray(bnShift).asType(dtype),
                pw2: try q("conv.pointwise_conv2"),
                ff2Norm: try norm(p + "norm_feed_forward2"),
                ff2a: try q("feed_forward2.linear1"), ff2b: try q("feed_forward2.linear2"),
                outNorm: try norm(p + "norm_out")))
        }
        self.blocks = blocks
        jointEnc = try w.array("joint.enc.weight", dtype: .float32).transposed()
        jointEncBias = try w.array("joint.enc.bias", dtype: .float32)
    }

    /// 全パラメータを評価（GPU へ転送）しておく。初回推論の遅延を避ける。
    func materialize() {
        var arrays: [MLXArray] = [window, melBank, preOut, preOutBias, jointEnc, jointEncBias]
        for c in preConv { arrays += [c.weight, c.bias] }
        for b in blocks {
            for q in [b.ff1a, b.ff1b, b.q, b.k, b.v, b.pos, b.out, b.pw1, b.pw2, b.ff2a, b.ff2b] {
                arrays += q.arrays
            }
            arrays += [b.ff1Norm.0, b.ff1Norm.1, b.attNorm.0, b.attNorm.1, b.biasU, b.biasV, b.convNorm.0,
                       b.convNorm.1, b.dw, b.bnScale, b.bnShift, b.ff2Norm.0, b.ff2Norm.1, b.outNorm.0, b.outNorm.1]
        }
        eval(arrays)
    }

    // MARK: - 前処理

    /// 16kHz モノラル波形 → 正規化済み log-mel [frames, 128] と有効フレーム数。
    func features(_ samples: [Float]) -> (MLXArray, Int) {
        let count = max(samples.count, Self.minSamples)
        var wave = [Float](repeating: 0, count: count)
        if !samples.isEmpty {
            wave[0] = samples[0]
            for i in 1..<samples.count { wave[i] = samples[i] - 0.97 * samples[i - 1] }
        }
        // torch.stft(center=True, pad_mode="constant"): 両端に n_fft/2 のゼロを足す
        let half = Self.nFFT / 2
        let padded = MLXArray([Float](repeating: 0, count: half) + wave + [Float](repeating: 0, count: half))
        let frames = 1 + count / Self.hop
        let framed = asStrided(padded, [frames, Self.nFFT], strides: [Self.hop, 1]) * window
        let power = MLX.square(MLX.abs(MLXFFT.rfft(framed, axis: -1)))   // [frames, 257]
        let mel = MLX.log(MLX.matmul(power, melBank) + Float(pow(2.0, -24.0)))  // [frames, 128]

        let valid = count / Self.hop
        let mask = (MLXArray(0 ..< frames) .< valid).asType(.float32).reshaped(frames, 1)
        let mean = (mel * mask).sum(axis: 0) / Float(valid)
        let diff = (mel - mean) * mask
        let std = MLX.sqrt(MLX.square(diff).sum(axis: 0) / Float(max(valid - 1, 1)))
        return (diff / (std + 1e-5), valid)
    }

    // MARK: - エンコーダ

    /// log-mel → joint.enc 射影済みのエンコーダ出力 [n, 640]（Float32）と有効フレーム数。
    func encode(_ samples: [Float]) -> (MLXArray, Int) {
        let (feats, valid) = features(samples)
        let frames = feats.dim(0)
        let paddedFrames = (frames + 15) / 16 * 16
        var x = padded(feats, widths: [.init((0, paddedFrames - frames)), 0])
            .reshaped(1, paddedFrames, 128, 1).asType(dtype)

        // 8 倍ダウンサンプリング（conv 0/2/5 が stride 2、2/5 は depthwise）
        for (index, j) in [0, 2, 3, 5, 6].enumerated() {
            let conv = preConv[index]
            let down = [0, 2, 5].contains(j)
            x = conv2d(x, conv.weight, stride: down ? 2 : 1, padding: down ? 1 : 0,
                       groups: [2, 5].contains(j) ? 256 : 1) + conv.bias
            if [0, 3, 6].contains(j) { x = MLX.maximum(x, 0) }
        }
        // NHWC [1, T/8, 16, 256] → torch の flatten 順（チャネル優先）に合わせて [1, T/8, 256·16]
        let steps = x.dim(1)
        x = x.transposed(0, 1, 3, 2).reshaped(1, steps, 4096)
        x = (MLX.matmul(x, preOut) + preOutBias) * 32

        let length = (valid + 7) / 8
        let pos = Self.positions(steps).asType(dtype)
        let keyMask: MLXArray? = length < steps
            ? MLX.where(MLXArray(0 ..< steps) .< length, Float(0), -Float.infinity).reshaped(1, 1, 1, steps).asType(dtype)
            : nil
        let frameMask: MLXArray? = length < steps
            ? (MLXArray(0 ..< steps) .< length).reshaped(1, steps, 1).asType(dtype)
            : nil
        for block in blocks {
            x = run(block, x, pos: pos, keyMask: keyMask, frameMask: frameMask)
        }
        let projected = MLX.matmul(x.asType(.float32), jointEnc) + jointEncBias
        return (projected.reshaped(steps, 640), length)
    }

    /// 相対位置の正弦波埋め込み（位置 n-1 … -(n-1)、sin/cos を交互）[2n-1, 1024]。
    static func positions(_ n: Int) -> MLXArray {
        let p = MLXArray(stride(from: Float(n - 1), through: Float(-(n - 1)), by: -1)).reshaped(2 * n - 1, 1)
        let d = MLXArray(stride(from: Float(0), to: Float(model), by: 2))
        let a = p * MLX.exp(d * Float(-log(10000.0) / Double(model)))
        return MLX.stacked([MLX.sin(a), MLX.cos(a)], axis: -1).reshaped(2 * n - 1, model)
    }

    private func linear(_ x: MLXArray, _ w: LinearWeight) -> MLXArray {
        switch w {
        case .quantized(let weight, let scales, let biases, let groupSize, let bits):
            quantizedMM(x, weight, scales: scales, biases: biases, transpose: true, groupSize: groupSize, bits: bits)
        case .dense(let weight):
            MLX.matmul(x, weight)
        }
    }

    private func layerNorm(_ x: MLXArray, _ p: (MLXArray, MLXArray)) -> MLXArray {
        MLXFast.layerNorm(x, weight: p.0, bias: p.1, eps: 1e-5)
    }

    private func silu(_ x: MLXArray) -> MLXArray { x * MLX.sigmoid(x) }

    private func run(_ b: Block, _ input: MLXArray, pos: MLXArray, keyMask: MLXArray?, frameMask: MLXArray?) -> MLXArray {
        var x = input
        let steps = x.dim(1)
        x = x + 0.5 * linear(silu(linear(layerNorm(x, b.ff1Norm), b.ff1a)), b.ff1b)

        // 相対位置つき自己注意（Transformer-XL 型の rel-shift）
        let h = layerNorm(x, b.attNorm)
        func heads(_ t: MLXArray, _ w: LinearWeight) -> MLXArray {
            linear(t, w).reshaped(1, -1, Self.heads, Self.headDim).transposed(0, 2, 1, 3)
        }
        let q = heads(h, b.q), k = heads(h, b.k), v = heads(h, b.v)
        let u = q + b.biasU
        let r = q + b.biasV
        var bd = MLX.matmul(r, heads(pos, b.pos).transposed(0, 1, 3, 2))   // [1, 8, n, 2n-1]
        bd = padded(bd, widths: [0, 0, 0, .init((1, 0))]).reshaped(1, Self.heads, 2 * steps, steps)
        bd = bd[0..., 0..., 1...].reshaped(1, Self.heads, steps, 2 * steps - 1)[.ellipsis, ..<steps]
        let scale = Float(1.0 / Double(Self.headDim).squareRoot())
        var mask = bd * scale
        if let keyMask { mask = mask + keyMask }
        let attended = MLXFast.scaledDotProductAttention(queries: u, keys: k, values: v, scale: scale, mask: mask)
        x = x + linear(attended.transposed(0, 2, 1, 3).reshaped(1, steps, Self.model), b.out)

        // 畳み込みモジュール（GLU → depthwise conv(k=9) → BN → SiLU → pointwise）
        let glu = linear(layerNorm(x, b.convNorm), b.pw1)
        let halves = glu.split(parts: 2, axis: -1)
        var c = halves[0] * MLX.sigmoid(halves[1])
        if let frameMask { c = c * frameMask }
        c = conv1d(c, b.dw, padding: 4, groups: Self.model)
        c = silu(c * b.bnScale + b.bnShift)
        x = x + linear(c, b.pw2)

        x = x + 0.5 * linear(silu(linear(layerNorm(x, b.ff2Norm), b.ff2a)), b.ff2b)
        return layerNorm(x, b.outNorm)
    }
}
