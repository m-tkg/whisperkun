import Foundation

/// safetensors ファイルのヘッダー（先頭 8 バイトの長さ＋JSON）を解析する純ロジック。
///
/// 形式: `[u64 LE ヘッダー長][JSON ヘッダー][テンソル本体...]`。JSON は
/// `{"name": {"dtype": "BF16", "shape": [..], "data_offsets": [begin, end]}, "__metadata__": {...}}`。
/// `data_offsets` はテンソル本体領域の先頭（= 8 + ヘッダー長）からの相対位置。
public struct SafetensorsHeader: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let dtype: String
        public let shape: [Int]
        /// ファイル先頭からの絶対バイト範囲。
        public let range: Range<Int>
    }

    public enum ParseError: Error, Equatable {
        case truncated
        case invalidJSON
        case invalidEntry(String)
    }

    public let entries: [String: Entry]
    public let metadata: [String: String]

    /// ファイル全体（または少なくともヘッダーを含む先頭部分）から解析する。
    /// `fileSize` を渡すと、各テンソル範囲がファイル内に収まるかも検証する。
    public init(data: Data, fileSize: Int? = nil) throws {
        guard data.count >= 8 else { throw ParseError.truncated }
        let length = data.prefix(8).enumerated().reduce(UInt64(0)) { acc, item in
            acc | (UInt64(item.element) << (8 * UInt64(item.offset)))
        }
        guard length <= UInt64(Int.max - 8), data.count >= 8 + Int(length) else {
            throw ParseError.truncated
        }
        let bodyStart = 8 + Int(length)
        let json = data.subdata(in: data.startIndex + 8 ..< data.startIndex + bodyStart)
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw ParseError.invalidJSON
        }
        var entries: [String: Entry] = [:]
        var metadata: [String: String] = [:]
        for (key, value) in object {
            if key == "__metadata__" {
                for (mk, mv) in value as? [String: Any] ?? [:] {
                    if let s = mv as? String { metadata[mk] = s }
                }
                continue
            }
            guard let dict = value as? [String: Any],
                  let dtype = dict["dtype"] as? String,
                  let shape = dict["shape"] as? [Int],
                  let offsets = dict["data_offsets"] as? [Int], offsets.count == 2,
                  offsets[0] >= 0, offsets[0] <= offsets[1]
            else { throw ParseError.invalidEntry(key) }
            let range = bodyStart + offsets[0] ..< bodyStart + offsets[1]
            if let fileSize, range.upperBound > fileSize { throw ParseError.invalidEntry(key) }
            entries[key] = Entry(dtype: dtype, shape: shape, range: range)
        }
        self.entries = entries
        self.metadata = metadata
    }
}
