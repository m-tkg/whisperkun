import Foundation
import MLX
import whisperkunCore

public enum HaasError: Error, LocalizedError, Equatable {
    case unsupportedFormat
    case missingTensor(String)
    case unexpectedTensor(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat: "Unsupported Haas model file format"
        case .missingTensor(let key): "Missing tensor: \(key)"
        case .unexpectedTensor(let key): "Unexpected tensor layout: \(key)"
        }
    }
}

/// エンコーダの線形層の重み。量子化済み（MLX `quantizedMM` にそのまま渡せる形）か、浮動小数のまま。
enum LinearWeight {
    /// affine 量子化。三値重みは 2bit・group 32（biases = -scales）。
    case quantized(weight: MLXArray, scales: MLXArray, biases: MLXArray, groupSize: Int, bits: Int)
    /// 量子化しない重み。[in, out]（転置済み）。
    case dense(MLXArray)

    var arrays: [MLXArray] {
        switch self {
        case .quantized(let w, let s, let b, _, _): [w, s, b]
        case .dense(let w): [w]
        }
    }
}

/// Haas の safetensors を読み、CPU 用の Float 配列と MLX 配列を取り出す。
///
/// 対応する形式は 2 つ。
/// - `haas-ja-redux-v1`（Haas-ja-v1.0-Ternary）: 三値重み（ternary）は MLX の 2bit 量子化へ誤差なく
///   詰め直す（`TernaryPacking`）。int8 重みは行スケールを掛けて Float に戻す。畳み込みは torch のレイアウト。
/// - `mlx`（haas-ja-local が NeMo から変換した Haas-ja-v1.5 など）: 全テンソルが浮動小数。
///   畳み込みは MLX のレイアウト。トークナイザは同じフォルダの `tokenizer.model`。
///
/// ファイルは mmap で開き、使う分だけ読み出す。
final class HaasWeights {
    enum Format { case redux, mlx }

    let header: SafetensorsHeader
    let format: Format
    private let url: URL
    private let data: Data
    /// key → (kind, width, shape)
    private let specs: [String: (kind: String, width: Int, shape: [Int])]

