import SwiftUI
import whisperkunCore

struct GeneralSettingsView: View {
    @Bindable var appState: AppState

    /// ログイン項目トグルの表示状態。システム（`SMAppService`）を真実の源とし、
    /// 操作のたびに読み直すためのローカルキャッシュ。
    @State private var launchAtLogin = LaunchAtLoginService.isEnabled
    /// 登録/解除に失敗したときのメッセージ。
    @State private var launchAtLoginError: String?

    /// AI整形が使えない理由（nil は利用可）。Apple Intelligence のモデル準備は表示中に終わることが
    /// あるため、表示中は定期的に読み直す（`SystemLanguageModel.availability` は変化を通知しない）。
    @State private var aiUnavailableReason: String?

    /// 接続中の入力デバイス一覧。表示中は抜き差しに追従する。
    @State private var inputDevices: [AudioInputDevice] = []
    /// デバイス構成の変化監視（表示中だけ購読する）。
    @State private var deviceMonitor = AudioInputDeviceMonitor()

    /// 文字起こしの選択肢（よく使う言語）。
    private let locales: [(id: String, label: String)] = [
        ("ja-JP", "日本語"),
        ("en-US", "英語 (US)"),
        ("zh-CN", "中国語 (簡体)"),
        ("ko-KR", "韓国語"),
    ]

    var body: some View {
        Form {
            Section("起動") {
                Toggle("ログイン時に自動起動する", isOn: Binding(
                    get: { launchAtLogin },
                    set: { setLaunchAtLogin($0) }
                ))

                if let error = launchAtLoginError {
                    Text("設定に失敗しました: \(error)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("AI整形") {
                Toggle("Foundation Models で整形する", isOn: Binding(
                    get: { appState.settings.aiFormattingEnabled },
                    set: { appState.settings.aiFormattingEnabled = $0; appState.applySettings() }
                ))
                // 利用不可でもオン/オフは切り替えられるようにする（オフにできず固まるのを防ぐ）。
                // オンのまま利用不可なら、整形は行わず認識結果をそのまま入力する。

                if let reason = aiUnavailableReason {
                    Text("利用不可: \(reason)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("文字起こし") {
                TranscriptionEngineRows(appState: appState)

                Picker("マイク", selection: Binding(
                    get: { appState.settings.inputDeviceUID },
                    set: { selectInputDevice(uid: $0) }
                )) {
                    Text("システム既定").tag(String?.none)
                    ForEach(inputDevices) { device in
                        // デバイス名はシステム提供の固有名なので翻訳しない。
                        Text(verbatim: device.name).tag(String?.some(device.uid))
                    }
                    if let missing = missingDevice {
                        Text("\(missing.name)（未接続）").tag(String?.some(missing.uid))
                    }
                }

                Picker("既定の言語", selection: Binding(
                    get: { appState.settings.defaultLocaleID },
                    set: { appState.settings.defaultLocaleID = $0; appState.applySettings() }
                )) {
                    ForEach(locales, id: \.id) { locale in
                        Text(LocalizedStringKey(locale.label)).tag(locale.id)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            launchAtLogin = LaunchAtLoginService.isEnabled
            refreshInputDevices()
            deviceMonitor.start { refreshInputDevices() }
        }
        .onDisappear { deviceMonitor.stop() }
        .task {
            while !Task.isCancelled {
                aiUnavailableReason = appState.dictation.aiUnavailableReason
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// 保存済みだが現在は未接続のデバイス（選択肢に残して再接続時に選択を戻す）。
    private var missingDevice: AudioInputDevice? {
        AudioInputDeviceSelection.missingPreferred(
            available: inputDevices,
            preferredUID: appState.settings.inputDeviceUID,
            preferredName: appState.settings.inputDeviceName
        )
    }

    private func refreshInputDevices() {
        inputDevices = AudioInputDeviceService.availableInputDevices()
    }

    /// マイクの選択を保存する。未接続時の表示用に名前も一緒に保持する。
    private func selectInputDevice(uid: String?) {
        appState.settings.inputDeviceUID = uid
        appState.settings.inputDeviceName = uid.flatMap { uid in
            inputDevices.first { $0.uid == uid }?.name ?? missingDevice?.name
        }
        appState.applySettings()
    }

    /// ログイン項目の登録/解除を行い、結果でトグルとエラー表示を更新する。
    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLoginService.setEnabled(enabled)
            launchAtLoginError = nil
        } catch {
            launchAtLoginError = error.localizedDescription
        }
        // システム側の実際の状態に合わせて表示を確定する。
        launchAtLogin = LaunchAtLoginService.isEnabled
    }
}
