/// Haas-ja-v1.0-Ternary の三値（-1/0/+1）重みを、MLX の 2bit affine 量子化形式へ詰め直す純ロジック。
///
/// 配布形式（`haas-ja-redux-v1`）: 1 バイトに 5 trit を 3 進数で格納（下位桁が先）。
/// 桁 d ∈ {0,1,2} が値 d-1 を表し、32 要素ごとのグループに fp16 スケール s が付く（値 = s·(d-1)）。
///
/// MLX の 2bit affine 量子化は `値 = scale·q + bias`（q ∈ 0...3、UInt32 に 16 個を下位ビットから詰める）。
/// q = d、scale = s、bias = -s とすれば元の値を誤差なく表せる。
public enum TernaryPacking {
    /// 配布ファイルのフォーマット識別子（safetensors メタデータの `format`）。
    public static let format = "haas-ja-redux-v1"

    /// 1 バイト → 5 桁（それぞれ 2bit）を 10bit に並べた値。下位 2bit が最初の桁。
    /// 243 以上は正規の符号化では現れないが、範囲外は 0 桁扱いにならないよう同じ式で埋める。
    static let byteToCodes: [UInt16] = (0..<256).map { byte in
        var value: UInt16 = 0
        var rest = byte
        for digit in 0..<5 {
            value |= UInt16(rest % 3) << (2 * digit)
            rest /= 3
        }
        return value
    }

    /// 三値バイト列を 2bit コード（MLX の UInt32 パック）へ変換する。
    /// - Parameters:
    ///   - bytes: 5 trit/バイトの符号化列。
    ///   - count: 取り出す要素数（`スケール数 × グループ幅`）。16 の倍数であること。
    public static func repackTernary(_ bytes: UnsafeBufferPointer<UInt8>, count: Int) -> [UInt32] {
        precondition(count % 16 == 0, "count must be a multiple of 16")
        precondition(bytes.count * 5 >= count, "not enough ternary bytes")
        let words = count / 16
        return [UInt32](unsafeUninitializedCapacity: words) { out, initialized in
            var acc: UInt64 = 0
            var bits = 0
            var w = 0
            var i = 0
            while w < words {
                acc |= UInt64(byteToCodes[Int(bytes[i])]) << bits
                bits += 10
                i += 1
                if bits >= 32 {
                    out[w] = UInt32(truncatingIfNeeded: acc)
                    acc >>= 32
                    bits -= 32
                    w += 1
                }
            }
            initialized = words
        }
    }

    /// 配列版（テスト・小さな入力向け）。
    public static func repackTernary(_ bytes: [UInt8], count: Int) -> [UInt32] {
        bytes.withUnsafeBufferPointer { repackTernary($0, count: count) }
    }

    /// 参照実装と同じ展開（-1/0/+1 の Int8 列）。検証用。
    public static func expandTernary(_ bytes: [UInt8], count: Int) -> [Int8] {
        var out: [Int8] = []
        out.reserveCapacity(count)
        for byte in bytes {
            var rest = Int(byte)
            for _ in 0..<5 {
                guard out.count < count else { return out }
                out.append(Int8(rest % 3) - 1)
                rest /= 3
            }
        }
        return out
    }
}
