import Foundation
import Testing
@testable import whisperkunCore

@Suite struct TernaryPackingTests {
    /// 参照実装の LUT: 桁は下位から、0/1/2 → -1/0/+1。
    @Test func 展開は参照実装と同じ桁順() {
        // 5 = 2 + 1·3 → 桁 [2,1,0,0,0] → [+1, 0, -1, -1, -1]
        #expect(TernaryPacking.expandTernary([5], count: 5) == [1, 0, -1, -1, -1])
        // 242 = 22222(3) → 全部 +1
        #expect(TernaryPacking.expandTernary([242], count: 5) == [1, 1, 1, 1, 1])
        #expect(TernaryPacking.expandTernary([0, 0], count: 7) == Array(repeating: -1, count: 7))
    }

    @Test func 再パックは2bitを下位から詰める() {
        // 16 要素 = 4 バイト分（20 trit 中 16 を使う）。
        var bytes: [UInt8] = []
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<40 { bytes.append(UInt8.random(in: 0..<243, using: &rng)) }
        let count = 192 // 40 バイト = 200 trit のうち 192（16 の倍数）
        let expanded = TernaryPacking.expandTernary(bytes, count: count)
        let packed = TernaryPacking.repackTernary(bytes, count: count)
        #expect(packed.count == count / 16)
        for i in 0..<count {
            let q = (packed[i / 16] >> (2 * UInt32(i % 16))) & 3
            // q = 値 + 1（scale·q + bias、bias = -scale で元の値に戻る）
            #expect(Int(q) - 1 == Int(expanded[i]), "index \(i)")
        }
    }
}

@Suite struct SafetensorsHeaderTests {
    private func file(json: String, body: Int) -> Data {
        var data = Data()
        var length = UInt64(json.utf8.count).littleEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(contentsOf: Array(json.utf8))
        data.append(Data(count: body))
        return data
    }

    @Test func エントリとメタデータを読む() throws {
        let json = #"{"__metadata__":{"format":"x"},"a":{"dtype":"BF16","shape":[2,3],"data_offsets":[0,12]},"b":{"dtype":"U8","shape":[4],"data_offsets":[12,16]}}"#
        let data = file(json: json, body: 16)
        let header = try SafetensorsHeader(data: data, fileSize: data.count)
        let base = 8 + json.utf8.count
        #expect(header.metadata == ["format": "x"])
        #expect(header.entries["a"] == .init(dtype: "BF16", shape: [2, 3], range: base ..< base + 12))
        #expect(header.entries["b"]?.range == base + 12 ..< base + 16)
    }

    @Test func 範囲がファイル外ならエラー() {
        let json = #"{"a":{"dtype":"U8","shape":[4],"data_offsets":[0,40]}}"#
        let data = file(json: json, body: 4)
        #expect(throws: SafetensorsHeader.ParseError.invalidEntry("a")) {
            try SafetensorsHeader(data: data, fileSize: data.count)
        }
    }

    @Test func 短すぎるとtruncated() {
        #expect(throws: SafetensorsHeader.ParseError.truncated) {
            try SafetensorsHeader(data: Data([1, 2, 3]))
        }
    }
}

@Suite struct SentencePieceDecoderTests {
    /// 最小の ModelProto を組み立てる（field 1 に piece(1)/score(2)/type(3)）。
    private func proto(_ pieces: [(String, Int)]) -> Data {
        var out: [UInt8] = []
        func varint(_ v: Int, into buf: inout [UInt8]) {
            var v = UInt64(v)
            repeat {
                var b = UInt8(v & 0x7F)
                v >>= 7
                if v != 0 { b |= 0x80 }
                buf.append(b)
            } while v != 0
        }
        for (text, type) in pieces {
            var sub: [UInt8] = []
            sub.append(0x0A); varint(text.utf8.count, into: &sub); sub.append(contentsOf: Array(text.utf8))
            sub.append(0x15); sub.append(contentsOf: [0, 0, 0, 0]) // score (fixed32)
            sub.append(0x18); varint(type, into: &sub)
            out.append(0x0A); varint(sub.count, into: &out); out.append(contentsOf: sub)
        }
        // 未知フィールド（trainer_spec 相当）はスキップされる
        out.append(contentsOf: [0x12, 0x02, 0x08, 0x01])
        return Data(out)
    }

