# 取得キャッシュの状態モデル（fetch-cache）

2026-11-05 の "?" リング不具合（1回の取得失敗で前回値が消える）の修正に対する状態モデル。
対象は `MultiUsageService` / `ClaudeCLIUsage` → `MultiUsageStore.retainingStaleValues` の流れ。

## 日本語でのルール（不変条件の元になる文）

1. リングに「?」を出してよいのは、(a) 直近5時間に良い取得値がない、(b) リセット時刻を過ぎている、(c) ログアウトしている、のいずれかの場合だけ。
2. 一時的な失敗（タイムアウト、起動失敗、通信エラー、プロバイダエラー・HTTP 5xx/429、パース失敗）では前回の良い値を保持し（観測から5分までは通常の濃さ、超えたら「Stale」表示）、5時間またはリセット期限まで示し続ける。
3. ログアウト（CLI が not logged in / unauthorized / 401 / no credentials / login required / please log in / not authenticated を明示）では前回値を保持せず「?」とする。ログアウトは一時失敗として再試行しない。
4. 逆に、ログアウト中か、値の期限（5時間またはリセット）が切れているのに数値を示してはならない。
5. CodexBar の一時的な失敗は最大2回（約2秒後、続けて約5秒後。ゆらぎあり）再試行する。部分結果として使える出力（複数アカウントの一部のみ失敗）は再試行しない。ただし直接取得が HTTP 429 の間（Retry-After、既定5分・最大30分、認証情報が変われば解除）は、z.ai は直接取得も CodexBar も呼ばず、Claude は CodexBar への切り替えを5分に1回までにする。
6. 失敗の診断のため、1失敗につき1行（時刻・プロバイダ・理由・終了コード・マスク済みメッセージ）を `fetch-failures.log` に追記する。秘密は決して書かない。

## リングの見え方の区別

| 見え方 | 意味 | 条件 |
|---|---|---|
| 通常の濃さ＋数値 | 最新値、または猶予内の前回値 | 取得成功、または一時的失敗でも観測から5分以内（`MultiUsageStore.staleGrace`） |
| 全体が55%の濃さ（Stale） | 取得に失敗し、古い前回値を表示中 | 一時的失敗が続き、観測から5分超。5時間またはリセット時刻まで保持 |
| 灰色のリング＋錠前＋リセット時刻 | **取得は正常**で、枠を使い切っている | 残量0.5%未満の枠があり、そのリセットが未来（`quotaBlock`）。週間枠に限らず5時間枠でも出る。z.ai は5時間枠だけで判定 |
| 「?」 | 示せる値がない | 上のルール1 |

錠前と薄暗化は別々に判定する。錠前だけなら取得の不具合ではない。使い切った枠の取得が5分を超えて失敗し続けると、錠前のまま薄くなる。
Gemini アプリの保持と停止の条件は別にある（[gemini-usage-recovery.md](gemini-usage-recovery.md)）。

## 取得経路と更新スケジュール（2026-12-22 刷新）

刷新前は全プロバイダを1つのバッチで取得していたため、遅いプロバイダや未設定のプロバイダが全体の更新を止めていた。現在は次のとおり。

### 取得経路

| 対象 | 第1経路 | 予備 |
|---|---|---|
| Claude | OAuth Usage API を `URLSession` で直接読む（`DirectUsageClient`） | CodexBar CLI |
| GLM（z.ai） | quota API を `URLSession` で直接読む（`DirectUsageClient`） | CodexBar CLI |
| Codex / Grok / Antigravity など | CodexBar CLI | なし |
| Gemini アプリ | Aside | 専用プロファイルのヘッドレス Chrome |

- 直接取得が使えない時だけ予備へ移る。HTTP 429 の間の扱いはルール5。`Retry-After` は秒数と HTTP 日付の両方を読む。
- CodexBar CLI のタイムアウトは1回30秒で、Antigravity に限らず共通（`codexBarTimeout`）。再試行はルール5。Claude の予備経路は別の実装で、60秒・再試行なし。
- `claude auth status` の時間切れ（15秒）はログアウトではなく「確認できない」（`.unavailable`）として扱い、キャッシュ済みの値を消さない。

### 更新スケジュール

- **独立更新:** プロバイダごとに取得し、終わったものから表示とウィジェット用 CSV に反映する。
- **`ProviderCircuitBreaker`:** 3回続けて失敗したら 2分 → 5分 → 15分 → 30分 と間隔を空ける。未設定も同じ間隔。直近5時間に成功していれば最大2分。ログアウトは1回目から 5分 → 15分 → 30分。
- **復帰時の再取得:** スリープ復帰と、`NetworkRecoveryMonitor` が検知した通信の回復・経路の変化から0.75秒後に全体を取り直す。連続した通知は1回にまとめ、間隔は30秒以上空ける。30秒以内に来た最後の通知は、捨てずに枠の終わりで実行する。この再取得は間隔待ち中のプロバイダも対象にするが、ログアウトと未設定は除く。

### 子プロセスの終了

`ProcessTree` は、時間切れの CLI とその子孫を終了させる。PID は再利用されるため、`ProcessIdentity`（PID・起動時刻・uid）を記録し、シグナルを送る直前に照合する。一致しなければ送らない。PID だけを根拠に `kill` する処理を足さないこと（無関係なアプリを終了させる恐れがある）。

## 状態遷移図

```mermaid
stateDiagram-v2
    [*] --> NoReading
    NoReading --> Fresh : Poll成功（良い取得値）
    Fresh --> Fresh : Poll成功
    Fresh --> Stale : 一時的失敗（timeout/launch/transport/providerError）\n前回値を保持（観測から5分超で薄暗化）
    Stale --> Fresh : Poll成功
    Stale --> Stale : 一時的失敗（5h未満かつリセット前）
    Stale --> Expired : now-goodAt>=5h または resetPassed\n（「?」を表示）
    Fresh --> LoggedOut : logout失敗\n（「?」を表示、保持しない）
    Stale --> LoggedOut : logout失敗
    LoggedOut --> Fresh : 再ログイン後 Poll成功
    Expired --> Fresh : Poll成功
    NoReading --> LoggedOut : logout失敗
    LoggedOut --> LoggedOut : logout失敗（再試行しない）
    Expired --> Expired : 失敗が続く限り「?」
```

## TLA+ 仕様

`FetchCache.tla`（設定 `FetchCache.cfg`）が上のモデルを形式化し、次を不変条件として検証する。

- `InvQuestionOnlyWhenJustified`: `shown = "?" => (goodAt = -1 \/ now - goodAt >= 5 \/ now >= reset \/ loggedOut)`
- `InvNeverShowValueWhenGone`: `shown = "value" => (goodAt # -1 /\ now - goodAt < 5 /\ now < reset /\ ~loggedOut)`

`FetchCacheFault.cfg` は「ログアウトしても前回値を保持する」故障注入（`RetainOnLogout = TRUE`）で、
不変条件がその故障を検出することを確認するために使う。

TLC はこの環境に入っていないため、同等の全状態探索を `docs/fetch_cache_check.py`（Python, 標準ライブラリのみ）で行う。
実行: `python3 -B docs/fetch_cache_check.py`（正常系は OK、故障系は violation を報告して終了コード1）。
