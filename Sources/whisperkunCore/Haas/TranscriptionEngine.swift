import Foundation

/// 文字起こしに使う音声認識エンジン。
public enum TranscriptionEngine: String, CaseIterable, Sendable {
    /// Apple の Speech framework（SpeechAnalyzer）。多言語・追加ダウンロード不要。
    case apple
    /// Haas-ja（MLX でオンデバイス実行。版は `HaasModelVersion`）。日本語専用・モデルの取得が必要。
    case haas

    /// 実際に使うエンジンを決める。Haas は日本語ロケールかつモデル取得済みのときだけ使い、
    /// それ以外は Apple にフォールバックする（録音自体は必ず行えるようにする）。
    public static func resolve(preferred: TranscriptionEngine, localeID: String, haasModelReady: Bool) -> TranscriptionEngine {
        guard preferred == .haas else { return .apple }
        return supportsHaas(localeID: localeID) && haasModelReady ? .haas : .apple
    }

    /// Haas が対応するロケール（日本語）か。
    public static func supportsHaas(localeID: String) -> Bool {
        Locale(identifier: localeID).language.languageCode == .japanese
    }
}

/// Haas-ja モデルの版。版ごとの配布ファイル（取得元のコミットとハッシュを固定して改変や差し替えを検出する）、
/// 保存先、読み込み方を持つ。
public enum HaasModelVersion: String, CaseIterable, Sendable {
    /// Haas-ja-v1.0 を三値に圧縮した非公式版（約 175MB）。
    case v1_0 = "v1.0"
    /// Haas-ja-v1.5 の MLX 変換版（bf16・約 1.2GB）。読み込み時にエンコーダを 4bit 量子化する。
    case v1_5 = "v1.5"

    /// 配布ファイル 1 つ。
    public struct File: Sendable, Equatable {
        public let name: String
        public let sha256: String
        public let byteCount: Int64
        public let downloadURL: URL
    }

    /// 取得元の Hugging Face リポジトリ。
    public var repository: String {
        switch self {
        case .v1_0: "StudioYebisu-ship-it/Haas-ja-v1.0-Ternary"
        case .v1_5: "basyauma-tech/Haas-ja-v1.5-mlx"
        }
    }

    /// 取得元のコミット（固定）。
    public var revision: String {
        switch self {
        case .v1_0: "ca524571ffb88d048abf3fba3211e2e2d1fad9e4"
        case .v1_5: "0d3f1f359cf680cbdb86f47b558cde7e6bd3c31c"
        }
    }

    public var files: [File] {
        switch self {
        case .v1_0:
            [file("haas-ja-ternary.safetensors",
                  sha256: "d213d05ce39b86a345ed165eec036d3620b040c0945ca66508297b98d3b5d84f", bytes: 174_627_045)]
        case .v1_5:
            [file("model.safetensors",
                  sha256: "5cdf547df8425e503a07e1e2427078d4dd92a6b2c57b3632a256c65141c7fa77", bytes: 1_231_828_672),
             file("tokenizer.model",
                  sha256: "52c26a73ac9dcb40088efdbc1861739b7c2af2b2f20eb5ef365f6c8704c020bf", bytes: 279_608)]
        }
    }

    /// 重みファイル名（`HaasModel` に渡すもの。トークナイザは同じフォルダから読まれる）。
    public var weightsFileName: String {
        switch self {
        case .v1_0: "haas-ja-ternary.safetensors"
        case .v1_5: "model.safetensors"
        }
    }

    /// Models フォルダ内の保存先サブフォルダ。v1.0 は従来どおり Models 直下（取得済みのものを使い続けるため）。
    public var subfolder: String? {
        switch self {
        case .v1_0: nil
        case .v1_5: "Haas-ja-v1.5"
        }
    }

    /// 浮動小数の重みを読み込み時に量子化するビット数（nil は量子化しない／三値でもともと 2bit）。
    public var linearBits: Int? {
        switch self {
        case .v1_0: nil
        case .v1_5: 4
        }
    }

    /// `intended` 出力（フィラーや言い直しを除く）に対応しているか。
    public var supportsIntended: Bool { self == .v1_5 }

    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.byteCount } }

    public var pageURL: URL { URL(string: "https://huggingface.co/\(repository)")! }

    /// 保存済みの設定値から版を決める。未設定なら、取得済みの v1.0 があるユーザーは v1.0
    /// （更新で勝手に Apple のエンジンへ落ちないように）、それ以外は v1.5。
    public static func defaultVersion(storedRawValue: String?, legacyModelExists: Bool) -> HaasModelVersion {
        if let stored = storedRawValue.flatMap(HaasModelVersion.init(rawValue:)) { return stored }
        if storedRawValue == nil, legacyModelExists { return .v1_0 }
        return .v1_5
    }

    private func file(_ name: String, sha256: String, bytes: Int64) -> File {
        File(name: name, sha256: sha256, byteCount: bytes,
             downloadURL: URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(name)")!)
    }
}
