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

/// 2bit affine 量子化された線形層の重み（MLX `quantizedMM` にそのまま渡せる形）。
struct QuantizedWeight {
    let weight: MLXArray  // [out, in/16] UInt32
    let scales: MLXArray  // [out, in/32]
    let biases: MLXArray  // [out, in/32]（= -scales）
}

/// `haas-ja-redux-v1` 形式の safetensors を読み、CPU 用の Float 配列と MLX 配列を取り出す。
///
/// ファイルは mmap で開き、使う分だけ読み出す。三値重み（ternary）は MLX の 2bit 量子化へ
/// 誤差なく詰め直す（`TernaryPacking`）。int8 重みは行スケールを掛けて Float に戻す。
final class HaasWeights {
    let header: SafetensorsHeader
    private let data: Data
    /// key → (kind, width, shape)
    private let specs: [String: (kind: String, width: Int, shape: [Int])]

    init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let header = try SafetensorsHeader(data: data, fileSize: data.count)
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
        self.specs = specs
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

    /// 三値重みを MLX の 2bit 量子化形式で返す。形状は [out, in]（末尾の 1 は畳み込み由来なので潰す）。
    func quantized(_ key: String, scaleType: DType) throws -> QuantizedWeight {
        guard let spec = specs[key], spec.kind == "ternary", spec.width == 32 else {
            throw HaasError.unexpectedTensor(key)
        }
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
        return QuantizedWeight(weight: weight, scales: scales, biases: -scales)
    }

    /// 埋め込み済みの SentencePiece モデル。
    func vocabulary() throws -> Data {
        try bytes("vocab")
    }
}
