# UsageRings Web 部品の仕様（基準 commit 8ca99cc）

パスは `Sources/CodexUsageWidget/` からの相対。長さは pt（`scale` = 1pt あたりの CSS px）。

## 7リングと表示名（この順。`Models/MultiUsageSnapshot.swift:177`）

| 呼び名 (`product`) | id | タブ/カード (`ringName`) | パネル行 (`rowName`) | 色 |
|---|---|---|---|---|
| Codex | codex | Codex | Codex | #19B6E6 |
| Claude Code | claude | Claude A | Claude A | #D97757 |
| Grok | grok | Grok | Grok | 白 88% |
| GLM | glm | GLM | GLM | #5B6CFF |
| Antigravity Gemini | antigravity-gemini | Gemini Models | Gemini | #34A853 |
| Antigravity Claude/GPT | antigravity-claude | Claude and GPT models | Claude/GPT | #34A853 |
| Gemini App | gemini | Gemini | Gemini | #4285F4 |

色と `ringName`: `Views/MultiCollapsedUsageView.swift:48-77`。

## 寸法
- リングバー `MultiCollapsedUsageView.swift:301-318`: usable = メニューバー高 − 1。高さ = barZoom≦1 なら usable×(0.55+(zoom−0.75)×0.8)、超えたら usable×0.75×zoom。直径 d = max(8, 高さ−4)、間隔 5、左右余白 高さ×0.45。barZoom は 0.6〜2.5（`Stores/PanelPreferences.swift:52`）。
- 弧 `Views/MultiServiceRows.swift:358`: 230°、155° から時計回り。外=5時間枠、内=週（週だけなら外のみ）。
- バーの線幅と数字 `MultiCollapsedUsageView.swift:567-645`: 外 max(1.5, .095d)、内 max(1.4, .08d)、中の数字は d×.36〜.42 bold（等幅数字）、下の週の数字は max(5.5, .27d)。
- パネルのゲージ `MultiServiceRows.swift:371-435`: 60×60、外 5.5、内 3、隙間 2.2、数字 .31×60、下に「週NN」10.5。
- カード `Views/RingDetailCard.swift:423-528`: 幅 280、角丸 12、リングの 6pt 下（`:575`）。パネル `Views/MultiWidgetView.swift:53-99`: 幅 480。
- カード/パネルのバー `Views/WeeklyPaceBar.swift:170-236`: 8pt。経過位置が分かる時は、目印が h+4 のためカプセル全体が 12pt になる（区切り線は 8pt、今日の枠と現在位置は 12pt）。

## 閾値と状態
- 残り <20% は赤、<35% は黄（`Models/UsageSnapshot.swift:84-92`）。弧は赤 #FF453A / 黄 #FFB020、赤の数字は #FF6B61。
- 古い値（stale）はリングを不透明度 .55（`MultiCollapsedUsageView.swift:438`）。

## ロック（`MultiCollapsedUsageView.swift:79-93, 232-236`）
- 残り <0.5% で、解除時刻が未来か不明の枠があればロック。複数ある時は遅い方。GLM は5時間枠のみ。
- 弧は灰色、中央に鍵、下に日付と時刻の2行（不明なら「解除／不明」）。内側の週の数字は消える。
- デモ動画だけは barZoom 1.3 で、ロック中のリングは日付を省き、鍵と時刻を大きく描く（`createBar` の `lockStyle: 'time'`。時刻が不明なら通常の表示）。時刻に線がかからないよう、このリングの弧と輪郭線は 165° から 210°分に短くする。アプリ本体は日付と時刻の2行で、弧は 230°。
- カード/パネル: 「5時間枠の制限中・HH:mmに復帰」（週の制限、または24時間より先は M/d も。`Services/ClaudeRateLimitParser.swift:92-103`）。5時間ロックは5時間のバーだけ灰色、週ロックは両方（`MultiServiceRows.swift:41`）。
- 解除時刻を過ぎると、再取得前でも鍵が外れて 0% の赤表示になる。自動で100%には戻らない。

## 更新間隔（部品は持たない。呼び出し側が値を渡す）
- 全体 60秒、解除時刻の 5・36・127秒後に再取得（`Stores/MultiUsageStore.swift:90, 11`）。
- Gemini App は別系統: 通常5分、利用中60秒、10分で stale（`Services/GeminiAppUsage.swift:279-291`）。

## API の追加仕様
- `reveal`（0〜1、省略時1）: リングの弧の長さと数字だけに掛ける。色・ロック・リセット表示、カードとパネル行のバーは元の値のまま。

## 再現していないもの
使用量（used）基準、カードのシンプル表示、ライト外観、リセット券の一覧、注記/失敗文/stale チップ、ヘッダー操作（絵のみ）。ガラス素材（`Views/LiquidGlassSurface.swift:196-233`）と連続曲率の角は近似。ホバー時の縁取りは本物と未照合。

## LPと動画だけの指定（既定は無効）
- `createBar` の `openOutline`（真偽値、既定は無効。デモ動画が使う）: 選択中の輪郭線を下の開いた弧（弧と同じ角度）にし、下の週の数字にかけない。制限中の内側の弧は残す。アプリ本体では輪郭線は閉じた円になる。
- `createBar` の `clearText`（真偽値、既定は無効）: 選択中の輪郭線を下の開いた弧にし、制限中のリングの内側の弧を描かない（LPだけが有効にする）。アプリ本体では、制限中も内側の弧が出て、選択中の輪郭線は閉じた円になる。
- `createPanel` の `headerLegend: false`: 入りきらず切れるヘッダーの「← 残りは右から減る／今日…」を描かない。
