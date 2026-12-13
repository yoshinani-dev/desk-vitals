# Desk Vitals

Mac のデスクトップに常に表示しておく、稼働状況のモニターです。Claude Code や Codex のセッションを何十個も並べて動かしていると、メモリ不足とスワップで Mac が重くなります。そのとき、どのセッションや案件が重いのかを `top` や `ps` を打たずに見られるようにするために作りました。

YOSHINANI の社内ツールです。Apple Silicon の macOS 14 以降で動きます（M4 / macOS 26.6.2 で確認）。

## 表示する内容

| 欄 | 中身 | 更新 |
| --- | --- | --- |
| 異常の目印 | 1プロセスが CPU 80% 以上を5分以上使い続けている（例: `BTLEServer`）、スワップが搭載メモリの半分以上（メモリと同じ量以上で赤）、メモリプレッシャーが警告・危険、ロードアベレージがコア数の3倍以上、空き容量が 30GB 未満か 10% 未満、1プロセスで 4GB 以上 | 4秒 |
| CPU | 全体の使用率とロードアベレージ（1・5・15分） | 4秒 |
| メモリ | 使用済み / 搭載量、圧縮メモリ、メモリプレッシャー、プロセス数 | 4秒 |
| スワップ | 使用量と、搭載メモリに対する割合（バーもこの割合。25% でオレンジ、50% で赤）。現在の確保量も小さく出す。macOS のスワップは足りなくなると 1GB ずつ増えるので、確保量に対する割合はいつも高く、目安にならない | 4秒 |
| 空き容量 | `/System/Volumes/Data` の空き（`df` の Avail と同じ）と全体 | 4秒 |
| ネット | 有線と Wi-Fi（`en*`）の受信 ↓・送信 ↑ の速度（bps）と、直近5分のグラフ（受信は面、送信は線）。Tailscale や VPN の `utun` は中身が `en*` を通る分と重なるので数えない | 4秒 |
| メモリ上位・CPU上位 | プロセス名ごとの合計（最初の設定ではメモリ14件・CPU10件まで。右クリックの「行数」で変えられる）（`node` が何百個あっても1行）。`.app` の中のヘルパーはアプリ名にまとめる（Chrome のタブのレンダラーは「Google Chrome」） | 8秒 |
| セッション | Claude Code と Codex のセッションごとの合計（最初の設定では34件まで。残りは「ほか N 件」に件数とメモリの合計）。子プロセス（MCP サーバー・dev サーバー・テスト）も含める | 値は8秒、割り当ては5分 |
| 案件ごと | `~/Development` の案件ごとの合計（最初の設定では20件まで。残りは「ほか N 件」） | 値は8秒、割り当ては5分 |

- セッションと案件ごとの見出しの「メモリ」「CPU」をクリックすると、その順に並べ替えます（▼が今の順）。2つの欄は別々に選べ、次に起動したときも残ります。
- それ以外の場所を**クリック**すると、セッションと案件の割り当てをすぐやり直します。
- **ドラッグ**で動かせます。位置は次に起動したときも残ります。
- **下の端をドラッグ**すると高さを変えられます（下の端の真ん中に小さなつまみがあります）。高さを決めると、そこに収まるように、セッション・案件・プロセス名ごとのリストの行数を減らし、残りは「ほか N 件」にまとめます。つまみをダブルクリックすると、中身に合わせて伸び縮みする状態に戻ります。
- **右クリック**で次のものが出ます。設定はすべて次に起動したときも残ります。
  - 「案件を今すぐ割り当て直す」「位置を右上に戻す」
  - 「表示する項目」：異常の目印・CPU・メモリ・スワップ・空き容量・ネット・ネットのグラフ・メモリ上位・CPU上位・セッション・案件ごと・ほかのマシン・更新時刻と操作の説明を、1つずつ出し入れできます
  - 「行数」：メモリ上位・CPU上位・セッション・案件ごとの、それぞれ何行まで出すか（3〜50行か、すべて）。高さを固定しているときは、この行数を上限として、収まる分だけ出します
  - 「高さを中身に合わせる」「高さを固定」
  - 「名前を伏せる（スクリーンショット用）」「Tailscale でこのマシンの値を見せる」「終了」
