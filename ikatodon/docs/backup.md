# DB のバックアップ

DB サーバーの PostgreSQL（koba-lab/ikatodon-db、docker compose の `postgres16`）を必要なときにダンプし、Cloudflare R2 に置く仕組み。定期バックアップは ConoHa 側に任せ、これは migration の前など任意のタイミングで手動で動かす。ワークフローは `.github/workflows/ikatodon-db-backup.yml`。

PITR（WAL アーカイブ）は別の話で、[`infrastructure/backup-design.md`](infrastructure/backup-design.md) の草案のまま。ここで扱うのは手動のフルダンプだけ。

## 決定（2026-12-12）

**GitHub Actions は起動役だけにする。SSH で DB サーバーに入ると、`authorized_keys` の強制コマンドがダンプを暗号化しながら R2 へ直接流す。ダンプはランナーにも GitHub にも届かない。**

```
GitHub Actions（Run workflow で手動実行）
   │ ① このダンプ 1 つにだけ書ける 3 時間限りの R2 認証情報を作る
   │ ② SSH の標準入力で渡す
   ▼
DB サーバー（authorized_keys の command= だけが動く）
   docker exec … pg_dump -Fc ─▶ age（公開鍵で暗号化）─▶ rclone rcat ─▶ R2
   │ ③ 終了コードを返す
   ▼
GitHub Actions
   ④ 成功したときだけ <ダンプ名>.ok を置く
```

- 一時ファイルは作らない。DB サーバーのディスクに余裕がないため、すべてパイプでつなぐ
- `pipefail` で、どの段が失敗しても全体が失敗になる。pg_dump が途中で落ちても rclone はそこまでの中身で書き込みを終えてしまうので、**`.ok` の無いダンプは使わない**
- 古いものは R2 のライフサイクルルールで 30 日後に消す（koba-lab/ikatodon-web の `cloudflare/backup.tf`）

### ホストに加える変更

既存ユーザー（`mastodon`）の `~/.ssh/authorized_keys` に 1 行足すだけ。専用ユーザーも、スクリプトのファイルも、常駐するものも作らない。行の中身は下の「強制コマンド」で、このファイルが正本。変えたら DB サーバーの行も手で書き換える（Dependabot はここまで届かない）。

専用ユーザーを作らないのは、docker を使えるユーザーは実質 root なので分ける効果が小さく、IaC の無いホストで管理するものを増やしたくないため。

### 鍵が漏れたときに起きること

| 漏れたもの                             | できること                                                                                                                                               |
| -------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| バックアップ用の SSH 鍵                | 強制コマンドを動かすことだけ。シェル・ポート転送・pty は使えない。age の公開鍵はホスト側に固定してあるので、自分の鍵で暗号化させて持ち出すこともできない |
| DB サーバーに渡した一時認証情報        | 3 時間のあいだ、その名前のオブジェクト 1 つに書くことだけ。読み出し・一覧・削除はできない                                                                |
| GitHub の secrets（R2 の長期トークン） | バックアップ用バケットの読み書き・削除。中身は age で暗号化されているので、秘密鍵が無ければ読めない                                                      |
| age の秘密鍵                           | ダンプを復号できる。GitHub にもサーバーにも置かない                                                                                                      |

強制コマンドで固定しているのは「何をダンプするか」と「誰の鍵で暗号化するか」。保存先（R2 のエンドポイントとオブジェクト名）と認証情報は Actions から毎回渡す。保存先を差し替えられても、届くのは暗号文だけになる。

### Environment は `production` と分けて `backup` を作る

| 案                                   | 判断     | 理由                                                                                                                                                                                                                        |
| ------------------------------------ | -------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `production`（承認あり）を流用する   | 採らない | デプロイ用の鍵（Web サーバーで何でもできる）と同じ場所に置くことになる。自分で起動したものを自分で承認する手間も増える                                                                                                      |
| **`backup`（承認なし）を新しく作る** | **採用** | 起動できるのは書き込み権限のある人だけ。承認が無い代わりに `ikatodon` ブランチに限定し、ほかのブランチで書き換えたワークフローには secrets を渡さない。SSH 鍵は強制コマンドで縛ってあるので、承認なしでも被害の範囲が小さい |

