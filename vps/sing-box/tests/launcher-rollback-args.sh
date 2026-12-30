#!/usr/bin/env bash
set -eo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export root
sh_dir=$root/etc/sing-box/sh
mkdir -p "$sh_dir/src" "$root/etc/sing-box/bin"
# 保留启动器和 init 的实际参数处理，只重定向系统路径和服务探测。
sed 's|^\. /etc/|. "$root"/etc/|' sing-box.sh >"$root/launcher"
sed -e 's|^is_core_dir=/etc/|is_core_dir=$root/etc/|' \
    -e 's/^is_systemd=.*/is_systemd=/' -e 's/^is_openrc=.*/is_openrc=/' \
    -e 's|^is_caddy_bin=.*|is_caddy_bin=$root/caddy|' \
    src/init.sh >"$sh_dir/src/init.sh"
cp src/{core,version,backup}.sh "$sh_dir/src/"
touch "$root/etc/sing-box/bin"/tls.{cer,key}
printf '#!/bin/sh\necho "sing-box version 1.13.8"\n' >"$root/etc/sing-box/bin/sing-box"
chmod +x "$root/etc/sing-box/bin/sing-box"
cat >>"$sh_dir/src/core.sh" <<'MOCK'
rollback_latest_backup() { echo "latest $*" >>"$root/called"; }
rollback_backup_transaction_dir() { echo "specific $*" >>"$root/called"; }
is_main_menu() { echo menu >>"$root/called"; }
MOCK
reject() {
    if bash "$root/launcher" rollback "$@" >"$root/log" 2>&1; then exit 1; fi
    grep -q '无效的 rollback 事务 ID' "$root/log"
    [[ ! -e $root/called ]] || exit 1
}
reject "" --yes
reject " " --plan
reject "old --yes" --plan
if bash "$root/launcher" "" >"$root/log" 2>&1; then exit 1; fi
[[ ! -e $root/called ]] || exit 1
bash "$root/launcher" rollback --plan
[[ $(cat "$root/called") == 'latest --plan' ]] || exit 1
bash "$root/launcher"
[[ $(tail -1 "$root/called") == menu ]] || exit 1
echo '[PASS] launcher preserves rollback argument boundaries and no-argument menu'