- 「名前を伏せる」をオンにすると、セッションのタイトルを「セッション 1」、案件名を「案件 A」のような仮の名前にします。スクリーンショットを人に見せるときに使います。設定は次に起動したときも残ります。

### 数値の出どころ

外部コマンドはほとんど使わず、カーネルに直接聞いています。

- CPU: `host_statistics(HOST_CPU_LOAD_INFO)` の差分。ロードアベレージは `getloadavg`
- メモリ: `host_statistics64(HOST_VM_INFO64)`。「使用済み」はアクティビティモニタと同じく App メモリ（`internal − purgeable`）＋確保されたメモリ（wired）＋圧縮メモリ。`top` の `PhysMem: … used` はキャッシュも含むので、それより小さく出ます
- メモリプレッシャー: `sysctl kern.memorystatus_vm_pressure_level`（1 正常 / 2 警告 / 4 危険）
- スワップ: `sysctl vm.swapusage`
- 空き容量: `statfs("/System/Volumes/Data")` の `f_bavail`
- ネット: `sysctl` の `NET_RT_IFLIST2`（64 ビットの送受信バイト数）を前回との差で割る
- 自分のユーザーのプロセス: `proc_pid_rusage` の `phys_footprint`（アクティビティモニタの「メモリ」）と CPU 時間の差分
- root など他ユーザーのプロセス（`BTLEServer`、`WindowServer` など）: カーネルから直接は読めないので、15秒に1回だけ `/bin/ps -Axo pid,%cpu,rss` を呼んで補います。メモリは RSS です

### セッションの見分け方

- **Claude Code**: `claude` のプロセス1つが1セッションです。`--resume=<ID>` を手がかりに、Claude デスクトップアプリのセッション記録（`~/Library/Application Support/Claude/claude-code-sessions/**/local_*.json`）から、サイドバーと同じタイトルを出します。記録は全部で数百 MB あるので、最近3日に更新されたファイルの先頭 64KB だけを読み、更新時刻でキャッシュします。`--resume` の無い新しいセッションは、作業ディレクトリが同じ記録が1つだけならそのタイトルを、見つからなければ作業ディレクトリの案件名を出します
- **Codex（アプリ）**: アプリは全スレッドを1つの `codex app-server` で動かしています。スレッドが実行したコマンドには環境変数 `CODEX_THREAD_ID` が付くので、`~/.codex/state_5.sqlite`（読み取りだけ）からスレッド名を引いて、スレッドごとに出します。サブエージェントは親のスレッドに入れます。app-server 自体・内蔵ブラウザ・MCP サーバー・スレッドから切り離されたプレビューなどはセッションではないので、この欄には出しません（プロセス名ごとの欄には ChatGPT・node などとして出ます）。コマンドを実行していないスレッドはプロセスが無く、メモリも Codex アプリの中にあって分けられないので、直近10分に動いたスレッドを名前だけ（メモリと CPU は「—」）出します。スレッドに分けられない分の合計は、見出しに「アプリ N GB」として出します
- **Codex（ターミナルの `codex`）**: プロセス1つを1セッションとして「CLI ＋作業ディレクトリ」で出します

`DeskVitals --once` を実行すると、全セッションの一覧を pid つきで標準出力に出します。重いセッションを止めたいときに使えます。

### 案件の割り当て

プロセスの作業ディレクトリ（`lsof -d cwd` と同じ値を `proc_pidinfo(PROC_PIDVNODEPATHINFO)` で取る）、だめならコマンドラインの引数を見て、次のパスに当てはめます。どちらにも無ければ親プロセスの案件を引き継ぎます（MCP サーバーは作業ディレクトリが `/` のことが多いため）。

| パス | 表示 |
| --- | --- |
| `~/Development/yoshinani/<project>` | `<project>` |
| `~/Development/sandbox/<project>` | `sandbox/<project>` |
| `~/Development/clients/<client>/<project>` | `<client>/<project>` |
| 上の中の `.claude/worktrees/<name>` | 末尾に ` ⎇<name>` |

