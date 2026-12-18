# whisperkun

macOS のメニューバー常駐型の音声入力（ディクテーション）アプリ。ホットキーで録音し、
**オンデバイス**で文字起こし → 後処理（用語辞書の置換・AI整形）→ 前面アプリへ自動入力する。

- オンデバイス文字起こし（Speech framework / `SpeechAnalyzer`）
- 日本語向けの高精度エンジン **Haas-ja** を選択可能（Apache-2.0）。MLX で Mac の GPU 上に移植・実行する
  （設定 > 一般 > 音声認識エンジン で版を選び、モデルを取得して切り替え）。
  - **v1.5**（[Haas-ja-v1.5-mlx](https://huggingface.co/basyauma-tech/Haas-ja-v1.5-mlx)、1.2GB）… 高精度・句読点つき。
    読み込み時に 4bit 量子化（常駐約 350MB）。「フィラーや言い直しを除く」（`intended` 出力）に対応
  - **v1.0**（[Haas-ja-v1.0-Ternary](https://huggingface.co/StudioYebisu-ship-it/Haas-ja-v1.0-Ternary)、175MB）… 軽量
- オンデバイス AI 整形（Foundation Models / Apple Intelligence。フィラー除去・句読点補完など、意味は変えない軽整形）
- 単語単位のユーザー辞書（例: 「カルテ」→「KARTE」。ただし「カルティエ」内では置換しない）
- グローバル修飾キーのホットキー（push-to-talk / トグル、左右の修飾キー・複数同時押し対応）
- 文字起こし履歴、入力先への自動ペースト
- GitHub リリースからの自動アップデート

## インストール

1. [Releases](https://github.com/m-tkg/whisperkun/releases/latest) から `Whisperkun.zip` をダウンロード
2. 展開して `Whisperkun.app` を `/Applications` に移動して起動

アップデートはメニューの「アップデートを確認…」から自己更新できます。

## 動作要件

- macOS 26.0 以降（Apple Intelligence 対応端末だと AI 整形が使える。非対応でも文字起こしは可能）
- マイク / 音声認識 / アクセシビリティ の各権限（初回起動のオンボーディングで案内）

## ビルドと実行

Swift Package Manager 製。XcodeGen は使わない。

```sh
# 初回のみ: mlx-swift の Metal シェーダのコンパイルに必要（Xcode 26 以降は別ダウンロード）
xcodebuild -downloadComponent MetalToolchain

swift build                 # ビルド
swift test                  # テスト（whisperkunCore の純ロジック）
swift run                   # 開発中の直接実行

bash Scripts/bundle.sh      # .app バンドルを生成（既定 release・ad-hoc 署名）
open Whisperkun.app
```

### ローカル検証ビルド

本番アプリ（`com.mtkg.whisperkun`）を既にアクセシビリティ許可済みだと、同じバンドルIDの
ローカルビルドは権限を独立して付与できない。`LOCAL=1` を付けるとバンドルID と表示名を分けた
「whisperkun (Local)」（`com.mtkg.whisperkun.local`）を生成し、システム設定の権限一覧に
本番と別エントリとして並ぶ。

```sh
LOCAL=1 bash Scripts/bundle.sh debug
open "Whisperkun (Local).app"
```

### Haas-ja モデル単体の確認

`haas-cli` で音声ファイルを文字起こしし、結果と処理時間を確認できる（開発用）。

```sh
swift run -c release haas-cli <model.safetensors> audio.wav [--precision float16|bfloat16|float32] [--bits 4|8] [--intended] [--runs N]
# v1.5（mlx 形式）は同じフォルダに tokenizer.model が要る。アプリと同じ条件は --bits 4
```

## アーキテクチャ

純粋ロジックを `whisperkunCore` に分離し、テスト対象にする。Haas-ja の推論は `HaasKit` に置く。

- **whisperkunCore**（ライブラリ / テスト対象）
  - `DictionaryService` … 単語単位の用語置換（`NLTokenizer` の境界に一致する箇所のみ置換）
  - `DictionaryRule` … 置換ルール
  - `Release` … GitHub リリース情報モデル ＋ バージョン比較（`VersionComparator`）
- **HaasKit**（ライブラリ / MLX）… Haas-ja（v1.0-Ternary / v1.5）の推論。log-mel 前処理と FastConformer エンコーダは
  MLX（GPU）、KDA 予測網と TDT joint は Accelerate（CPU）。v1.0 の三値重みは MLX の 2bit 量子化へ誤差なく詰め直し、
  v1.5 の bf16 重みは読み込み時に 4bit affine 量子化する
- **whisperkun**（実行ファイル / AppKit + SwiftUI）
  - `App/` … `WhisperkunApp`（MenuBarExtra ＋ Settings）、`AppState`（ルート状態・SwiftData ブリッジ）
  - `Pipeline/DictationCoordinator` … 録音→文字起こし→後処理→挿入の統括
  - `Services/` … `TranscriptionService`（Speech）、`AIService`（Foundation Models）、
    `TextInsertionService`（ペースト）、`HotkeyService`（CGEventTap）、`PermissionsManager`、
    `SettingsStore`、`BufferConverter`、`UpdateService` / `SelfUpdater`（自動更新）
  - `UI/` … `MenuBarView`、`RecordingHUD`、`OnboardingView`、`ActivationPolicyController`、`Settings/`

データフロー:

```
ホットキー / 手動トグル
  → 録音（AVAudioEngine）＋オンデバイス文字起こし（SpeechAnalyzer または Haas-ja）
  → 後処理（DictationCoordinator）: 辞書置換 → AI整形
  → 前面アプリへ挿入（Cmd+V 合成）
  → 履歴を保存（SwiftData）
```

## 権限・署名

- App Sandbox 無効（他アプリへのペースト / CGEventTap のため）、Hardened Runtime 有効、マイク用エンタイトルメント。
- 配布用の Developer ID 署名・公証（notarization）の設定は [docs/SIGNING.md](docs/SIGNING.md) を参照。

## リリース

`main` への push で GitHub Actions（`.github/workflows/release.yml`）が走り、
`Resources/Info.plist` の `CFBundleShortVersionString` を読んで `v<version>` のタグ付き
リリース（署名・公証済み `Whisperkun.zip`）を作成する。リリースしたいときは Info.plist の
バージョンを上げてマージする。

## ライセンス

未定。
