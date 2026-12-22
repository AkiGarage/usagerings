# UsageRings

AIサービスの残り使用量とリセット時刻を、画面に浮かぶ小さなリングで確認するmacOSアプリです。メニューバーの空きに頼らず表示できます。

[English](README.md)

## 表示できるもの

- プロバイダーが返すセッション・週・月などの残り使用量。
- リセット時刻、アカウント別の制限、使用制限中の表示、取得エラー。
- 横・縦のレイアウト、パネルとバーそれぞれの拡大縮小、明暗テーマ、透明度の調整。
- ローカルのClaude Codeログから読み取る使用制限。アカウント名は初期状態で非表示で、表示する場合も一部を伏せます。

全体は約1分ごとに更新します。個別のデータ取得にはキャッシュや、制限に応じた待機時間があります。取得できない値は未取得として扱い、「まだ使える」とは判断しません。UIには日本語と英語が含まれます。

## 対応プロバイダーと必要なもの

| プロバイダー | データ取得元 | 必要な設定 |
| --- | --- | --- |
| OpenAI Codex | CodexBarCLI | CodexBarのインストールとCodex設定 |
| Claude Code | CodexBarCLI（`--source cli`）。制限表示はClaude Codeログでも補完 | CodexBarCLIで読めるログイン済みのClaude Code |
| Google Antigravity | CodexBarCLI（`--source cli`）。公式の `agy -p /usage` 報告を読むだけで、プロンプトは送らず枠も使いません | ログイン済みのAntigravity CLI（`agy` 1.1.11以降） |
| Z.ai / GLM Coding Plan | CodexBarCLI。追加情報はZ.aiのリセット券API | CodexBarのZ.ai設定 |
| MiniMax / Kimi | CodexBarCLI | CodexBarで対象プロバイダーを設定 |
| DeepSeek | CodexBarCLI | CodexBarのDeepSeek設定。残高・使用実績を表示（割合の上限は表示しません） |
| OpenDesign（Go） | OpenDesignのcontrol API。公式アプリのAMRログインが保存したcontrolKeyで認証 | OpenDesignアプリ（または `od amr login`）でログイン済みであること。Design Planの5時間枠・7日枠を表示 |
| Grok | CodexBarCLI（`--source cli`）。公式Grok Build CLIの利用状況を読みます | ログイン済みのGrok Build CLI（`grok`） |

**macOS 14以降**に対応します。ビルドには **Swift 5.9以降**を含むXcode Command Line Toolsと、固定バージョンのSparkleを取得するインターネット接続が必要です。使用する開発ツールを`xcode-select`で選択してください。

**OpenDesign以外のすべての項目（Codex・Claude・Antigravity・Grok・GLM・MiniMax・Kimi・DeepSeek）の表示にCodexBarCLIが必要です。** OpenDesignはCodexBarCLIを経由せず、OpenDesignのcontrol APIから直接読みます。 参照先は `/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI` に固定されており、`PATH`の検索や参照先を変える設定はありません。CodexBarのメニューバーアプリを起動し続ける必要はありません。このCLIがない場合は、各項目にその旨を表示します。

Antigravity、Grok、Claudeの使用枠はCodexBarCLIの `--source cli` で読みます。Claudeは最初に公式の `claude auth status` でプロフィールごとの認証状態を確認します。未ログインのプロフィールにはログインが必要と表示し、そのプロフィールの使用量取得をスキップします。ほかのプロフィールは通常どおり取得します。Claudeの5時間・週間の使用量には通常のClaude Codeログインが必要です。1年有効な `claude setup-token` はモデル実行用で、使用量を読む権限がありません。UsageRingsはこれらのCLIのインストールやログイン画面を持ちません。設定が足りない場合はパネルに表示します。

UsageRingsが読む鍵: GLMのリセット券用にCodexBarの `~/.config/codexbar/config.json`（または `~/.codexbar/config.json`）にあるZ.aiのAPIキーと、OpenDesignのDesign Plan枠用に公式OpenDesignアプリのAMRログインが `~/.amr/config.json`（profile `prod`）へ保存するcontrolKeyです。どちらも取得のたびに読み、それぞれの提供元にだけ送ります。Claudeのリセットチケットは、アプリ内で既存のClaude Code OAuthログインをKeychainから読み、Anthropicの固定APIにのみ送ります。Keychainに鍵は保存せず、ブラウザーのCookieやWebセッションも使いません。アカウントのパスワードを求めたり読んだりもしません。

GLMのリセット券詳細は追加機能です。標準のCodexBar設定にあるglobalリージョンのZ.ai APIキーを利用します。この詳細取得は、設定ファイル・API接続先の上書きや複数トークンアカウントに対応していません。

Antigravityは初期状態ではモデル枠ごとにアカウントをまとめて表示します。分ける場合は、パネルの **歯車（Settings）** またはタブの **表示** メニューで **Antigravityをアカウント別に表示** を有効にしてください。パネル・リング・hover詳細にすぐ反映され、アカウントが1つの場合は従来の表示を保ちます。

