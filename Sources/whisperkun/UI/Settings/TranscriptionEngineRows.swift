import SwiftUI
import whisperkunCore

/// 「一般」タブ「文字起こし」セクション内の、音声認識エンジン選択と Haas-ja モデルの版選択・取得・削除・出力スタイル。
/// 設定ウィンドウは高さ固定のため、独立セクションにして下に置くとスクロールしないと見えない。
/// 文字起こしセクションの先頭に行として埋め込む。
struct TranscriptionEngineRows: View {
    @Bindable var appState: AppState

    private var store: HaasModelStore { appState.haasModels }
    private var version: HaasModelVersion { appState.settings.haasModelVersion }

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
                Picker("モデルの版", selection: Binding(
                    get: { appState.settings.haasModelVersion },
                    set: { appState.settings.haasModelVersion = $0; appState.applySettings() }
                )) {
                    Text("v1.5（高精度・句読点つき）").tag(HaasModelVersion.v1_5)
                    Text("v1.0（軽量）").tag(HaasModelVersion.v1_0)
                }
                modelRow
                if version.supportsIntended {
                    Toggle("フィラーや言い直しを除く", isOn: Binding(
                        get: { appState.settings.haasIntended },
                        set: { appState.settings.haasIntended = $0; appState.applySettings() }
                    ))
                    Text("「えーと」「あのー」や言い直しを除いて、言おうとした内容で書き起こします。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                notice
            }
        }
    }

    @ViewBuilder
    private var modelRow: some View {
        switch store.state(version) {
        case .notDownloaded:
            LabeledContent("モデル") {
                Button("ダウンロード（\(Self.size(version.totalBytes))）") { store.download(version) }
            }
        case .downloading(let progress):
            LabeledContent("モデル") {
                HStack {
                    ProgressView(value: progress)
                        .frame(width: 140)
                    Text(verbatim: "\(Int(progress * 100))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button("キャンセル") { store.cancelDownload(version) }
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
                    Button("削除") { store.delete(version) }
                }
            }
        case .failed(let message):
            LabeledContent("モデル") {
                Button("再試行") { store.download(version) }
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
        } else if !store.isReady(version) {
            Text("モデルを取得するまでは Apple のエンジンを使います。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Text("\(version.repository)（Apache-2.0）を Mac 上の GPU で動かします。音声は外部に送信されません。")
            .font(.caption)
            .foregroundStyle(.secondary)
        if version.linearBits != nil {
            Text("読み込み時に 4bit に圧縮して使います（メモリ約 350MB）。初回の読み込みは数秒かかります。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Link("モデルの配布ページ", destination: version.pageURL)
            .font(.caption)
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