## ビルドと自動起動

```bash
./scripts/install.sh
```

ビルドして `~/Applications/Desk Vitals.app`（ウィジェット入り）に置き、ログイン時に起動する LaunchAgent（`~/Library/LaunchAgents/jp.co.yoshinani.desk-vitals.plist`）を登録して、すぐ起動します。更新するときも同じコマンドです。ログは `~/Library/Logs/DeskVitals.log` に出ます。

- ビルドは `swiftc` を直接呼びます。Xcode のライセンスに同意していない Mac では Xcode の Swift が動かないので、`scripts/env.sh` が Command Line Tools と、そのコンパイラに合う SDK を選びます（Command Line Tools の `swift build` が壊れていることがあるため、SwiftPM は使っていません。`Package.swift` はエディタで開く用です）
- `.app` だけ作るときは `./scripts/build-app.sh`（`dist/` に出ます）。署名は既定でアドホックです。`SIGN_IDENTITY="<証明書の名前>"` を付けると、その証明書で署名します
- 数値を1回だけ出す: `"$HOME/Applications/Desk Vitals.app/Contents/MacOS/DeskVitals" --once`
- 1回の測定と描画にかかる CPU 時間を出す: `… --bench`
- 今の値で1枚描いて PNG に書く: `… --snapshot <出力先.png>`。常駐のウィンドウがほかのウィンドウに隠れていても撮れます。「名前を伏せる」の設定に従います。`--warmup 300` を付けると5分測ってから撮るので、通信速度のグラフが埋まります

### Developer ID で署名して公証する（配布用）

```bash
./scripts/sign-and-notarize.sh "Developer ID Application: <名前> (<チームID>)" <notarytool のプロファイル名>
SKIP_BUILD=1 ./scripts/install.sh   # できたものをそのまま自分の Mac に入れる
```

Developer ID で署名し（hardened runtime・タイムスタンプ付き）、Apple の公証を通して、チケットを添付します。最後に Gatekeeper が `source=Notarized Developer ID` で受け付けることを確かめ、`dist/DeskVitals-<版>.zip` と SHA-256 を作ります。公証のパスワードは、本人が一度だけ `xcrun notarytool store-credentials <プロファイル名> --apple-id <Apple ID> --team-id <チームID>` で保存しておきます。スクリプトは尋ねたり表示したりしません。

0.2.0 はこの手順で公証を通しています（2026-12-08）。

### 自動起動を外す

```bash
./scripts/install.sh --uninstall
```

LaunchAgent を止めて消し、`~/Applications/Desk Vitals.app` と保存した位置も消します。一時的に止めたいだけなら、右クリックの「終了」で止まります（正常終了なので、次にログインするまで再起動しません）。

## ウィジェット版（WidgetKit）

macOS の正式なウィジェットも同梱しています（`Desk Vitals.app/Contents/PlugIns/DeskVitalsWidget.appex`）。デスクトップを右クリック →「ウィジェットを編集」→「Desk Vitals」で、小・中・大・特大の4つの大きさから置けます。

| 大きさ | 中身 |
| --- | --- |
| 小 | CPU・メモリ・スワップ |
| 中 | CPU（ロードアベレージ）・メモリ（圧縮・プレッシャー）・スワップ・空き容量、注意1件 |
| 大 | 中の内容と、メモリを多く使っているセッション7件 |
| 特大 | 左に全体の数値・注意3件・プロセス名ごとの上位6件、右にセッション9件と案件ごとの上位5件 |

