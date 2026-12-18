import Accelerate
import Foundation
import whisperkunCore

/// Haas-ja の予測網（Kimi Delta Attention 2 層）と joint を CPU（Accelerate）で計算する。
///
/// 予測網は出力トークンごとに 1 ステップずつしか進まない小さな再帰網なので、
/// GPU へ毎回往復するより CPU の行列ベクトル積のほうが速い。参照: haas.py `predict` / `joint`。
final class HaasDecoder {
    static let blank = 3072
    static let hidden = 640
    static let kdaHeads = 5
    static let kdaDim = 64
    static let qkvWidth = 960  // 3 × 5 × 64
    static let convTaps = 4

    struct Layer {
        let normW: [Float], normB: [Float]
        let qkv: [Float]          // [960, 640]
        let conv: [Float]         // [960, 4]
        let f0: [Float], f1: [Float]        // [64, 640], [320, 64]
        let g0: [Float], g1: [Float], g1b: [Float]
        let b: [Float]            // [5, 640]
        let aNeg: [Float]         // -exp(A_log) [5]
        let dtBias: [Float]       // [320]
        let oNorm: [Float]        // [64]
        let o: [Float]            // [640, 320]
    }

    /// 予測網の状態（各層の畳み込み履歴とメモリ行列）と、現在の出力ベクトル。
    struct State {
        var history: [[Float]]    // 層ごと [960, 3]（行優先: チャネル × 過去 3 タップ）
        var memory: [[Float]]     // 層ごと [5, 64, 64]
        var output: [Float]       // joint.pred 射影済み [640]
    }

    private let embed: [Float]       // [3073, 640]
    private let layers: [Layer]
    private let finalNormW: [Float], finalNormB: [Float]
    private let pred: [Float], predBias: [Float]       // [640, 640]
    private let joint: [Float], jointBias: [Float]     // [3078, 640]
    let jointOutputs: Int
    /// `intended` 出力用に予測網の入力へ毎ステップ足すベクトル [640]（v1.5 以降。無ければ nil）。
    let intendedTerm: [Float]?
    /// true なら `intended`（フィラーや言い直しを除く）で書き起こす。false は `verbatim`（既定）。
    var intended = false

    init(weights w: HaasWeights) throws {
        embed = try w.floats("decoder.prediction.embed.weight")
        var layers: [Layer] = []
        for i in 0..<2 {
            let p = "decoder.prediction.dec_rnn.layers.\(i)."
            let n = "decoder.prediction.dec_rnn.norms.\(i)"
            layers.append(Layer(
                normW: try w.floats(n + ".weight"), normB: try w.floats(n + ".bias"),
                qkv: try w.floats(p + "q_proj.weight") + w.floats(p + "k_proj.weight") + w.floats(p + "v_proj.weight"),
                conv: try w.floats(p + "q_conv1d.weight") + w.floats(p + "k_conv1d.weight") + w.floats(p + "v_conv1d.weight"),
                f0: try w.floats(p + "f_proj.0.weight"), f1: try w.floats(p + "f_proj.1.weight"),
                g0: try w.floats(p + "g_proj.0.weight"), g1: try w.floats(p + "g_proj.1.weight"),
                g1b: try w.floats(p + "g_proj.1.bias"),
                b: try w.floats(p + "b_proj.weight"),
                aNeg: try w.floats(p + "A_log").map { -Foundation.exp($0) },
                dtBias: try w.floats(p + "dt_bias"),
                oNorm: try w.floats(p + "o_norm.weight"),
                o: try w.floats(p + "o_proj.weight")))
        }
        self.layers = layers
        finalNormW = try w.floats("decoder.prediction.dec_rnn.final_norm.weight")
        finalNormB = try w.floats("decoder.prediction.dec_rnn.final_norm.bias")
        pred = try w.floats("joint.pred.weight")
        predBias = try w.floats("joint.pred.bias")
        joint = try w.floats("joint.joint_net.2.weight")
        jointBias = try w.floats("joint.joint_net.2.bias")
        jointOutputs = jointBias.count
        intendedTerm = w.contains("mode_tags.prednet_term") ? try w.floats("mode_tags.prednet_term") : nil
        guard embed.count == (Self.blank + 1) * Self.hidden, jointOutputs > Self.blank + 1 else {
            throw HaasError.unexpectedTensor("decoder")
        }
    }

    /// blank を入力した初期状態。
    func initialState() -> State {
        let empty = State(
            history: Array(repeating: [Float](repeating: 0, count: Self.qkvWidth * (Self.convTaps - 1)), count: layers.count),
            memory: Array(repeating: [Float](repeating: 0, count: Self.kdaHeads * Self.kdaDim * Self.kdaDim), count: layers.count),
            output: [])
        return step(empty, token: Self.blank)
    }

    /// joint を計算し、トークンと継続フレーム数を選ぶ。`audio` はエンコーダ出力 1 フレーム [640]。
    func choose(audio: UnsafePointer<Float>, state: State) -> TDTGreedyDecoder.Step {
        var hidden = [Float](repeating: 0, count: Self.hidden)
        for i in 0..<Self.hidden { hidden[i] = max(audio[i] + state.output[i], 0) }
        let logits = Self.matvec(joint, rows: jointOutputs, cols: Self.hidden, hidden, bias: jointBias)
        let token = Self.argmax(logits, 0 ..< Self.blank + 1)
        let duration = Self.argmax(logits, Self.blank + 1 ..< jointOutputs) - (Self.blank + 1)
        return .init(token: token, duration: duration)
    }

