# VPN Access

対象の URL ごとに、どの VPN を使い、どの Wi-Fi なら VPN が要らないかを決めて、つなぐ・切るを行う。Perch のツール（PerchKit v1）。

## ルール

設定は `~/Library/Application Support/VPN Access/config.json`。アプリの画面で編集する。

- **対象の URL**: `github.com/owner` のような前方一致。git の URL（`git@github.com:owner/repo.git`、`https://…`、`ssh://…`）は `github.com/owner/repo` の形に揃えて比べる。空ならすべてに当てはまる。
- **使う VPN**: macOS に登録済みの VPN サービス。
- **VPN 不要の SSID**: この Wi-Fi なら VPN をつながない。

上のルールから順に調べ、最初に当てはまったものを使う。

## CLI

位置情報の許可はアプリに付くので、`open -W -n --stdout <FILE> -b com.shsw228.vpnaccess --args …` で起動する。Perch のツールとして入れても、単体で入れても同じ。

| オプション | 出力 |
|---|---|
| `--check [URL]` | URL に合うルールの判定。URL が無ければ最初のルール |
| `--summary` | Perch と同じ要約 |
| `--perform connect:<VPN>` / `disconnect:<VPN>` | つなぐ／切る |

`--check` の JSON: `rule`（ルール名。合うルールが無ければ空）、`service`、`ssid`（読めなければ空）、`needs_vpn`（真偽値）、`status`（`connected` / `connecting` / `disconnecting` / `disconnected` / `unknown`）。

`--summary` の `values`: `ssid`、`location`（`authorized` / `denied`）。`status`（Perch のダッシュボードに出す状態）: Wi-Fi、ルールごとの VPN の要否、VPN ごとの接続状態。

## 常駐プロセス

サンドボックスの拡張は SSID を読めないので、Perch の画面とメニューは常駐プロセス（`SMAppService.agent` で登録する LaunchAgent、Mach サービス `com.shsw228.vpnaccess.agent`）に XPC で問い合わせる。既定で有効で、VPN Access を起動したとき（画面でも CLI でも）と、Perch で取り込んだ直後（`--register-agent`）に登録する。アプリの画面で無効にすると、自動では有効に戻さない。