- 更新の間隔は OS が決めます（数分〜十数分に1回）。数秒ごとに見たいときは常駐のウィンドウのほうを見てください。値がいつのものかは右下に出します。10分より古いとオレンジになります
- ウィジェットはサンドボックスの中で動くので、ほかのプロセスを調べられません。常駐アプリが30秒に1回 `~/Library/Application Support/DeskVitals/widget.json` に値を書き、ウィジェットはそれを読むだけです。読む許可は `Resources/Widget.entitlements` の一時的な例外（このフォルダの読み取りだけ）で与えています
- そのため、常駐アプリを止めるとウィジェットの値も止まります
- 「名前を伏せる」をオンにしていると、ウィジェットのセッション名も伏せた名前になります
- ウィジェットの拡張は `-e _NSExtensionMain` でリンクします。これが無いと拡張として起動できず、ウィジェットの一覧に出ません
- 署名はアドホックでも動く可能性はありますが、ウィジェットの一覧に出るのを確認できたのは Apple Development の証明書で署名した場合です（`SIGN_IDENTITY="<証明書の名前>" ./scripts/install.sh`）
- ウィジェットだけ使いたい場合は、常駐のウィンドウを右クリック →「位置を右上に戻す」で隅に寄せるか、そのまま他のウィンドウの裏に置いてください（隠れている間は描画しません）

## ほかのマシン（Tailscale）

