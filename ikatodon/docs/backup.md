# DB のバックアップ

DB サーバーの PostgreSQL（koba-lab/ikatodon-db、docker compose の `postgres16`）を必要なときにダンプし、Cloudflare R2 に置く仕組み。定期バックアップは ConoHa 側に任せ、これは migration の前など任意のタイミングで手動で動かす。ワークフローは `.github/workflows/ikatodon-db-backup.yml`。

PITR（WAL アーカイブ）は別の話で、[`infrastructure/backup-design.md`](infrastructure/backup-design.md) の草案のまま。ここで扱うのは手動のフルダンプだけ。

## 決定（2026-12-12）

**ダンプは GitHub Actions のランナーで取る。Web サーバーは SSH のポート転送で DB への道をつなぐだけにする。**

```
ランナー ──SSH -L──▶ Web サーバー 1 台 ──▶ DB:5432（プライベートネットワーク）
   │
   pg_dump -Fc ─▶ age（公開鍵で暗号化）─▶ rclone rcat ─▶ R2
   （すべてランナーのメモリ上をパイプで流れる。ディスクにも artifact にも出さない）
   │
   成功したときだけ <ダンプ名>.ok を置く
```

- `pipefail` で、どの段が失敗しても全体が失敗になる。pg_dump が途中で落ちても rclone はそこまでの中身で書き込みを終えてしまうので、**`.ok` の無いダンプは使わない**
- 古いものは R2 のライフサイクルルールで 30 日後に消す（koba-lab/ikatodon-web の `cloudflare/backup.tf`）
- ホストには何も足さない。鍵・接続先・DB の接続情報は、デプロイと同じものを使う

### ほかの案と比べて

| 案                                                            | 判断     | 理由                                                                                                                                          |
| ------------------------------------------------------------- | -------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| **ランナーで pg_dump（Web は転送だけ）**                      | **採用** | Web が使うのは sshd の転送分（数 MB）だけ。ホストに何も足さない                                                                               |
| Web サーバーで pg_dump・age・rclone                           | 採らない | 約 95 MB 要る（ほぼ rclone）。Web はメモリ 1 GB で空きが 100 MB 前後しかなく、Puma が swap に押し出される                                     |
| DB サーバーで実行（authorized_keys の強制コマンドで起動）     | 採らない | DB の authorized_keys に行を足すことになり、専用の SSH 鍵も要る。メモリは Web と同じだけ使う                                                  |
| Web で pg_dump・age まで、暗号文を SSH で返してランナーが送る | 採らない | ランナーに平文が来ない点は良いが、Web で約 15 MB とコンテナが要る。ジョブにはデプロイ鍵が載っており、平文を避けても守れる範囲はほぼ変わらない |

### Environment は `production`

デプロイと同じ Environment（承認あり、`ikatodon` ブランチ限定）を使う。SSH の鍵・known_hosts・Cloudflare のトークンを共有でき、secrets を二重に持たずに済む。手動で動かすものなので、承認が要っても困らない。

### 鍵が漏れたときに起きること

| 漏れたもの                     | できること                                                                                          |
| ------------------------------ | --------------------------------------------------------------------------------------------------- |
| R2 のトークン（`BACKUP_R2_*`） | バックアップ用バケットの読み書き・削除。中身は age で暗号化されているので、秘密鍵が無ければ読めない |
| age の秘密鍵                   | ダンプを復号できる。GitHub にもサーバーにも置かない                                                 |
| デプロイの SSH 鍵ほか          | [`deploy.md`](deploy.md) のとおり。Web サーバーで何でもでき、DB にも届く                            |

### 使うもの

| 段       | 中身                                                           | 備考                                                                                                        |
| -------- | -------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------- |
| 接続先   | トンネル `ikatodon-web` につながっている Web サーバーの 1 台目 | デプロイと同じく Cloudflare のコネクタから見つける                                                          |
| 接続情報 | Web で動いている `web` コンテナの `DB_HOST` などの環境変数     | `.env.production` と同じ値。ログではマスクする                                                              |
| ダンプ   | `postgres:16` のコンテナで `pg_dump -Fc -v`                    | サーバーと同じメジャーバージョン。`--log-driver none` で平文を Docker のログに残さない                      |
| 暗号化   | `alpine:3` のコンテナに `apk add age` して使う                 | 鍵を作ったときと同じ age を使う（セットアップの手順 1）。公開鍵は Environment の変数 `BACKUP_AGE_RECIPIENT` |
| 転送     | `rclone/rclone:1.76.1` のコンテナで `rcat`                     | 大きさの分からない入力を 32 MiB ずつ送るので、1 つのダンプは 312 GiB まで                                   |
| 保存先   | R2 のバケット `ikatodon-db-backup`                             | ライフサイクル: 30 日で削除、途中で止まったマルチパートアップロードは 1 日で破棄                            |

手元で sshd（Web 役）・`postgres:16`・S3 互換サーバーを立て、転送経由でダンプから復号・`pg_restore` まで通ること、途中で転送が切れたときに失敗になることを確かめてある（2026-12-12）。

## セットアップ

デプロイのセットアップ（[`deploy.md`](deploy.md)）が済んでいることが前提。

### 1. age の鍵を作る（手元の PC）

```bash
age-keygen -o ikatodon-db-backup.agekey
```

age が無ければ Docker で作れる（秘密鍵は画面に出るので、そのまま保管先へ移す）。

```bash
docker run --rm alpine:3 sh -c 'apk add -q age && age-keygen'
```

- 秘密鍵（`AGE-SECRET-KEY-1…`）は**復元に必須**。失うとすべてのダンプが読めなくなる。`.env.production` と同じく個人の保管庫に置き、2 か所以上に残す（[`infrastructure/backup-design.md`](infrastructure/backup-design.md) の「保管方針」）。GitHub にもサーバーにも置かない
- 公開鍵（`age1…`）は手順 4 で使う

### 2. R2 のバケットを作る（koba-lab/ikatodon-web）

バケットとライフサイクルは koba-lab/ikatodon-web の Terraform（`cloudflare/backup.tf`）で作る。手順はそちらの `docs/setup.md`。

### 3. R2 の API トークンを作る（ブラウザ）

Cloudflare のダッシュボードの **R2 → API Tokens の Manage → Create Account API token** で作る。

- 権限: **Object Read & Write**
- 対象: **Apply to specific buckets only** → `ikatodon-db-backup`

表示された Access Key ID と Secret Access Key を手順 4 で使う（もう一度は表示されない）。

### 4. Environment `production` に足す（ブラウザ）

**Settings → Environments → production** で登録する。

| 種類     | 名前                          | 値                          |
| -------- | ----------------------------- | --------------------------- |
| Secret   | `BACKUP_R2_ACCESS_KEY_ID`     | 手順 3 の Access Key ID     |
| Secret   | `BACKUP_R2_SECRET_ACCESS_KEY` | 手順 3 の Secret Access Key |
| Variable | `BACKUP_AGE_RECIPIENT`        | 手順 1 の公開鍵（`age1…`）  |

### 5. 実行する（ブラウザ）

**Actions → DB backup → Run workflow**（ブランチは `ikatodon`）で動かし、承認する。ログで次を確かめる。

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

- ダンプ中はテーブルに共有ロックがかかる。`ALTER TABLE` を含む migration はダンプが終わるまで待たされる。デプロイと同じ concurrency group にしてあるので、同時には動かない
- ダンプは転送元の Web サーバーを通る。メモリはほとんど使わないが、ダンプの大きさ分の通信と SSH の暗号化の CPU は使う
