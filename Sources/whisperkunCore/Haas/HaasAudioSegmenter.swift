/// Haas の入力（16kHz モノラル）を 30 秒以下の区間へ分ける純ロジック。
///
/// 参照実装（haas.py `segments`）と同じ規則: 30 秒を超える間は、22 秒〜上限の範囲を
/// 640 サンプル（40ms）ブロックに区切り、平均二乗が最小のブロック中央で切る。
/// 上限は 30 秒と「残り 1 秒を残す位置」の小さい方。
public enum HaasAudioSegmenter {
    public static let sampleRate = 16_000
    static let block = 640

    /// 区間の境界（サンプル位置の範囲）を返す。空入力なら 1 区間（空範囲）。
    public static func ranges(_ samples: [Float]) -> [Range<Int>] {
        samples.withUnsafeBufferPointer { ranges($0) }
    }

    public static func ranges(_ samples: UnsafeBufferPointer<Float>) -> [Range<Int>] {
        let limit = 30 * sampleRate
        let searchStart = 22 * sampleRate
        var result: [Range<Int>] = []
        var start = 0
        while samples.count - start > limit {
            let remaining = samples.count - start
            let stop = min(limit, remaining - sampleRate)
            let end = stop - stop % block
            var bestIndex = 0
            var bestEnergy = Float.infinity
            var blockIndex = 0
            var offset = searchStart
            while offset + block <= end {
                var energy: Float = 0
                for i in 0..<block {
                    let v = samples[start + offset + i]
                    energy += v * v
                }
                energy /= Float(block)
                // argmin は最初の最小値を採る（torch.argmin と同じ）。
                if energy < bestEnergy {
                    bestEnergy = energy
                    bestIndex = blockIndex
                }
                blockIndex += 1
                offset += block
            }
            let cut = searchStart + bestIndex * block + block / 2
            result.append(start ..< start + cut)
            start += cut
        }
        result.append(start ..< samples.count)
        return result
    }
}
