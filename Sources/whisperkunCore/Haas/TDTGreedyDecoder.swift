/// TDT（Token-and-Duration Transducer）の貪欲デコード規則（バッチ 1）を表す純ロジック。
///
/// 参照実装（haas.py `decode`）と同じ規則:
/// - 予測網は blank を入力として初期化する。
/// - 各ステップで現在フレーム t と予測網出力から joint を計算し、トークンと継続フレーム数を argmax で選ぶ。
/// - 非 blank を出したときだけ継続 0 を許す（同一フレームで連続 10 個まで）。それ以外は最低 1 進める。
/// - 非 blank を出したら予測網をそのトークンで進める。t が長さ以上になったら終了。
///
/// モデル計算はクロージャで受け取り、ここでは制御の流れだけを持つ（偽モデルでテストできる）。
public enum TDTGreedyDecoder {
    public struct Step: Sendable, Equatable {
        public let token: Int
        public let duration: Int
        public init(token: Int, duration: Int) {
            self.token = token
            self.duration = duration
        }
    }

    /// 同一フレームで継続 0 を許す連続出力数の上限。
    public static let maxSymbolsPerFrame = 10

    /// - Parameters:
    ///   - frames: 有効なエンコーダフレーム数。
    ///   - blank: blank のトークン ID。
    ///   - initial: 予測網の初期状態（blank を入力した直後）。
    ///   - joint: (フレーム, 予測網状態) → 選ばれたトークンと継続フレーム数。
    ///   - advance: (予測網状態, 出力トークン) → 次の予測網状態。
    /// - Returns: 出力した非 blank トークン列。
    public static func decode<State>(
        frames: Int,
        blank: Int,
        initial: State,
        joint: (Int, State) throws -> Step,
        advance: (State, Int) throws -> State
    ) rethrows -> [Int] {
        guard frames > 0 else { return [] }
        var tokens: [Int] = []
        var state = initial
        var t = 0
        var count = 0
        while true {
            let step = try joint(t, state)
            let emit = step.token != blank
            var duration = step.duration
            if emit { count += 1 }
            if !(emit && count < maxSymbolsPerFrame) { duration = max(duration, 1) }
            if duration > 0 { count = 0 }
            t += duration
            if emit { tokens.append(step.token) }
            if t >= frames { break }
            if emit { state = try advance(state, step.token) }
        }
        return tokens
    }
}
