# GitHub Actions からの本番デプロイ

[issue #876](https://github.com/koba-lab/mastodon/issues/876) の対応。デプロイの方式を決めた記録と、その前提を置く。

`infrastructure/deploy-design.md` は nginx 時代の草案で、方式の判断はこのファイルの内容が優先する。

## 決定（2026-12-12）

**GitHub Actions から SSH で Web サーバーを操作し、1 台ずつ入れ替える（下の案 A）。手順はワークフロー（`.github/workflows/ikatodon-deploy.yml`）の step に直接書く。**

```
GitHub Actions（ikatodon-deploy.yml）
   ├ 起動・承認・secrets の保管
   └ 手順（step ごとに状態が見える）
   │ SSH
   ▼
node1 → node2（1 台ずつ）
```

### 比べた案

| 案                                                                        | 判断               | 理由                                                                                     |
| ------------------------------------------------------------------------- | ------------------ | ---------------------------------------------------------------------------------------- |
| **A. 押し込む**: Actions から SSH で各ノードを操作する                    | **採用**           | 手順はほぼ `docker compose` と `curl` で、ワークフローの step に書ける。ツールが増えない |
| **B. 常駐させる**: 各ノードにデプロイツールを常駐させる（Komodo など）    | **却下**           | 管理しないといけないツールが増え、A を超えるメリットが見られない                         |
| **C. 入れ替える**: 新しい VPS を作ってトンネルに参加させ、古い VPS を消す | **最善だが見送り** | やることが多いため今回は見送る。将来の移行先の候補として残す                             |

### A にした理由

Cloudflare Tunnel への移行（`infrastructure.md` 4.6 節）で、入れ替えの「切り替え」がトンネルのコンテナを止める・起動するだけになった。手順はどれも SSH 越しの `docker compose` で済む。

| 手順                                | 書き方                                             |
| ----------------------------------- | -------------------------------------------------- |
| 1 台ずつ、失敗したら次へ進まない    | ノードのループと `set -euo pipefail`               |
| トンネルの停止・起動                | `docker compose stop tunnel` / `up -d tunnel`      |
| `up -d` して healthy になるまで待つ | `docker compose up -d --wait`                      |
| `/health`、Cloudflare のコネクタ    | `curl`（コネクタは `jq` で絞る）                   |
| migration を 1 回だけ流す           | 入れ替えの前後に、1 台だけに対して別の step で流す |

最初は Ansible で書いた（PR 919）が、同じ日にワークフローの step へ書き直した。Ansible を使っても中身は SSH でコマンドを順に流すだけで、そのためにモジュール用の Python（ホストに入れずコンテナで動かすラッパー）や venv を抱える利点が小さかったため。SSH を使わずエージェント経由で操作する方式（AWS CodeDeploy のようなもの）ならツールを入れる意味があるが、SSH で操作するならワークフローで足りる。

手順はワークフローの `run:` に直接書き、別のシェルスクリプトのファイルは作らない。自前のシェルスクリプトを SSH の強制コマンド（`authorized_keys` の `command=`）にする案も採らない。その代わり、デプロイ用の鍵は任意のコマンドを実行できるので、承認付きの Environment（`ikatodon` ブランチに限定）で secrets を守る。

### B を却下した理由

- Komodo（Core + 各ノードに Periphery）が最も近いが、Core とその DB の置き場所が要るうえ、「トンネルを止めて healthy を待つ」部分は Komodo の Action で結局自作になる。常駐するエージェントは root 相当で、守る対象も増える
- doco-cd や Watchtower は各ノードが独立して動くため、「1 台ずつ」の調整ができない。2 台が同時に入れ替わって止まり得る。Watchtower はメンテナンスも終了している

### C を見送った理由と、やるときに確かめること

トンネルのトークンがイメージに焼き込んである（koba-lab/ikatodon-web）ので、新しいサーバーでコンテナを起動するだけで Cloudflare の振り分け先に加わる。その場で入れ替えないので 502 が構造的に起きず、戻すときは古いサーバーを残しておくだけで済む。Ubuntu 18.04 のサポート切れも同時に解消できる。

ただし設計することが多い。やるときに確かめること:

- ConoHa の VPS 割引きっぷはサーバーに適用する前払い。サーバーを作り直すたびにきっぷがどうなるか（新しいサーバーへ移せるか、残りの期間が無駄になるか）は公式のサポートページに記載が見当たらない（2026-12-12 時点）。ConoHa に問い合わせる。サーバーを残したまま OS を再インストールする形なら、きっぷは影響を受けない見込み
- 新しいサーバーへ `.env.production` を渡す方法
- DB / Redis の接続許可（プライベート IP が変わる場合）
- サーバーの作成からイメージの pull まで数分かかる。その間は古いサーバーが配信を続ける
- Terraform で作る（ConoHa VPS は OpenStack の API で操作できる）。サーバーの初期設定（Docker、compose ファイル、`.env.production`）の配り方も決める

## 共通の方針

- ホストに置くものは増やさない。デプロイのためにホストへ入れるもの（エージェント、Python など）は無く、SSH で `docker compose`・`curl` を使うだけ
- ホストにソースは置かない。`~/live` にあるのは `docker-compose.yml` と `.env.production` だけで、`docker-compose.yml` はデプロイのたびにワークフローが `ikatodon` ブランチのものを送る。`.env.production` はホストにだけ置く
- GitHub-hosted runner から Web サーバーへ直接 SSH する。Web サーバーは SSH（22）だけを受け付けている
  - Tunnel 経由の SSH は使わない。デプロイ中はそのノードのトンネルを止めるので切れるうえ、2 台が同じトンネルにつながっているため、1 つのホスト名で特定のノードを狙えない
  - セルフホストランナーは使わない（パブリックリポジトリのため。`infrastructure.md` 5 節）
- 鍵などの secrets は承認付きの Environment `production` に置く。承認されるまでジョブに渡らない
- Web サーバーの IP は secrets に持たない。Cloudflare のトンネル `ikatodon-web` につながっているコネクタの origin_ip から毎回見つける（2 台そろっていなければ始めない）。同じ情報を 2 か所で管理しないため
  - cloudflared は IPv6 で Cloudflare につなぐので origin_ip は IPv6 になるが、GitHub Actions の runner は IPv6 を使えない。ConoHa VPS の IPv6 は末尾 4 つに IPv4 を書いた形なので、そこから IPv4 に戻して SSH する。ConoHa の付け方に頼った暫定の方法で、C にしたら見直す
- 接続先はホスト鍵で固定する。`known_hosts` には IP を書かず鍵だけを登録するので、鍵が違うホストには SSH がつながらない
- Actions のログは誰でも読める。見つけた IP（元の IP と IPv4 の両方）は使う前に `::add-mask::` で伏せ、ログにはノード番号だけを出す。artifact は上げない
- 1 台の入れ替えに失敗したら、そのノードはトンネルを外したまま止める。もう片方が配信を続けるので 502 にならない。自動ロールバックは最初は行わない

## デプロイの流れ

```
① 承認
② preflight     サイトの health、ghcr にタグがあるか、Cloudflare のコネクタ 2 台から Web サーバーを見つける
③ 準備          両ノードへ docker-compose.yml を送り、compose pull（まだ入れ替えない）。ghcr へはワークフローの GITHUB_TOKEN でログインし、pull 後にログアウトする
④ pre-migrate   1 台で 1 回（未適用が無ければ何もしない）
⑤ node1         トンネル停止 → up -d → healthy → トンネル起動 → コネクタ 2 台に戻ったか確認
⑥ node2         同じ
⑦ post-migrate  全台の入れ替え後に 1 回
⑧ 最終確認
⑨ 掃除          両ノードで、使っていないイメージを消す（docker image prune --all）
```

pre-migration・post-migration は毎回流す。未適用の migration が無ければ `db:migrate` は何もしないので、バージョンの差分で要否を判断しない（post-migration が失敗したあとに同じタグで再実行すると、差分は空でも未適用の migration が残っているため）。

掃除は、2 台とも入れ替わって最終確認まで通ったときだけ行う。

- 消すのはコンテナが 1 つも使っていないイメージ。Mastodon の古い版のほか、トンネルの古いイメージも消える。動いているトンネルのイメージは消えない
- 直前の版も残さない。戻すときも `docker-compose.yml` のタグを戻してこのワークフローを流すので、ghcr から取り直せる
- 失敗しても警告だけで、デプロイは成功のまま終わる。残ったイメージは次のデプロイで消える
- `--all` の無い `docker image prune` は、タグの付いた古い版を消さない

## セットアップ

### 1. デプロイ用の鍵を作る（手元の PC）

```bash
ssh-keygen -t ed25519 -N '' -C ikatodon-deploy-gha -f ikatodon-deploy-gha
```

公開鍵 `ikatodon-deploy-gha.pub` を、2 台とも `mastodon` ユーザーの `~/.ssh/authorized_keys` に追加する。

ホスト鍵は各サーバーで読み、`DEPLOY_KNOWN_HOSTS` に使う。IP は書かず、ホスト名を `*` にする（接続先の IP は Cloudflare から見つけるため。鍵が一致しないホストにはつながらない）。

```bash
awk '{print "*", $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub
```

### 2. Cloudflare の API トークンを作る

Cloudflare のダッシュボードの **アカウント設定 → Access management → アカウント API トークン** で、権限が **アカウント全体 → Cloudflare One Connector: cloudflared → Read** だけのトークンを作る（検索欄に `cloudflared` と入れると出る）。アカウント ID とトンネル ID はこのトークンとトンネル名から引くので、別に登録しない。

### 3. Environment と secrets を作る（ブラウザ）

**Settings → Environments → New environment** で `production` を作る。

- **Required reviewers**: `koba-lab`
- **Deployment branches and tags**: Selected branches and tags → `ikatodon`

**Environment secrets** に登録する。

| 名前                      | 値                                              |
| ------------------------- | ----------------------------------------------- |
| `DEPLOY_SSH_KEY`          | 秘密鍵 `ikatodon-deploy-gha` の中身             |
| `DEPLOY_KNOWN_HOSTS`      | 手順 1 の `awk` の出力を 2 台分、2 行にしたもの |
| `DEPLOY_CLOUDFLARE_TOKEN` | 手順 2 のトークン                               |

### 4. 実行する（ブラウザ）

**Actions → Deploy → Run workflow**（ブランチは `ikatodon`）で実行し、**Review deployments** で承認する。デプロイするバージョンは入力せず、`ikatodon` ブランチの `docker-compose.yml` のタグを使う（web・streaming・sidekiq のタグと、web の `SOURCE_TAG` がそろっていなければ止まる）。承認の前に、実行画面の `version` ジョブにデプロイするバージョンが出るので、それを確かめてから承認する。

`dry_run` は既定でオンになっている。オンのときも同じ step を最後まで通す。

| 実際にやる                                                                               | やらない                                                               | 予測だけ                                                               |
| ---------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| SSH、Cloudflare・health・ghcr の確認、ホストの `docker-compose.yml` と送るものの差分表示 | `docker-compose.yml` の送付、`compose pull`、migration、イメージの掃除 | トンネルの停止・起動、コンテナの入れ替え（`docker compose --dry-run`） |

ホストのファイルとコンテナには触らない。入れ替えるときは `dry_run` を外す。

### 5. ホストのソースを片付ける（各サーバー、1 回だけ）

`git pull` で更新していたころの `~/live` には、本体のソースが丸ごと残っている。`docker-compose.yml` を送る形のデプロイが一度成功し、`public/system` のマウントが外れてから片付ける。2 台とも、1 台ずつ行う。デプロイと DB バックアップのワークフローが動いていないときに行う（途中で `~/live` が一時的に空になるため）。

1. 残すべきファイルが `.env.production` と `docker-compose.yml` のほかに無いかを見る。`public/system` は使っていない（メディアはオブジェクトストレージ）。`docker-compose.override.yml` があれば中身を確かめ、必要なら手順 2 の `cp` に含めて残す

   ```bash
   cd ~/live && git status --porcelain --ignored
   ```

   cron（`tootctl media remove` など）がホストのソースを直接使っていないことも見る。`docker compose run` で動かしているなら、`docker-compose.yml` と `.env.production` だけで動く

   ```bash
   crontab -l | grep live
   ```

2. 2 つだけを入れた `~/live` を作り直す。動いているコンテナには影響しない（compose のプロジェクト名はディレクトリ名の `live` のまま）

   ```bash
   cd ~
   mv live live.old
   mkdir live
   cp -p live.old/.env.production live.old/docker-compose.yml live/
   cd live && docker compose ps
   ```

   `docker compose ps` に web・sidekiq・streaming が出れば良い

3. 次のデプロイ（`dry_run` オンで十分）が通ったら、古いほうを消す

   ```bash
   rm -rf ~/live.old
   ```

### 反映を確かめる

- 実行画面の **Summary** に、ノードごとの web・sidekiq・streaming の「入れ替え前 → 入れ替え後」のイメージが表で出る。入れ替え後のイメージが新しいタグでなければ、ワークフローがそのノードで止まる
- about ページの「ソースコード」リンク（`/api/v2/instance` の `source_url`）が `https://github.com/koba-lab/mastodon/tree/<タグ>` を指す。`docker-compose.yml` の web に `GITHUB_REPOSITORY` と `SOURCE_TAG` を渡しているため

### 上流の版が同じままイカトドン側だけを出し直す

タグに 4 つ目の数字を付ける（`v5.0.1.1` など）。ビルドは PEP 440 の形としてそのタグでイメージを作る。Mastodon が名乗るバージョン（`5.0.1`）は変わらないので、反映は上のイメージの表とソースコードリンクで確かめる。

初めて使うときは、次の順に試す。

1. `dry_run` オンで実行する（`ikatodon` ブランチが今の本番のバージョンを指している状態で）
2. `dry_run` オフで、4 つ目の数字を付けたタグ（今の本番が `v5.0.1` なら `v5.0.1.1`）で実行する。中身は同じでもタグが変わるのでコンテナが入れ替わり、無停止の入れ替えを本当に試せる（同じタグのままだとコンテナは入れ替わらない）
3. 新しいバージョンで本番のデプロイ
