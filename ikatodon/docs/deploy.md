# GitHub Actions からの本番デプロイ

[issue #876](https://github.com/koba-lab/mastodon/issues/876) の対応。デプロイの方式を決めた記録と、その前提を置く。

`infrastructure/deploy-design.md` は nginx 時代の草案で、方式の判断はこのファイルの内容が優先する。

## 決定（2026-12-12）

**GitHub Actions から Ansible を実行し、Web サーバーを 1 台ずつ入れ替える（下の案 A）。**

```
GitHub Actions …… 起動・承認・secrets の保管だけ
   │ ansible-playbook
   ▼
Ansible（ikatodon/ansible/）
   ├ デプロイ（1 台ずつ入れ替え）
   └ 構成管理（compose override、ufw、.env の秘密でない部分など）
   │ SSH
   ▼
node1 → node2（1 台ずつ）
```

### 比べた案

| 案                                                                        | 判断               | 理由                                                                                                                                                      |
| ------------------------------------------------------------------------- | ------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **A. 押し込む**: Actions から SSH で各ノードを操作する（Ansible）         | **採用**           | 手順がすべて Ansible の標準モジュールで書け、自前のスクリプトを保守せずに済む。ロードマップの構成管理（`infrastructure.md` 付録の段階 2）と同じ道具で揃う |
| **B. 常駐させる**: 各ノードにデプロイツールを常駐させる（Komodo など）    | **却下**           | 管理しないといけないツールが増え、Ansible を超えるメリットが見られない                                                                                    |
| **C. 入れ替える**: 新しい VPS を作ってトンネルに参加させ、古い VPS を消す | **最善だが見送り** | やることが多いため今回は見送る。将来の移行先の候補として残す                                                                                              |

### A にした理由

Cloudflare Tunnel への移行（`infrastructure.md` 4.6 節）で、入れ替えの「切り替え」がトンネルのコンテナを止める・起動するだけになった。草案で「Ansible をデプロイに使うと切り替えもロールバックも自作になる」として見送った理由が無くなった。

| 手順                                | Ansible での書き方                                        |
| ----------------------------------- | --------------------------------------------------------- |
| 1 台ずつ、失敗したら次へ進まない    | `serial: 1` と `max_fail_percentage: 0`                   |
| トンネルの停止・起動                | `community.docker.docker_compose_v2`（stopped / present） |
| `up -d` して healthy になるまで待つ | `community.docker.docker_compose_v2` の `wait: true`      |
| `/health`、Cloudflare のコネクタ数  | `ansible.builtin.uri`                                     |
| migration を 1 回だけ流す           | 1 台だけを対象にした別の play に分ける（下の注意）        |

`run_once: true` は play 全体ではなく `serial` のバッチごとに 1 回効く。入れ替えの play（`serial: 1`）に migration を置くとノードごとに流れ、post-migration が全台の入れ替え前に走り得る。pre-migration・入れ替え・post-migration は別々の play にし、migration の play は 1 台だけを対象にする。

自前のシェルスクリプトを SSH の強制コマンド（`authorized_keys` の `command=`）にする案も検討したが、保守するスクリプトが増えるため採らない。その代わり、デプロイ用の鍵は任意のコマンドを実行できるので、承認付きの Environment（`ikatodon` ブランチに限定）で secrets を守る。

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
- Terraform で作る（ConoHa VPS は OpenStack の API で操作できる）。A で書いた Ansible はサーバーの初期設定に流用する

## 共通の方針

- Ansible のモジュールを動かす Python もホストに入れず、コンテナで動かす（`ikatodon/ansible/python-in-docker`）。言語のランタイムはホストに入れない方針で、Ruby や Node.js もホストには無い。ホストに置くものは増やさず、ラッパーはリポジトリと一緒に `~/live` に届く
- GitHub-hosted runner から Web サーバーへ直接 SSH する。Web サーバーは SSH（22）だけを受け付けている
  - Tunnel 経由の SSH は使わない。デプロイ中はそのノードのトンネルを止めるので切れるうえ、2 台が同じトンネルにつながっているため、1 つのホスト名で特定のノードを狙えない
  - セルフホストランナーは使わない（パブリックリポジトリのため。`infrastructure.md` 5 節）
- 鍵などの secrets は承認付きの Environment `production` に置く。承認されるまでジョブに渡らない
- Web サーバーの IP は secrets に持たない。Cloudflare のトンネル `ikatodon-web` につながっているコネクタの origin_ip から毎回見つける（2 台そろっていなければ始めない）。同じ情報を 2 か所で管理しないため
  - cloudflared は IPv6 で Cloudflare につなぐので origin_ip は IPv6 になるが、GitHub Actions の runner は IPv6 を使えない。ConoHa VPS の IPv6 は末尾 4 つに IPv4 を書いた形なので、そこから IPv4 に戻して SSH する（`ikatodon/ansible/origin-ipv4`）。ConoHa の付け方に頼った暫定の方法で、C にしたら見直す
- 接続先はホスト鍵で固定する。`known_hosts` には IP を書かず鍵だけを登録するので、鍵が違うホストには SSH がつながらない
- Actions のログは誰でも読める。IP を扱うタスクは `no_log` にし、ログにはノード番号だけを出す。artifact は上げない
- 1 台の入れ替えに失敗したら、そのノードはトンネルを外したまま止める。もう片方が配信を続けるので 502 にならない。自動ロールバックは最初は行わない

## デプロイの流れ（予定）

```
① 承認
② preflight     サイトの health、ghcr にタグがあるか、Cloudflare のコネクタ 2 台から Web サーバーを見つける
③ 準備          両ノードで git pull と compose pull（まだ入れ替えない）
④ pre-migrate   1 台で 1 回（未適用が無ければ何もしない）
⑤ node1         トンネル停止 → up -d → healthy → トンネル起動 → コネクタ 2 台に戻ったか確認
⑥ node2         同じ
⑦ post-migrate  全台の入れ替え後に 1 回
⑧ 最終確認
```

pre-migration・post-migration は毎回流す。未適用の migration が無ければ `db:migrate` は何もしないので、バージョンの差分で要否を判断しない（post-migration が失敗したあとに同じタグで再実行すると、差分は空でも未適用の migration が残っているため）。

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

**Actions → Deploy → Run workflow**（ブランチは `ikatodon`）で実行し、**Review deployments** で承認する。デプロイするバージョンは入力せず、`ikatodon` ブランチの `docker-compose.yml` のタグを使う（web・streaming・sidekiq のタグがそろっていなければ止まる）。承認の前に、実行画面の `version` ジョブにデプロイするバージョンが出るので、それを確かめてから承認する。

`dry_run` は既定でオンになっている。オンのときは `deploy.yml` を `--check` で最後まで通す。

| 実際にやる                                                                                       | やらない                              | 予測だけ                                                               |
| ------------------------------------------------------------------------------------------------ | ------------------------------------- | ---------------------------------------------------------------------- |
| SSH、Cloudflare・health・ghcr の確認、Python イメージの pull、ホストのソースが pull できる状態か | `git pull`、`compose pull`、migration | トンネルの停止・起動、コンテナの入れ替え（`docker compose --dry-run`） |

ホストのソースとコンテナには触らない。dry run は `git pull` しないので、Python のラッパーは前回のデプロイで届いたものを使う。入れ替えるときは `dry_run` を外す。

初めて使うときは、次の順に試す。

0. 2 台とも手で `git -C ~/live pull origin ikatodon` する（ラッパー `python-in-docker` をホストに届けるため。初回だけ）
1. `dry_run` オンで実行する（`ikatodon` ブランチが今の本番のバージョンを指している状態で）
2. `dry_run` オフで、同じ状態のまま実行する。イメージが同じなのでコンテナは入れ替わらず、トンネルを 1 台ずつ止めて戻す流れだけが通る
3. 新しいバージョンで本番のデプロイ
