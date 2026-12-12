# GitHub Actions からの本番デプロイ

[issue #876](https://github.com/koba-lab/mastodon/issues/876) の対応。手で行っている無停止デプロイの手順を、
そのまま GitHub Actions に載せる（フェーズ 1）。`infrastructure/deploy-design.md` の
`releases/` + `current` 方式や Ansible は nginx 時代の草案で、フェーズ 1 では採用しない。

## 方針

- GitHub-hosted runner から Web サーバー 2 台へ直接 SSH する。Web サーバーは SSH（22）だけを
  受け付けている（`infrastructure.md` 4.6 節）
  - Tunnel 経由の SSH は使わない。デプロイ中はそのノードのトンネルを止めるので切れるうえ、2 台が
    同じトンネルにつながっているため、1 つのホスト名で特定のノードを狙えない
  - セルフホストランナーは使わない（パブリックリポジトリのため。`infrastructure.md` 5 節）
- デプロイ用の SSH 鍵には `authorized_keys` の `restrict,command=` を付け、
  `ikatodon/deploy/ssh-command.sh` に書いた操作しかできないようにする
- 鍵などの secrets は承認付きの Environment `production` に置く。承認されるまでジョブに渡らない
- Actions のログは誰でも読める。ホスト名・IP は secrets に入れてマスクし、ログにはノード番号
  だけを出す。artifact は上げない

## 進め方

1. **SSH の疎通確認**（このドキュメントの手順）: `Deploy check` ワークフローで、Actions から
   2 台へつながることを確かめる
2. デプロイ本体: preflight（サイトの health、Cloudflare のコネクタ 2 台、ghcr のタグ）→
   pre-migration → ノードごとに「pull → トンネル停止 → `up -d` → healthy 待ち → トンネル起動 →
   コネクタ 2 台の復帰確認」→ post-migration。失敗したらそのノードはトンネルを外したまま止める
   （もう片方が配信を続けるので 502 にならない）

## セットアップ

### 1. 鍵を作る（手元の PC）

```bash
ssh-keygen -t ed25519 -N '' -C ikatodon-deploy-gha -f ikatodon-deploy-gha
```

`ikatodon-deploy-gha`（秘密鍵）と `ikatodon-deploy-gha.pub`（公開鍵）ができる。

### 2. 各 Web サーバーに登録する（2 台とも、`mastodon` ユーザーで）

このドキュメントを含む変更が `ikatodon` に入ったら、まず `ssh-command.sh` を取得する。
`git pull` だけではコンテナは入れ替わらない。

```bash
cd ~/live && git pull origin ikatodon
ls -l ~/live/ikatodon/deploy/ssh-command.sh   # 実行権限（x）が付いていること
echo ~                                        # ホームディレクトリの絶対パスを確認
```

`~/.ssh/authorized_keys` に 1 行追加する。`/home/mastodon` は上の `echo ~` の結果に合わせる。
`ssh-ed25519 AAAA...` の部分は `ikatodon-deploy-gha.pub` の中身。

```
restrict,command="/home/mastodon/live/ikatodon/deploy/ssh-command.sh" ssh-ed25519 AAAA... ikatodon-deploy-gha
```

- `restrict`: ポート転送・エージェント転送・PTY などをすべて無効にする
- `command=`: クライアントが何を送ってきても、このスクリプトだけが実行される

ホスト鍵も控えておく（次の手順の `DEPLOY_KNOWN_HOSTS` に使う）。`<IP>` は Actions から接続する
アドレス。

```bash
awk -v h='<IP>' '{print h, $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub
```

`ssh-keyscan` で外から取るより、サーバー上で読む方が確実（途中で差し替えられる余地が無い）。

### 3. Environment と secrets を作る（ブラウザ）

リポジトリの **Settings → Environments → New environment** で `production` を作る。

- **Required reviewers**: `koba-lab`
- **Deployment branches and tags**: Selected branches and tags → `ikatodon`

同じ画面の **Environment secrets** に 4 つ登録する。

| 名前                 | 値                                                     |
| -------------------- | ------------------------------------------------------ |
| `DEPLOY_SSH_KEY`     | 秘密鍵 `ikatodon-deploy-gha` の中身（全行）            |
| `DEPLOY_KNOWN_HOSTS` | 手順 2 の `awk` の出力を 2 台分、2 行にしたもの        |
| `DEPLOY_HOST_1`      | 1 台目の IP（`DEPLOY_KNOWN_HOSTS` と同じ書き方にする） |
| `DEPLOY_HOST_2`      | 2 台目の IP                                            |

登録したら、手元の秘密鍵は消してよい。作り直すときは鍵ペアごと作り直す。

### 4. 疎通を確かめる（ブラウザ）

**Actions → Deploy check → Run workflow**（ブランチは `ikatodon`）→ 実行画面の
**Review deployments** で承認する。

成功すると、ノードごとに次のように出る。

```
ssh: ok
docker compose: ok
~/live: ok
~/ikatodon-web: ok
node1: OK
```

## 鍵を無効にする

各サーバーの `~/.ssh/authorized_keys` から `ikatodon-deploy-gha` の行を消す。GitHub 側の
`DEPLOY_SSH_KEY` も削除する。
