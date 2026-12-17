import Foundation

/// 文字起こしに使う音声認識エンジン。
public enum TranscriptionEngine: String, CaseIterable, Sendable {
    /// Apple の Speech framework（SpeechAnalyzer）。多言語・追加ダウンロード不要。
    case apple
    /// Haas-ja-v1.0-Ternary（MLX でオンデバイス実行）。日本語専用・モデルの取得が必要。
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

/// Haas-ja-v1.0-Ternary の配布ファイル情報。改変や差し替えを検出するため、
/// 取得元のコミットとファイルのハッシュを固定する。
public enum HaasModelInfo {
    public static let fileName = "haas-ja-ternary.safetensors"
    public static let repository = "StudioYebisu-ship-it/Haas-ja-v1.0-Ternary"
    public static let revision = "ca524571ffb88d048abf3fba3211e2e2d1fad9e4"
    public static let sha256 = "d213d05ce39b86a345ed165eec036d3620b040c0945ca66508297b98d3b5d84f"
    public static let byteCount: Int64 = 174_627_045
    public static let downloadURL = URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(fileName)")!
    public static let pageURL = URL(string: "https://huggingface.co/\(repository)")!
}
