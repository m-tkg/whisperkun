import SwiftUI
import whisperkunCore

/// 「一般」タブ「文字起こし」セクション内の、音声認識エンジン選択と Haas-ja モデルの取得・削除。
/// 設定ウィンドウは高さ固定のため、独立セクションにして下に置くとスクロールしないと見えない。
/// 文字起こしセクションの先頭に行として埋め込む。
struct TranscriptionEngineRows: View {
    @Bindable var appState: AppState

    private var store: HaasModelStore { appState.haasModels }

    var body: some View {
        Group {
            Picker("音声認識エンジン", selection: Binding(
                get: { appState.settings.transcriptionEngine },
                set: { appState.settings.transcriptionEngine = $0; appState.applySettings() }
            )) {
                Text("Apple（標準）").tag(TranscriptionEngine.apple)
                Text("Haas-ja（日本語・高精度）").tag(TranscriptionEngine.haas)
            }

            if appState.settings.transcriptionEngine == .haas {
                modelRow
                notice
            }
        }
    }

    @ViewBuilder
    private var modelRow: some View {
        switch store.state {
        case .notDownloaded:
            LabeledContent("モデル") {
                Button("ダウンロード（175MB）") { store.download() }
            }
        case .downloading(let progress):
            LabeledContent("モデル") {
                HStack {
                    ProgressView(value: progress)
                        .frame(width: 140)
                    Text(verbatim: "\(Int(progress * 100))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button("キャンセル") { store.cancelDownload() }
                }
            }
        case .verifying:
            LabeledContent("モデル") {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("検証中…").foregroundStyle(.secondary)
                }
            }
        case .ready:
            LabeledContent("モデル") {
                HStack {
                    Text("取得済み").foregroundStyle(.secondary)
                    Button("削除") { store.delete() }
                }
            }
        case .failed(let message):
            LabeledContent("モデル") {
                Button("再試行") { store.download() }
            }
            Text("ダウンロードに失敗しました: \(message)")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var notice: some View {
        if !TranscriptionEngine.supportsHaas(localeID: appState.settings.defaultLocaleID) {
            Text("Haas-ja は日本語専用です。日本語以外の言語では Apple のエンジンを使います。")
                .font(.caption)
                .foregroundStyle(.orange)
        } else if !store.isReady {
            Text("モデルを取得するまでは Apple のエンジンを使います。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Text("Haas-ja-v1.0-Ternary（Apache-2.0）を Mac 上の GPU で動かします。音声は外部に送信されません。")
            .font(.caption)
            .foregroundStyle(.secondary)
        Link("モデルの配布ページ", destination: HaasModelInfo.pageURL)
            .font(.caption)
    }
}