    init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let header = try SafetensorsHeader(data: data, fileSize: data.count)
        self.url = url
        if header.metadata["format"] == "mlx" {
            self.data = data
            self.header = header
            self.format = .mlx
            self.specs = [:]
            return
        }
        guard header.metadata["format"] == TernaryPacking.format,
              let specText = header.metadata["spec"],
              let specJSON = try? JSONSerialization.jsonObject(with: Data(specText.utf8)) as? [String: [Any]]
        else { throw HaasError.unsupportedFormat }
        var specs: [String: (String, Int, [Int])] = [:]
        for (key, value) in specJSON {
            guard value.count == 3, let kind = value[0] as? String, let width = value[1] as? Int,
                  let shape = value[2] as? [Int] else { throw HaasError.unexpectedTensor(key) }
            specs[key] = (kind, width, shape)
        }
        self.data = data
        self.header = header
        self.format = .redux
        self.specs = specs
    }

    func contains(_ key: String) -> Bool {
        header.entries[key] != nil
    }

    private func entry(_ key: String) throws -> SafetensorsHeader.Entry {
        guard let entry = header.entries[key] else { throw HaasError.missingTensor(key) }
        return entry
    }

    func bytes(_ key: String) throws -> Data {
        data.subdata(in: try entry(key).range)
    }

    /// 論理形状（spec があればその shape、なければ保存 shape）。
    func shape(_ key: String) throws -> [Int] {
        if let spec = specs[key] { return spec.shape }
        return try entry(key).shape
    }

    /// 浮動小数テンソル（BF16 / F16 / F32）を Float 配列で返す。
    func rawFloats(_ key: String) throws -> [Float] {
        let entry = try entry(key)
        return data.withUnsafeBytes { raw in
            let base = raw.baseAddress!.advanced(by: entry.range.lowerBound)
            switch entry.dtype {
            case "BF16":
                let count = entry.range.count / 2
                let src = base.assumingMemoryBound(to: UInt16.self)
                return (0..<count).map { Float(bitPattern: UInt32(src[$0]) << 16) }
            case "F16":
                let count = entry.range.count / 2
                let src = base.assumingMemoryBound(to: Float16.self)
                return (0..<count).map { Float(src[$0]) }
            default:
                let count = entry.range.count / 4
                let src = base.assumingMemoryBound(to: Float.self)
                return Array(UnsafeBufferPointer(start: src, count: count))
            }
        }
    }

    /// 任意のテンソルを Float に戻す（int8 / ternary は行スケールを掛けて展開）。
    func floats(_ key: String) throws -> [Float] {
        guard let spec = specs[key] else { return try rawFloats(key) }
        let scales = try rawFloats(key + "_scale")
        let count = scales.count * spec.width
        let entry = try entry(key)
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let base = raw.baseAddress!.advanced(by: entry.range.lowerBound)
            if spec.kind == "int8" {
                let src = base.assumingMemoryBound(to: Int8.self)
                for i in 0..<count { out[i] = Float(src[i]) * scales[i / spec.width] }
            } else {
                let codes = TernaryPacking.expandTernary(
                    Array(UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: entry.range.count)),
                    count: count)
                for i in 0..<count { out[i] = Float(codes[i]) * scales[i / spec.width] }
            }
        }
        return out
    }

    /// 浮動小数テンソルを指定 dtype の MLX 配列にする（shape は論理形状）。
    func array(_ key: String, dtype: DType, shape: [Int]? = nil) throws -> MLXArray {
        let values = try floats(key)
        let resolved = try shape ?? self.shape(key)
        return MLXArray(values, resolved).asType(dtype)
    }

    /// 線形層（または 1×1 畳み込み）の重みを [out, in] として読み、`LinearWeight` にする。
    ///
    /// 三値重みは MLX の 2bit 量子化形式へ詰め直す（`scaleType` はスケールの型）。浮動小数の重みは
    /// `bits` を指定すると読み込み時に affine 量子化（group 64）し、nil なら `dtype` のまま持つ。
    func linear(_ key: String, dtype: DType, scaleType: DType, bits: Int?) throws -> LinearWeight {
        if let spec = specs[key] {
            guard spec.kind == "ternary", spec.width == 32 else { throw HaasError.unexpectedTensor(key) }
            return try ternary(key, spec: spec, scaleType: scaleType)
        }
        let shape = try self.shape(key)
        let matrixShape = [shape[0], shape.dropFirst().reduce(1, *)]
        let entry = try entry(key)
        // 16bit 浮動小数はファイルのバイト列から直接 MLX 配列にする（Float 配列への展開を挟まない）
        let matrix: MLXArray = switch entry.dtype {
        case "BF16": MLXArray(try bytes(key), matrixShape, dtype: .bfloat16).asType(dtype)
        case "F16": MLXArray(try bytes(key), matrixShape, dtype: .float16).asType(dtype)
        default: try array(key, dtype: dtype, shape: matrixShape)
        }
        guard let bits else {
            let dense = matrix.transposed()
            eval(dense)
            return .dense(dense)
        }
        let (weight, scales, quantBiases) = MLX.quantized(matrix, groupSize: 64, bits: bits)
        let biases = quantBiases ?? MLXArray.zeros(like: scales)
        // 遅延評価のままだと元の浮動小数行列が全層ぶん残り、読み込み時のピークメモリが数 GB になる。
        // 層ごとに評価して元の行列を手放す。
        eval(weight, scales, biases)
        return .quantized(weight: weight, scales: scales, biases: biases, groupSize: 64, bits: bits)
    }

    private func ternary(_ key: String, spec: (kind: String, width: Int, shape: [Int]), scaleType: DType) throws -> LinearWeight {
        let out = spec.shape[0]
        let inputs = spec.shape.dropFirst().reduce(1, *)
        guard inputs % 32 == 0 else { throw HaasError.unexpectedTensor(key) }
        let entry = try entry(key)
        let packed: [UInt32] = data.withUnsafeBytes { raw in
            let base = raw.baseAddress!.advanced(by: entry.range.lowerBound).assumingMemoryBound(to: UInt8.self)
            return TernaryPacking.repackTernary(
                UnsafeBufferPointer(start: base, count: entry.range.count), count: out * inputs)
        }
        let scaleEntry = try self.entry(key + "_scale")
        guard scaleEntry.dtype == "F16" else { throw HaasError.unexpectedTensor(key + "_scale") }
        let scales = MLXArray(try bytes(key + "_scale"), [out, inputs / 32], dtype: .float16).asType(scaleType)
        let weight = MLXArray(packed, [out, inputs / 16])
        return .quantized(weight: weight, scales: scales, biases: -scales, groupSize: 32, bits: 2)
    }

    /// 埋め込み済みの SentencePiece モデル。
    /// redux 形式は埋め込み済み、mlx 形式は同じフォルダの `tokenizer.model`。
    func vocabulary() throws -> Data {
        if contains("vocab") { return try bytes("vocab") }
        let file = url.deletingLastPathComponent().appendingPathComponent("tokenizer.model")
        guard let data = try? Data(contentsOf: file) else { throw HaasError.missingTensor("tokenizer.model") }
        return data
    }
}