**Settings → アカウント** では、各アカウントのラベル編集・クリア・表示切替ができます。カスタムラベルは、伏せ字のアカウント名表示とは独立して、パネル行・リングのツールチップ・詳細カードに表示されます。**Primary** を選ぶと、そのproviderの縮小リングを1アカウントに絞れます。他の表示中アカウントはパネルに残り、初期状態は **すべて表示** です。Primaryが非表示・未取得の間は、表示中の先頭アカウントを使います。非表示にしたアカウントもSettingsから戻せます。ラベルはReturnまたは欄を離れた時に保存し、前後の空白を除いた80文字以内の値を欄に戻します。設定はインストールごとに生成してUserDefaultsに保持するランダムsaltを使った、providerごとのSHA256識別子で保存し、生のID・メールアドレス・認証情報は保存しません。旧識別子はアカウントを確認できた時に移行し、取得元がIDを返すようになった場合も一致する別名ハッシュで設定を引き継ぎます。90日を超えて確認できないアカウントの設定とPrimaryは、providerの取得成功時に復旧用アーカイブへ移し、有効設定から外します。取得失敗時はそのproviderの設定を保持します。provider不明の旧設定は、全providerを正常取得できた時だけ期限切れを判定します。取得元が複数アカウントの安定した識別子を返さない場合、そのアカウントの設定保存はできません。

Claudeの補助ログは使用量アカウントのIDを返しません。そのため、**Claude logs A/B** の制限警告は、アカウントのリング・ラベル・表示切替・Primary設定とは独立して表示します。取得順が変わっても、警告を別のアカウントに結び付けません。

## Gemini アプリの残量