    /// 予測網を 1 トークン進める。
    func step(_ state: State, token: Int) -> State {
        var next = state
        var x = Array(embed[token * Self.hidden ..< (token + 1) * Self.hidden])
        // 参照実装と同じく emb(y) + m（最初の blank にも足す）
        if intended, let term = intendedTerm { vDSP.add(x, term, result: &x) }
        let heads = Self.kdaHeads, dim = Self.kdaDim
        for (li, w) in layers.enumerated() {
            let h = Self.layerNorm(x, w.normW, w.normB)

            // 短い因果畳み込み（過去 3 タップ＋現在）→ SiLU
            let projected = Self.matvec(w.qkv, rows: Self.qkvWidth, cols: Self.hidden, h)
            var history = next.history[li]
            var qkv = [Float](repeating: 0, count: Self.qkvWidth)
            for c in 0..<Self.qkvWidth {
                let hist = c * 3
                var acc = projected[c] * w.conv[c * 4 + 3]
                for k in 0..<3 { acc += history[hist + k] * w.conv[c * 4 + k] }
                qkv[c] = acc / (1 + Foundation.exp(-acc))
                history[hist] = history[hist + 1]
                history[hist + 1] = history[hist + 2]
                history[hist + 2] = projected[c]
            }
            next.history[li] = history

            var q = Array(qkv[0 ..< 320]), k = Array(qkv[320 ..< 640])
            let v = Array(qkv[640 ..< 960])
            for head in 0..<heads {
                Self.l2Normalize(&q, offset: head * dim, count: dim)
                Self.l2Normalize(&k, offset: head * dim, count: dim)
            }
            let f = Self.matvec(w.f1, rows: 320, cols: dim, Self.matvec(w.f0, rows: dim, cols: Self.hidden, h))
            let beta = Self.matvec(w.b, rows: heads, cols: Self.hidden, h).map { 1 / (1 + Foundation.exp(-$0)) }

            // gated delta rule: M ← M·exp(decay)（行ごと）; M += β·k ⊗ (v − Mᵀk); y = Mᵀ(q/8)
            var memory = next.memory[li]
            var y = [Float](repeating: 0, count: heads * dim)
            for head in 0..<heads {
                let base = head * dim * dim
                for i in 0..<dim {
                    let z = f[head * dim + i] + w.dtBias[head * dim + i]
                    let softplus = z > 20 ? z : Foundation.log1p(Foundation.exp(z))
                    let decay = Foundation.exp(w.aNeg[head] * softplus)
                    for j in 0..<dim { memory[base + i * dim + j] *= decay }
                }
                var err = [Float](repeating: 0, count: dim)
                for j in 0..<dim {
                    var acc: Float = 0
                    for i in 0..<dim { acc += memory[base + i * dim + j] * k[head * dim + i] }
                    err[j] = v[head * dim + j] - acc
                }
                for i in 0..<dim {
                    let coeff = beta[head] * k[head * dim + i]
                    for j in 0..<dim { memory[base + i * dim + j] += coeff * err[j] }
                }
                var ss: Float = 0
                for j in 0..<dim {
                    var acc: Float = 0
                    for i in 0..<dim { acc += memory[base + i * dim + j] * q[head * dim + i] * 0.125 }
                    y[head * dim + j] = acc
                    ss += acc * acc
                }
                let rms = 1 / (ss / Float(dim) + 1e-5).squareRoot()
                for j in 0..<dim { y[head * dim + j] *= rms * w.oNorm[j] }
            }
            next.memory[li] = memory

            let gate = Self.matvec(w.g1, rows: 320, cols: dim, Self.matvec(w.g0, rows: dim, cols: Self.hidden, h), bias: w.g1b)
            for c in 0 ..< heads * dim { y[c] *= 1 / (1 + Foundation.exp(-gate[c])) }
            let out = Self.matvec(w.o, rows: Self.hidden, cols: heads * dim, y)
            for c in 0..<Self.hidden { x[c] += out[c] }
        }
        let normed = Self.layerNorm(x, finalNormW, finalNormB)
        next.output = Self.matvec(pred, rows: Self.hidden, cols: Self.hidden, normed, bias: predBias)
        return next
    }

    // MARK: - 小道具

    static func matvec(_ m: [Float], rows: Int, cols: Int, _ x: [Float], bias: [Float]? = nil) -> [Float] {
        var out = [Float](repeating: 0, count: rows)
        m.withUnsafeBufferPointer { mp in
            x.withUnsafeBufferPointer { xp in
                out.withUnsafeMutableBufferPointer { op in
                    vDSP_mmul(mp.baseAddress!, 1, xp.baseAddress!, 1, op.baseAddress!, 1,
                              vDSP_Length(rows), 1, vDSP_Length(cols))
                }
            }
        }
        if let bias { vDSP.add(out, bias, result: &out) }
        return out
    }

    static func layerNorm(_ x: [Float], _ w: [Float], _ b: [Float]) -> [Float] {
        let n = Float(x.count)
        let mean = vDSP.sum(x) / n
        let centered = vDSP.add(-mean, x)
        let variance = vDSP.sumOfSquares(centered) / n
        let inv = 1 / (variance + 1e-5).squareRoot()
        return (0..<x.count).map { centered[$0] * inv * w[$0] + b[$0] }
    }

    static func l2Normalize(_ v: inout [Float], offset: Int, count: Int) {
        var ss: Float = 0
        for i in offset ..< offset + count { ss += v[i] * v[i] }
        let inv = 1 / (ss + 1e-6).squareRoot()
        for i in offset ..< offset + count { v[i] *= inv }
    }

    static func argmax(_ v: [Float], _ range: Range<Int>) -> Int {
        var best = range.lowerBound
        for i in range where v[i] > v[best] { best = i }
        return best
    }
}
