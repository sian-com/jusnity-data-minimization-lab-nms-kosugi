#!/usr/bin/env bash
# 保守用の入口（gateway）を、保守のときだけ・許可した接続元にだけ開ける（都度接続＋接続元アドレス制限）。
#   ./scripts/maint_window.sh open <接続元CIDR>   例：./scripts/maint_window.sh open 192.0.2.10/32
#   ./scripts/maint_window.sh close
#   ./scripts/maint_window.sh status
# 作業が終わったら必ず close する。gateway のコンテナを作り直すと閉じた状態に戻る。
# 設定を書き換えたあと nginx を reload し、新しい設定の世代が /gw/health に出るまで待ってから終わる（最大10秒）。
set -euo pipefail

cd "$(dirname "$0")/.."

usage() { echo "usage: $0 open <CIDR> | close | status" >&2; exit 2; }

# apply <allow.conf の中身> <open|closed>
apply() {
  local allow_body="$1" window="$2" gen
  gen="$(python3 -c 'import secrets; print(secrets.token_hex(6))')"
  docker compose exec -T gateway sh -c '
    set -eu
    printf "%s\n" "$1" > /etc/nginx/lab_maint/allow.conf
    if [ "$2" = open ]; then touch /etc/nginx/lab_maint/window_open; else rm -f /etc/nginx/lab_maint/window_open; fi
    printf "set \$lab_maint_gen \"%s\";\n" "$3" > /etc/nginx/lab_maint/gen.conf
    nginx -t -q
    nginx -s reload
  ' _ "$allow_body" "$window" "$gen"
  local seen=0
  for _ in $(seq 1 20); do
    if docker compose exec -T gateway wget -qO- -T 2 http://127.0.0.1:8080/gw/health 2>/dev/null | grep -q "\"maint_gen\":\"${gen}\""; then
      seen=$((seen + 1))
      [[ "$seen" -ge 2 ]] && return 0
    fi
    sleep 0.5
  done
  echo "ERROR: gateway did not load the new maintenance setting (gen=${gen})" >&2
  return 1
}

case "${1:-}" in
  open)
    [[ $# -eq 2 ]] || usage
    cidr="$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_network(sys.argv[1], strict=True))' "$2" 2>/dev/null)" \
      || { echo "ERROR: CIDR の形ではありません: $2" >&2; exit 2; }
    apply "allow ${cidr};
deny all;" open
    echo "maintenance window OPEN for ${cidr}"
    ;;
  close)
    [[ $# -eq 1 ]] || usage
    apply "deny all;" closed
    echo "maintenance window CLOSED"
    ;;
  status)
    [[ $# -eq 1 ]] || usage
    docker compose exec -T gateway sh -c 'if [ -f /etc/nginx/lab_maint/window_open ]; then echo "window: open"; else echo "window: closed"; fi; echo "allow.conf:"; cat /etc/nginx/lab_maint/allow.conf'
    ;;
  # 検査用（verify_fixed.sh が使う）：許可リストと時間帯の印を別々に設定する
  _set)
    [[ $# -eq 3 ]] || usage
    case "$3" in open|closed) ;; *) usage ;; esac
    if [[ "$2" == "none" ]]; then
      apply "deny all;" "$3"
    else
      cidr="$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_network(sys.argv[1], strict=True))' "$2" 2>/dev/null)" \
        || { echo "ERROR: CIDR の形ではありません: $2" >&2; exit 2; }
      apply "allow ${cidr};
deny all;" "$3"
    fi
    echo "maintenance setting: allow=$2 window=$3"
    ;;
  *)
    usage
    ;;
esac