Aside の対象プロファイルで [Gemini](https://gemini.google.com/usage) にサインインし、Aside を起動したまま UsageRings の「Gemini の使用量を読む」をオンにします。「Gemini · 5h」と「Gemini · Weekly」は Antigravity の共有枠とは別の残量です。この機能はまず Aside CLI で読み、使えない時は UsageRings 専用の Google Chrome プロファイルを予備に使います。Aside の組み込みの既定プロファイルはありません。[復旧手順](docs/gemini-usage-recovery.md)に従い、`geminiAsideProfileID` に Gemini にサインイン済みの Aside プロファイル ID を設定してください。未設定の場合は、予備の Chrome だけが Gemini を読めます。

Mac が起きている間、UsageRings は Aside に一時的なバックグラウンドタブを一つ開き、読み取り後に閉じます。通常は 5 分ごと、Gemini アプリの操作や残量の変化を検知した後は 1 分ごとに更新します。Aside が終了・切断している間は、画面を出さない Google Chrome が代わりに読みます。使うには、メニューの「Gemini にサインイン…」を押して自分でサインインし、そのウィンドウを閉じてください。普段の Chrome プロファイルは使いません。サインイン後や一時的な失敗時には「Gemini の読み取りを再試行」を使えます。

## リリース版のインストール

1. 先にCodexBarをインストールし、表示したいプロバイダーにログインしてください（[対応プロバイダーと必要なもの](#対応プロバイダーと必要なもの)を参照）。UsageRingsはCodexBarCLIを通して使用量を読みます。
2. [Releasesページ](https://github.com/AkiGarage/usagerings/releases)から最新の `UsageRings-<バージョン>-developer-id.dmg` をダウンロードします。リリースがまだ表示されていない場合は、下の手順でソースからビルドしてください。
3. DMGを開き、UsageRingsをApplicationsフォルダにドラッグしてから開きます。

**macOS 14以降**が必要です。リリース版のDMGはDeveloper IDで署名され、Appleの公証を受けています。このバージョンには自動アップデートがありません。新しいバージョンはReleasesページで確認してください。

## ビルドとインストール

ソースをダウンロードまたはcloneし、そのディレクトリで実行します。

```sh
swift build
swift test
./script/build_and_run.sh usagerings package
./script/build_and_run.sh usagerings package-verify
```

`package`は `dist/UsageRings.app` を作成します。アプリの起動やインストールは行いません。できたアプリをApplicationsフォルダにドラッグし、開いてください。ソース側のターゲット名は互換性のため `CodexUsageWidget` のままです。複数プロバイダー版を使う場合は、`swift run`で直接起動せず、上記のアプリを使用してください。

ビルド時は `package` を省略しないでください。モードを省略すると従来の `run` 動作になり、起動中のUsageRingsを停止し、`~/Applications/UsageRings.app` を置き換えて起動します。

標準ではad-hoc署名（開発用の簡易署名）を使います。自分の署名IDを指定する場合:

```sh
USAGERINGS_SIGN_IDENTITY='Your signing identity' ./script/build_and_run.sh usagerings package
```

このコマンドは公証や公開を行いません。ad-hoc署名で作り直すと、Keychainへのアクセス許可を再度求められる場合があります。

## 別のマシンにあるClaudeの制限を読む

詳細パネルの **歯車（Settings）** を開き、**Read remote Claude B limits over SSH** を有効にして、ホスト名・SSHの別名・`user@hostname`のいずれかを入力します。**初期状態は無効で、接続先も空です。** 設定はUserDefaultsの `claudeRateLimitSSHEnabled` と `claudeRateLimitSSHHost` にローカル保存されます。

接続先はBash・GNUのコマンド・Python 3を備え、`~/.claude-b/projects` にClaude BのログがあるLinuxマシンを想定しています。SSH認証とホスト鍵の信頼設定を先に済ませてください。アプリは対話入力を行わず、未確認のホスト鍵を自動承認しません。取得間隔は最短5分です。SSHオプション、URL、ポート番号の直接入力はできないため、必要ならSSHの別名を使ってください。変更は次の更新で反映されます。

## プライバシー

Claudeウィジェット用の出力を有効にすると、指定したローカルフォルダの `usagerings-widget.csv` にサービス・利用枠・アカウント連番ごとの残量率、リセット時刻、取得状態、観測時刻を保存し、アカウントや端末の識別情報は含めず、この機能でアプリが通信することもありません。

Antigravity の共有枠は、Gemini を `antigravity_gemini`、Claude/GPT を `antigravity_claude_gpt` として出力します。アカウントごとに5時間枠（`session`）と週枠（`weekly`）を記録し、取得できなかった枠は `unavailable` と表示します。

設定と表示用スナップショットは初期状態ではローカルに保存します。iPhone向けiCloud同期は初期状態でオフです。有効にすると、対応する使用率・リセット時刻とランダムな端末・アカウント識別子を本人のiCloudのprivate databaseに送ります。認証情報、アカウント名、ログ、残高は送りません。このビルドには同期に必要な署名・entitlement・container設定はまだ含まれていません。UsageRings独自のクラウドアカウント、アクセス解析、HTTP/LANサーバーはありません。

最新の使用量を取得する通信は必要です。CodexBarCLIは各プロバイダーへ接続し、認証付きのローカルプロキシは各サービスへの要求を仲介します。GLMのリセット券はZ.aiへ、OpenDesignの使用枠は保存済みのcontrolKeyを使って `amr-api.open-design.ai` へ直接問い合わせます。リモートClaude監視を有効にすると、指定したホストへのSSH通信も発生します。

ローカルClaude監視は `~/.claude/projects`、`~/.claude-a/projects`、`~/.claude-b/projects` の最近のログ末尾を、ファイル数・サイズを制限して読みます。SSHでは制限イベントの文面・時刻・モデル識別子に絞った情報を受け取ります。Codexの表示用スナップショットは `~/Library/Application Support/CodexUsageWidget-Multi/` と、macOSのユーザーごとの一時ディレクトリ（`$TMPDIR`）内の `UsageRings` フォルダ（権限0700、ファイルは0600）に保存し、プロバイダー・使用枠の診断JSONも同じフォルダに保存します。このバージョンは共有の `/private/tmp` に書き込みません（古いビルドが残したファイルは自動では消しません）。SSHでのリモートClaude監視に失敗した場合は、独立した「Claude logs B」の欄に接続先を含まない短い理由を表示します。これらは個人の利用情報として扱い、ログや画像を共有する前に内容を確認してください。

## アプリ本体は小さめ

開発者が比較したアプリ本体の参考サイズは、**CodexBarが163 MB、UsageRingsが7.3 MB**です。特定のビルドのディスク上のサイズであり、RAM使用量や全ビルドでの保証値ではありません。UsageRings側の値には、引き続き必要なCodexBarCLIのインストールや、読み取りに使う各CLI（agy、grok、claude）を含みません。UsageRingsは小さな表示に用途を絞っており、CodexBarの幅広いアカウント管理機能を置き換えるものではありません。

## スクリーンショット

画像はすべて内蔵のデモデータです（ダーク表示、バー200%）。

| 閉じたときのバー | ホバーで出る詳細 |
| --- | --- |
| ![リングのバー](docs/images/collapsed-bar.png) | ![ホバーの詳細カード](docs/images/hover-detail.png) |

![詳細パネル](docs/images/panel.png)

リセットチケットは、期限と残り時間つきで1行ずつ並びます。 Claude A/Bでは既存のClaude Codeログインをアプリ内で読み取り、Anthropicの固定APIから取得します。Cookieやredirectは使わず、アカウントごとに15分以上間隔を空けます。429では長いRetry-Afterを優先し、0枚ではなく取得制限中と表示します。

![リセットチケット](docs/images/reset-tickets.png)

## 開発への参加とライセンス

[CONTRIBUTING.md](CONTRIBUTING.md)、[SECURITY.md](SECURITY.md)、[行動規範](CODE_OF_CONDUCT.md)をご覧ください。[MIT License](LICENSE)、著作権者はAkiGarageです。外部依存ライブラリには、それぞれのライセンスが適用されます。