### DB サーバーに長期の R2 トークンを渡さない理由

R2 の API トークンは「Object Read & Write」が最小で、書き込み専用は作れない。長期のトークンを DB サーバーに渡すと、サーバーが乗っ取られたときにバックアップを消されたり読まれたりする。

そこで、長期のトークンは GitHub の secrets にだけ置き、実行のたびに R2 の[一時認証情報](https://developers.cloudflare.com/r2/api/s3/temporary-credentials/)をランナーで作って渡す。一時認証情報は、許す操作（マルチパートアップロードと HeadObject）、対象のオブジェクト名、有効期限（3 時間）を JWT に書いて長期トークンで署名したもので、Cloudflare の API を呼ばずに作れる。

### 使うもの

| 段           | 中身                                                               | 備考                                                                                                                                               |
| ------------ | ------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------- |
| ダンプ       | 稼働中の DB コンテナで `pg_dump -Fc -v`                            | compose のディレクトリに依らないよう、ラベル `com.docker.compose.service=postgres16` でコンテナを探す                                              |
| 暗号化・転送 | `rclone/rclone:1.76.1` のコンテナ。中で `apk add age` してから使う | ホストにランタイムを入れない。age の公式イメージは無いので、Alpine の公式パッケージを毎回入れる（DB サーバーから Alpine のミラーに届く必要がある） |
| 保存先       | R2 のバケット `ikatodon-db-backup`                                 | ライフサイクル: 30 日で削除、途中で止まったマルチパートアップロードは 1 日で破棄                                                                   |

rclone は大きさの分からない入力を 16 MiB ずつ 1 本で送る（メモリ 1 GB のホストで使うメモリを抑えるため）。1 つのダンプは 156 GiB まで。

## 強制コマンド

`authorized_keys` に足す 1 行。`AGE_PUBLIC_KEY` と `SSH_PUBLIC_KEY` はセットアップの手順 3 で置き換える。

```text
restrict,command="set -euo pipefail; IFS= read -r key; IFS= read -r secret; IFS= read -r token; IFS= read -r endpoint; IFS= read -r object; [[ $key$secret$token =~ ^[A-Za-z0-9+/=]+$ && $endpoint =~ ^https://[0-9a-f]{32}\.r2\.cloudflarestorage\.com$ && $object =~ ^[a-z0-9-]+/[A-Za-z0-9._-]+$ ]]; db=$(docker ps -q -f label=com.docker.compose.service=postgres16); [[ -n $db ]]; docker exec $db pg_dump -U mastodon -d mastodon_production -Fc -v </dev/null | docker run --rm -i --env-file <(printf 'RCLONE_CONFIG_R2_%s\n' TYPE=s3 PROVIDER=Cloudflare NO_CHECK_BUCKET=true ACCESS_KEY_ID=$key SECRET_ACCESS_KEY=$secret SESSION_TOKEN=$token ENDPOINT=$endpoint) --entrypoint sh rclone/rclone:1.76.1 -c 'set -o pipefail; apk add -q --no-cache age >&2 && age -r AGE_PUBLIC_KEY | rclone rcat --s3-chunk-size 16M --s3-upload-concurrency 1 --stats 30s --stats-log-level NOTICE --stats-one-line r2:$1' sh $object" SSH_PUBLIC_KEY
```

標準入力から 5 行（R2 のアクセスキー ID、一時シークレット、セッショントークン、エンドポイント、`バケット/オブジェクト名`）を読み、形を確かめてから流す。認証情報は英数字と `+/=` だけを通す（空白を通すと、rclone の設定を 1 行余分に差し込めてしまうため）。ログインシェルが bash であることが前提（`[[ ]]`、`<( )`、`pipefail` を使う）。

- `restrict`: ポート転送・エージェント転送・pty などをすべて禁止する（`no-port-forwarding,no-pty` を含む）。SSH で送られたコマンドは無視され、この command= だけが動く
- `docker exec` の標準入力は `/dev/null` にする。SSH の標準入力をダンプ側が読まないように
- 認証情報は rclone の環境変数にし（`--env-file <(…)` でプロセス置換から渡す）、コマンドラインにもファイルにも出さない
- 進み具合は標準エラーに出る。pg_dump はテーブルごとに 1 行、rclone は 30 秒ごとに転送量を 1 行。どちらも Actions のログに流れる

この行は、ローカルに立てた sshd・`postgres:16`・S3 互換サーバーで、ダンプから復号・`pg_restore` まで通ること、pg_dump が途中で落ちたとき・認証に失敗したとき・エンドポイントやオブジェクト名がおかしいときに終了コードが 0 以外になることを確かめてある（2026-12-12）。R2 の一時認証情報そのものは、最初の実行で確かめる。

## セットアップ

### 1. age の鍵を作る（手元の PC）

```bash
age-keygen -o ikatodon-db-backup.agekey
```

age が無ければ Docker で作れる（秘密鍵は画面に出るので、そのまま保管先へ移す）。

```bash
docker run --rm alpine:3 sh -c 'apk add -q age && age-keygen'
```

- 秘密鍵（`AGE-SECRET-KEY-1…`）は**復元に必須**。失うとすべてのダンプが読めなくなる。`.env.production` と同じく個人の保管庫に置き、2 か所以上に残す（[`infrastructure/backup-design.md`](infrastructure/backup-design.md) の「保管方針」）。GitHub にもサーバーにも置かない
- 公開鍵（`age1…`）は手順 3 で使う

### 2. SSH の鍵を作る（手元の PC）

```bash
ssh-keygen -t ed25519 -N '' -C ikatodon-db-backup-gha -f ikatodon-db-backup-gha
```

デプロイ用の鍵（`ikatodon-deploy-gha`）とは別にする。

### 3. DB サーバーに 1 行足す

先に前提を確かめる。

```bash
getent passwd "$USER" | cut -d: -f7    # /bin/bash であること
docker ps -f label=com.docker.compose.service=postgres16 --format '{{.Names}}'   # 1 行だけ出ること
```

2 つの公開鍵を変数に入れてから、その下のブロックをそのまま貼る。

```bash
age_key='age1...'                                    # 手順 1 の公開鍵
ssh_key='ssh-ed25519 AAAA... ikatodon-db-backup-gha' # 手順 2 の ikatodon-db-backup-gha.pub の中身
```

```bash
sed -e "s|AGE_PUBLIC_KEY|$age_key|" -e "s|SSH_PUBLIC_KEY|$ssh_key|" >> ~/.ssh/authorized_keys <<'LINE'
restrict,command="set -euo pipefail; IFS= read -r key; IFS= read -r secret; IFS= read -r token; IFS= read -r endpoint; IFS= read -r object; [[ $key$secret$token =~ ^[A-Za-z0-9+/=]+$ && $endpoint =~ ^https://[0-9a-f]{32}\.r2\.cloudflarestorage\.com$ && $object =~ ^[a-z0-9-]+/[A-Za-z0-9._-]+$ ]]; db=$(docker ps -q -f label=com.docker.compose.service=postgres16); [[ -n $db ]]; docker exec $db pg_dump -U mastodon -d mastodon_production -Fc -v </dev/null | docker run --rm -i --env-file <(printf 'RCLONE_CONFIG_R2_%s\n' TYPE=s3 PROVIDER=Cloudflare NO_CHECK_BUCKET=true ACCESS_KEY_ID=$key SECRET_ACCESS_KEY=$secret SESSION_TOKEN=$token ENDPOINT=$endpoint) --entrypoint sh rclone/rclone:1.76.1 -c 'set -o pipefail; apk add -q --no-cache age >&2 && age -r AGE_PUBLIC_KEY | rclone rcat --s3-chunk-size 16M --s3-upload-concurrency 1 --stats 30s --stats-log-level NOTICE --stats-one-line r2:$1' sh $object" SSH_PUBLIC_KEY
LINE
```

足した行を確かめる。

```bash
grep -c ikatodon-db-backup-gha ~/.ssh/authorized_keys   # 1
grep -c AGE_PUBLIC_KEY ~/.ssh/authorized_keys           # 0（置き換わっている）
```

ホスト鍵も読んでおく（手順 6 で使う）。

```bash
awk '{print $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub
```

### 4. R2 のバケットを作る（koba-lab/ikatodon-web）

バケットとライフサイクルは koba-lab/ikatodon-web の Terraform（`cloudflare/backup.tf`）で作る。手順はそちらの `docs/setup.md`。

### 5. R2 の API トークンを作る（ブラウザ）

Cloudflare のダッシュボードの **R2 → API Tokens の Manage → Create Account API token** で作る。

- 権限: **Object Read & Write**
- 対象: **Apply to specific buckets only** → `ikatodon-db-backup`

表示された Access Key ID と Secret Access Key を手順 6 で使う（もう一度は表示されない）。

### 6. Environment と secrets を作る（ブラウザ）

**Settings → Environments → New environment** で `backup` を作る。

- **Required reviewers**: 付けない
- **Deployment branches and tags**: Selected branches and tags → `ikatodon`

**Environment secrets** に登録する。

| 名前                          | 値                                                                                   |
| ----------------------------- | ------------------------------------------------------------------------------------ |
| `BACKUP_SSH_KEY`              | 秘密鍵 `ikatodon-db-backup-gha` の中身                                               |
| `BACKUP_KNOWN_HOSTS`          | `<DB サーバーの IP> ssh-ed25519 AAAA...`（手順 3 のホスト鍵の前に IP を付けた 1 行） |
| `BACKUP_R2_ACCOUNT_ID`        | Cloudflare のアカウント ID                                                           |
| `BACKUP_R2_ACCESS_KEY_ID`     | 手順 5 の Access Key ID                                                              |
| `BACKUP_R2_SECRET_ACCESS_KEY` | 手順 5 の Secret Access Key                                                          |

接続先の IP は `BACKUP_KNOWN_HOSTS` の先頭から読むので、別の secret にはしない。

### 7. 実行する（ブラウザ）

**Actions → DB backup → Run workflow**（ブランチは `ikatodon`）で 1 回動かし、ログで次を確かめる。

- `Dump and upload` に pg_dump のテーブルごとの行と、rclone の転送量が出る
- `Mark as complete` に `完了: ikatodon-db-backup/ikatodon-db-….dump.age（サイズ）` が出る
- R2 のダッシュボードで、ダンプと `.ok` の 2 つが並んでいる

以降も同じ手順で、必要なときに動かす。

## 復元

```bash
# ダッシュボードか rclone で、.ok が付いているダンプを取ってくる
age -d -i ikatodon-db-backup.agekey ikatodon-db-YYYYMMDDTHHMMSSZ.dump.age > mastodon.dump
pg_restore --list mastodon.dump | head   # 読めることの確認
```

本番に戻すときは、Web 2 台を止めてから空の DB に `pg_restore -d mastodon_production`。手順の詳細は実際に戻すときに決める。ときどき手元で `pg_restore` まで通して、読めることを確かめる。

## 注意

- ダンプ中はテーブルに共有ロックがかかる。`ALTER TABLE` を含む migration はダンプが終わるまで待たされるので、ダンプとデプロイを同時に動かさない
- rclone のバージョンを上げるときは、ここの強制コマンド（2 か所）と DB サーバーの行を両方書き換える