[Tailscale](https://tailscale.com/) でつないだ Windows や別の Mac の値も、左の列の下の「ほかのマシン（Tailscale）」に出します。

| 行 | 中身 |
| --- | --- |
| 1行目 | マシンの名前、OS、直結か中継か（DERP のサーバー名）、値がいつのものか。オフラインなら最後に見えた時刻 |
| 2行目 | CPU・メモリ・スワップ（Windows は「コミット」）・空き容量。狭いので単位は G だけ |
| 3行目 | ネットの受信・送信の速度（相手が対応しているときだけ） |
| 注意 | 相手の異常の目印の1件目 |
| セッション | メモリの多い Claude Code / Codex のセッション3件。無ければプロセス名ごとの上位2件 |

- マシンの一覧は、この Mac の Tailscale の CLI（`/Applications/Tailscale.app/Contents/MacOS/Tailscale status --json`）に1分に1回だけ聞きます。パソコン（Windows・macOS・Linux）だけを出します
- 値は、相手が `http://<Tailscale のアドレス>:47800/vitals` で返す JSON（`WidgetSnapshot` と同じ形）を、表示を更新するたびに取ります（見えている間は8秒ごと、隠れている間は取りません）
- 相手に何も入っていなければ「応答なし」、Desk Vitals が止まっていれば「Desk Vitals が動いていない」と出します

### 見せる側：Mac

右クリックの「Tailscale でこのマシンの値を見せる」をオンにします（既定はオフ）。Tailscale のアドレス（100.64.0.0/10）にだけ待ち受けるので、LAN やインターネットからは届きません。Tailscale のアドレスが後から付いたり変わったりしたときは、1分以内に待ち受け直します。

macOS が「ローカルネットワーク」の許可を求めたら許可してください（「システム設定」→「プライバシーとセキュリティ」→「ローカルネットワーク」で Desk Vitals をオン）。この許可が無いときにどこまで止まるかは確かめていません。

返す値はセッションのタイトルや案件名も含みます。Tailscale のネットワークを他人と共有している場合はオンにしないでください。見る側で「名前を伏せる」をオンにすると、表示では伏せます。

### 見せる側：Windows

`windows-agent/` の常駐プログラム（`desk-vitals-agent.exe`、Go）を入れます。

```bash
./scripts/build-windows-agent.sh   # dist/desk-vitals-agent-amd64.exe と -arm64.exe（Go 1.22 以降。外部のモジュールは使わない）
```

- Windows でダブルクリックすると、`%LOCALAPPDATA%\DeskVitals` に自分を置き、ログイン時に起動するよう登録して（`HKCU\…\Run`）、そのまま起動します。外すときは `desk-vitals-agent.exe uninstall`
- 署名していないので、SmartScreen の警告が出たら「詳細情報」→「実行」。待ち受けを始めるときに Windows ファイアウォールの確認が出たら許可します
- 確認が出ずに Mac からつながらない（`ping` は通るのに 47800 番がタイムアウトする）ときは、管理者の PowerShell で Tailscale のアドレスからの受信だけを許可します

  ```powershell
  New-NetFirewallRule -DisplayName "Desk Vitals (Tailscale)" -Direction Inbound -Protocol TCP -LocalPort 47800 -RemoteAddress 100.64.0.0/10 -Action Allow
  ```

  消すときは `Remove-NetFirewallRule -DisplayName "Desk Vitals (Tailscale)"`
- 値は聞かれたときだけ測ります（4秒以内の2回目は前の値を返します）。聞かれなければ何もしません
- CPU は `GetSystemTimes`、メモリは `GlobalMemoryStatusEx`、空き容量はシステムドライブの `GetDiskFreeSpaceEx`、ネットは `GetIfTable`（有線と Wi-Fi。フィルターで同じアダプターが何行も出るので MAC アドレスごとに1つだけ数える）、プロセスは Toolhelp のスナップショットと `GetProcessTimes`・`K32GetProcessMemoryInfo`（ワーキングセット）
- Windows にはスワップの使用量に当たる値が素直に取れないので、代わりにコミット済みメモリ（タスクマネージャーの「コミット済み」）を「コミット」として出します。メモリプレッシャーはコミットの割合から決めます（90% 以上で警告、97% 以上で危険）。ロードアベレージと圧縮メモリは出しません
- セッション：Claude Code の本体（`claude.exe`。Claude デスクトップアプリ本体と Electron のプロセスは除く。npm で入れたものは `node` のコマンドラインで判断）1つを1セッションとして、子孫のプロセスを足します。タイトルは `--resume` の ID を `%APPDATA%\Claude\claude-code-sessions` の記録から引きます（Mac と同じ形で記録されている前提。見つからなければ「Claude Code（pid N）」）。Codex は `codex.exe` ごとで、app-server は「Codex 本体」
- 案件ごとの集計はしません（ほかのプロセスの作業ディレクトリを読むのが重いため）
- 動作確認用に `desk-vitals-agent.exe once` で、測った値を `%TEMP%\desk-vitals-once.json` に書きます

## 見た目と置き場所

枠のないウィンドウ（幅 630pt。左に全体の数値とプロセス名ごと、右にセッションと案件ごと）を、デスクトップのアイコンの1つ上の層に置きます。普通のウィンドウより下にあるので作業の邪魔をせず、デスクトップを表示すると見えます。すべての操作スペースに出ます。Dock とメニューバーには何も出しません。

macOS 正式のウィジェット（WidgetKit）にしなかったのは、更新が数分から十数分に1回に制限され、数秒ごとの値を見られないからです。

## 自分の重さ（実測）

この Mac はメモリ不足で困っているので、モニター自体を軽くすることを優先しました。SwiftUI は使わず、AppKit の NSView に文字と棒を直接描いています。

MacBook Air M4（メモリ 32GB）、プロセス約1,200個、Claude Code のセッション約45個の状態で測りました。

| 項目 | 値 |
| --- | --- |
| メモリ（`footprint` の phys_footprint） | 約36〜42MB（0.4.0、2列・ネットのグラフ・Tailscale 込み。セッション約15個の状態）。ウィンドウの描画用の領域（2倍解像度）が約13MB を占める。1分に1回、使い終わったメモリを OS に返すようにして、0.3.0 の 55〜57MB から下げた |
| CPU（隠れている間、5分間の実測） | 0.19秒 / 300秒 ＝ 1コアの約0.06% |
| CPU（見えている間、`--bench` からの見積もり） | 8秒ごとに描画2回（約8ms）と測定（約3ms）で、1コアの約0.15% |
| 1回の測定（`--bench`） | 全体の数値とプロセス約1,200個で 約3ms、セッションと案件の割り当て直しを含めると 約40ms |
| 1回の描画（`--bench`） | 約4ms（幅 300pt の1列だったころ）。2列にしてからは、ロードアベレージ約50の混んだ状態で約16ms（同じ状態で測定は約11ms） |

ほかのウィンドウに完全に隠れている間は描画せず、32秒に1回測るだけにしています（異常が何分続いているかを数え続けるため）。見えるようになった時点ですぐ最新の値にします。
