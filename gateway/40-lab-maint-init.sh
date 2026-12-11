#!/bin/sh
# 起動のたびに保守用の入口を閉じた状態にする（接続元の許可なし・保守の時間帯の印なし）
set -eu
mkdir -p /etc/nginx/lab_maint
printf 'deny all;\n' > /etc/nginx/lab_maint/allow.conf
rm -f /etc/nginx/lab_maint/window_open
printf 'set $lab_maint_gen "boot";\n' > /etc/nginx/lab_maint/gen.conf
