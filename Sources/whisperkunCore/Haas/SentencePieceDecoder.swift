import Foundation

/// SentencePiece のモデル（ModelProto のシリアライズ）からピース表を読み、
/// トークン ID 列を文字列へ戻す純ロジック（デコード専用の最小実装）。
///
/// 対応範囲: NORMAL / USER_DEFINED はピース文字列（`▁` を空白に）、BYTE（`<0xXX>`）は
/// バイトとして連結して UTF-8 復号、CONTROL / UNUSED は出力しない、UNKNOWN は ` ⁇ `。
/// 先頭の空白（dummy prefix 由来）は 1 つ取り除く。
public struct SentencePieceDecoder: Sendable {
    public enum PieceType: Int, Sendable {
        case normal = 1, unknown = 2, control = 3, userDefined = 4, unused = 5, byte = 6
    }

    public struct Piece: Sendable, Equatable {
        public let text: String
        public let type: PieceType
    }

    public enum ParseError: Error, Equatable {
        case malformed
    }

    public let pieces: [Piece]

    public init(pieces: [Piece]) {
        self.pieces = pieces
    }

    /// ModelProto のバイト列から読み込む（field 1 = repeated SentencePiece）。
    public init(modelProto data: Data) throws {
        var reader = ProtoReader(bytes: [UInt8](data))
        var pieces: [Piece] = []
        while !reader.isAtEnd {
            let (field, wire) = try reader.readKey()
            if field == 1 && wire == 2 {
                let sub = try reader.readLengthDelimited()
                pieces.append(try Self.parsePiece(sub))
            } else {
                try reader.skip(wire: wire)
            }
        }
        self.pieces = pieces
    }

    private static func parsePiece(_ bytes: ArraySlice<UInt8>) throws -> Piece {
        var reader = ProtoReader(bytes: Array(bytes))
        var text = ""
        var type = PieceType.normal
        while !reader.isAtEnd {
            let (field, wire) = try reader.readKey()
            switch (field, wire) {
            case (1, 2):
                let raw = try reader.readLengthDelimited()
                text = String(decoding: raw, as: UTF8.self)
            case (3, 0):
                type = PieceType(rawValue: Int(try reader.readVarint())) ?? .normal
            default:
                try reader.skip(wire: wire)
            }
        }
        return Piece(text: text, type: type)
    }

    /// トークン ID 列を文字列に戻す。範囲外の ID は無視する。
    public func decode(_ ids: [Int]) -> String {
        var bytes: [UInt8] = []
        for id in ids where pieces.indices.contains(id) {
            let piece = pieces[id]
            switch piece.type {
            case .control, .unused:
                continue
            case .byte:
                if let value = Self.byteValue(piece.text) { bytes.append(value) }
            case .unknown:
                bytes.append(contentsOf: Array(" \u{2047} ".utf8))
            case .normal, .userDefined:
                bytes.append(contentsOf: Array(piece.text.replacingOccurrences(of: "\u{2581}", with: " ").utf8))
            }
        }
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasPrefix(" ") { text.removeFirst() }
        return text
    }

    /// `<0xAB>` 形式のバイトピースを値にする。
    static func byteValue(_ text: String) -> UInt8? {
        guard text.count == 6, text.hasPrefix("<0x"), text.hasSuffix(">") else { return nil }
        return UInt8(text.dropFirst(3).dropLast(), radix: 16)
    }
}

/// protobuf ワイヤ形式の最小リーダー（varint / length-delimited / fixed のスキップのみ）。
struct ProtoReader {
    let bytes: [UInt8]
    var index = 0

    var isAtEnd: Bool { index >= bytes.count }

    mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard index < bytes.count, shift < 64 else { throw SentencePieceDecoder.ParseError.malformed }
            let byte = bytes[index]
            index += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
    }

    mutating func readKey() throws -> (field: Int, wire: Int) {
        let key = try readVarint()
        return (Int(key >> 3), Int(key & 7))
    }

    mutating func readLengthDelimited() throws -> ArraySlice<UInt8> {
        let length = Int(try readVarint())
        guard length >= 0, index + length <= bytes.count else { throw SentencePieceDecoder.ParseError.malformed }
        defer { index += length }
        return bytes[index ..< index + length]
    }

    mutating func skip(wire: Int) throws {
        switch wire {
        case 0: _ = try readVarint()
        case 1: try advance(8)
        case 2: _ = try readLengthDelimited()
        case 5: try advance(4)
        default: throw SentencePieceDecoder.ParseError.malformed
        }
    }

    private mutating func advance(_ count: Int) throws {
        guard index + count <= bytes.count else { throw SentencePieceDecoder.ParseError.malformed }
        index += count
    }
}
