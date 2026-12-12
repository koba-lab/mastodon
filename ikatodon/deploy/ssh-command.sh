#!/usr/bin/env bash
#
# GitHub Actions からのデプロイ用 SSH 鍵の強制コマンド（authorized_keys の command=）。
#
# この鍵でログインすると、クライアントが何を送ってきても sshd はこのスクリプトだけを実行し、
# 送られたコマンドは $SSH_ORIGINAL_COMMAND に入る。ここで許可したサブコマンド以外は拒否する。
# 鍵が漏れても、できるのはここに書いた操作だけになる。
#
# Actions のログはパブリックリポジトリでは誰でも読めるため、ホスト名・IP・環境変数・
# .env.production の中身など、サーバーを特定できる情報や秘密を出力しないこと。
#
# 設定手順は ikatodon/docs/deploy.md を参照。

set -euo pipefail

# git pull でこのファイル自体が書き換わっても、実行中の処理が途中から別の内容に
# ならないように、全体を関数として読み込んでから実行する。
main() {
  local cmd="${SSH_ORIGINAL_COMMAND:-}"

  case "$cmd" in
    ping)
      ping_node
      ;;
    *)
      echo "error: unsupported command" >&2
      exit 64
      ;;
  esac
}

# 疎通確認。デプロイに必要なものが揃っているかも合わせて見る。
ping_node() {
  local ok=1

  echo "ssh: ok"

  if docker compose version >/dev/null 2>&1; then
    echo "docker compose: ok"
  else
    echo "docker compose: NG（docker を実行できない）"
    ok=0
  fi

  for dir in "$HOME/live" "$HOME/ikatodon-web"; do
    if [ -f "$dir/docker-compose.yml" ]; then
      echo "~/${dir##*/}: ok"
    else
      echo "~/${dir##*/}: NG（docker-compose.yml が無い）"
      ok=0
    fi
  done

  [ "$ok" -eq 1 ]
}

main "$@"
exit