    @Test func ピースとバイトを復号する() throws {
        let decoder = try SentencePieceDecoder(modelProto: proto([
            ("<unk>", 2), ("<s>", 3), ("\u{2581}今日", 1), ("は", 1), ("<0xE3>", 6), ("<0x81>", 6), ("<0x82>", 6),
        ]))
        #expect(decoder.pieces.count == 7)
        // 先頭の ▁ は取り除き、バイト列 E3 81 82 は「あ」になる。制御記号は出力しない。
        #expect(decoder.decode([1, 2, 3, 4, 5, 6]) == "今日はあ")
        #expect(decoder.decode([0]) == "\u{2047} ")
        #expect(decoder.decode([99]) == "")
    }

    @Test func 途中の空白は残す() {
        let decoder = SentencePieceDecoder(pieces: [
            .init(text: "\u{2581}Hello", type: .normal), .init(text: "\u{2581}world", type: .normal),
        ])
        #expect(decoder.decode([0, 1]) == "Hello world")
    }
}

@Suite struct HaasAudioSegmenterTests {
    @Test func 三十秒以下は一区間() {
        let samples = [Float](repeating: 0.1, count: 30 * 16_000)
        #expect(HaasAudioSegmenter.ranges(samples) == [0 ..< 30 * 16_000])
        #expect(HaasAudioSegmenter.ranges([]) == [0 ..< 0])
    }

    @Test func 最も静かなブロックの中央で切る() {
        var samples = [Float](repeating: 0.5, count: 40 * 16_000)
        // 25 秒付近のブロック（640 境界に揃える）を無音にする
        let quietBlock = (25 * 16_000 - 22 * 16_000) / 640
        let quietStart = 22 * 16_000 + quietBlock * 640
        for i in quietStart ..< quietStart + 640 { samples[i] = 0 }
        let ranges = HaasAudioSegmenter.ranges(samples)
        #expect(ranges.count == 2)
        #expect(ranges[0] == 0 ..< quietStart + 320)
        #expect(ranges[1] == quietStart + 320 ..< samples.count)
    }

