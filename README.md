# infra-fail2ban

Fail2ban を Docker で動かし、リバースプロキシのアクセスログから Web 攻撃を検出する構成です。
検出した IP アドレスは Cloudflare の IP List へ登録し、Cloudflare の入口で遮断します。

## 使い方

```bash
cp .env.example .env.local
vim .env.local
./scripts/init-runtime.sh
docker compose --env-file .env.local up -d --build
```

停止する場合は次を実行します。

```bash
docker compose --env-file .env.local stop
```

設定確認:

```bash
docker exec infra-fail2ban-fail2ban-1 fail2ban-client -t
docker exec infra-fail2ban-fail2ban-1 fail2ban-client ping
```

## 起動前の Cloudflare 連携

初回起動の前に、Cloudflare 側で次を作成します。

- IP List: `fail2ban_blocked_ips`
- カスタムルール: `ip.src in $fail2ban_blocked_ips` を `ブロック`

`secrets/` に次の2ファイルを保存します。どちらも Git の対象外です。

- `cloudflare_api_token`: `Account Rule Lists Write` だけを持つ API Token
- `cloudflare_account_id`: Cloudflare の Account ID

このコンテナは Docker ソケット、ホストネットワーク、ホストの `iptables`、特権実行を使用しません。
Cloudflare API への送信とリバースプロキシログの読み取りだけを行います。

同じ IP を複数の jail が検出した場合も、最後の jail が解除されるまで Cloudflare の遮断を維持します。
Cloudflare の IP List 更新は非同期のため、同時更新時に待機を求められた場合は自動で再試行します。

## 監視内容

主な監視対象:

- WordPress への不正ログインや危険な URL へのアクセス
- Basic 認証の失敗
- 404 多発
- 設定ファイルや既知の管理ツールを探すアクセス
- 悪質な User-Agent
- 再犯 IP アドレス

通常の WordPress ログイン画面や REST API へのアクセスは URL 探索の検出から除外します。SSH、OpenVPN、TTRSS の jail は既定で無効です。

`jail.local` の `ignoreip` では、ローカルアドレス、一般的な家庭内ネットワーク、Tailscale の IPv4 と IPv6 を除外しています。

## 変更する値

`.env.example` は公開用の見本です。実際の値は `.env.local` に書きます。

- `PROXY_LOG_DIR`: リバースプロキシのログ保存先です。
- `DISCORD_WEBHOOK_URL`: Discord へ通知する場合だけ設定します。
- `DISCORD_NOTIFY_CONTAINER`: fail2ban コンテナが複数ある場合だけ指定します。
- `INFRA_FAIL2BAN__...`: 親リポジトリからまとめて設定するときに使います。

## Discord 通知

通知を使う場合は `.env.local` に次を設定します。

```bash
DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/...
```

通知スクリプトを手動実行します。

```bash
./scripts/docker-fail2ban-discord.sh
```

Discord に送らず、通知内容のサンプルだけ確認できます。

```bash
./scripts/docker-fail2ban-discord.sh --sample
```

通知には、概要、現在 BAN 中の内訳、death-penalty / recidive、新規 BAN、Unban を表示します。
BAN 通知では jail ごとの BAN 期間と、fail2banログから集計した通算 BAN 回数を表示します。

通知の定期実行はコンテナの起動とは別設定です。次のコマンドは現在のユーザーの cron に、9時と21時の1日2回実行を登録します。

```bash
./scripts/install-discord-cron.sh
```

## データ

GitHub に上げるもの:

- `compose.yaml`
- `.env.example`
- `jail.local`
- `fail2ban.local`
- `action.d/`
- `filter.d/`
- `scripts/`
- `README.md`

GitHub に上げないもの:

- `.env.local`
- `secrets/` の API Token と Account ID
- `runtime/` の実ログや通知状態