    @Test func 長い入力は全区間が三十秒以下() {
        let samples = (0 ..< 95 * 16_000).map { Float(sin(Double($0) * 0.01)) }
        let ranges = HaasAudioSegmenter.ranges(samples)
        #expect(ranges.first?.lowerBound == 0)
        #expect(ranges.last?.upperBound == samples.count)
        for (a, b) in zip(ranges, ranges.dropFirst()) { #expect(a.upperBound == b.lowerBound) }
        for r in ranges { #expect(r.count <= 30 * 16_000) }
    }
}

@Suite struct TDTGreedyDecoderTests {
    @Test func 非blankは予測網を進めblankは進めない() {
        // 台本: t=0 で A(継続0)、t=0 で blank(継続0→1 に補正)、t=1 で B(継続 2)、t=3 で終了
        let script: [TDTGreedyDecoder.Step] = [
            .init(token: 1, duration: 0), .init(token: 9, duration: 0), .init(token: 2, duration: 2),
        ]
        var stepIndex = 0
        var frames: [Int] = []
        var advanced: [Int] = []
        let tokens = TDTGreedyDecoder.decode(frames: 3, blank: 9, initial: 0, joint: { t, _ in
            frames.append(t)
            defer { stepIndex += 1 }
            return script[stepIndex]
        }, advance: { state, token in
            advanced.append(token)
            return state + 1
        })
        #expect(tokens == [1, 2])
        #expect(frames == [0, 0, 1])
        // 最後の B で t が終端に達するため、予測網は A のぶんだけ進む
        #expect(advanced == [1])
    }

    @Test func 同一フレームの連続出力は上限で打ち切る() {
        var calls = 0
        let tokens = TDTGreedyDecoder.decode(frames: 1, blank: 0, initial: (), joint: { _, _ in
            calls += 1
            return .init(token: 5, duration: 0)
        }, advance: { _, _ in () })
        // 10 個目で継続が 1 に補正されて終端へ進む
        #expect(tokens.count == TDTGreedyDecoder.maxSymbolsPerFrame)
        #expect(calls == TDTGreedyDecoder.maxSymbolsPerFrame)
    }

    @Test func フレーム0なら何もしない() {
        let tokens = TDTGreedyDecoder.decode(frames: 0, blank: 0, initial: (), joint: { _, _ in
            Issue.record("joint should not be called")
            return .init(token: 0, duration: 1)
        }, advance: { _, _ in () })
        #expect(tokens.isEmpty)
    }
}

@Suite struct TranscriptionEngineTests {
    @Test func Haasは日本語かつモデル取得済みのときだけ使う() {
        #expect(TranscriptionEngine.resolve(preferred: .haas, localeID: "ja-JP", haasModelReady: true) == .haas)
        #expect(TranscriptionEngine.resolve(preferred: .haas, localeID: "ja", haasModelReady: true) == .haas)
        #expect(TranscriptionEngine.resolve(preferred: .haas, localeID: "ja-JP", haasModelReady: false) == .apple)
        #expect(TranscriptionEngine.resolve(preferred: .haas, localeID: "en-US", haasModelReady: true) == .apple)
        #expect(TranscriptionEngine.resolve(preferred: .apple, localeID: "ja-JP", haasModelReady: true) == .apple)
    }

    @Test func 取得URLはコミット固定() {
        for version in HaasModelVersion.allCases {
            #expect(!version.files.isEmpty)
            for file in version.files {
                #expect(file.downloadURL.absoluteString.contains("/resolve/\(version.revision)/\(file.name)"))
                #expect(file.sha256.count == 64)
                #expect(file.byteCount > 0)
            }
        }
    }

    @Test func 合計サイズは各ファイルの和() {
        for version in HaasModelVersion.allCases {
            #expect(version.totalBytes == version.files.reduce(0) { $0 + $1.byteCount })
        }
    }

    @Test func v1_0は従来の場所と同じファイル名() {
        // 既存ユーザーが取得済みの v1.0 をそのまま使えるよう、保存先（Models 直下）とファイル名を変えない。
        #expect(HaasModelVersion.v1_0.subfolder == nil)
        #expect(HaasModelVersion.v1_0.weightsFileName == "haas-ja-ternary.safetensors")
        #expect(HaasModelVersion.v1_0.linearBits == nil)
        #expect(!HaasModelVersion.v1_0.supportsIntended)
    }

    @Test func v1_5は専用フォルダに置き4bitで読み込む() {
        #expect(HaasModelVersion.v1_5.subfolder != nil)
        #expect(HaasModelVersion.v1_5.files.contains { $0.name == "tokenizer.model" })
        #expect(HaasModelVersion.v1_5.files.contains { $0.name == HaasModelVersion.v1_5.weightsFileName })
        #expect(HaasModelVersion.v1_5.linearBits == 4)
        #expect(HaasModelVersion.v1_5.supportsIntended)
    }

    @Test func 版の既定は取得済みのv1_0があればv1_0() {
        // 既存ユーザーはそのまま v1.0 を使い続け（勝手に Apple へ落ちない）、新規は v1.5。
        #expect(HaasModelVersion.defaultVersion(storedRawValue: nil, legacyModelExists: true) == .v1_0)
        #expect(HaasModelVersion.defaultVersion(storedRawValue: nil, legacyModelExists: false) == .v1_5)
        #expect(HaasModelVersion.defaultVersion(storedRawValue: "v1.0", legacyModelExists: false) == .v1_0)
        #expect(HaasModelVersion.defaultVersion(storedRawValue: "v1.5", legacyModelExists: true) == .v1_5)
        #expect(HaasModelVersion.defaultVersion(storedRawValue: "bogus", legacyModelExists: false) == .v1_5)
    }
}
