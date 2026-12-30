#!/usr/bin/env bash
set -eo pipefail
# shellcheck source=tests/lib/repo_paths.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/repo_paths.sh" || exit 1
cd "$SING_BOX_ROOT"

bash -n migrate-legacy-vps.sh
bash -n tests/migrate-legacy-vps.sh
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -x migrate-legacy-vps.sh tests/migrate-legacy-vps.sh
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export tmp root fault
tar zcf "$tmp/code.tar.gz" LICENSE README.md install.sh sing-box.sh src
tar tzf "$tmp/code.tar.gz" >"$tmp/list"
if grep -q 'migrate-legacy-vps.sh' "$tmp/list"; then exit 1; fi
mkdir "$tmp"/{source,mock,scratch}
tar zxf "$tmp/code.tar.gz" -C "$tmp/source"
export PATH="$tmp/mock:$PATH" TMPDIR="$tmp/scratch"

IS_MIGRATE_LIB_ONLY=true . ./migrate-legacy-vps.sh
declare -f migration_paths >"$tmp/paths"
echo "migration_paths \"\$root\"" >>"$tmp/paths"
version=$(sed -n 's/^is_sh_ver=//p' sing-box.sh)
is_sh_dir=$PWD
[[ $(script_identity) == "$version ExNG51/envi.ruleset" ]]

# 通过管道执行入口；仅交互测试替换控制终端，避免读取用户输入。
echo 'IS_MIGRATE_LIB_ONLY=true' >"$tmp/run"
cat migrate-legacy-vps.sh >>"$tmp/run"
cat >>"$tmp/run" <<'RUN'
migration_paths "$root"
migration_paths() { :; }
require_root() { :; }
command() {
    if [[ $1 == -v ]]; then
        [[ $2 == systemctl && $init == openrc ]] && return 1
        [[ $2 == curl && $fault == wget ]] && return 1
    fi
    builtin command "$@"
}
main "$@"; exit $?
RUN
sed "s|/dev/tty|\"\$root/tty\"|g" "$tmp/run" >"$tmp/tty-run"

# 复用同一版本安装器的暂存、替换、备份和成功回执，仅隔离下载与系统路径。
sed '/^if .*IS_INSTALL_LIB_ONLY/,$d' install.sh >"$tmp/installer"
cat >>"$tmp/installer" <<'INSTALL'
. "$tmp/paths"
ensure_root_for_execution() { :; }
cd "$tmp/source" || exit 10
local_install=1
[[ $1 == --update-script && ( $2 == --yes || $2 == --dry-run ) ]] || exit 11
if read -r ignored; then exit 12; fi
echo "$*" >"$tmp/args"
main "$@" || exit 13
txn=$is_backup_dir/$(<"$is_backup_dir/latest")
case $fault in
    config) echo changed >>"$is_core_dir/config.json" ;;
    env-before) echo changed >>"$TUIC_HOP_INSTANCE_DIR/10443.env" ;;
    pid) echo 43 >"$root/pid" ;;
    ticks) sed 's/ 123$/ 456/' "$proc_dir/42/stat" >"$proc_dir/42/stat.new"; mv "$proc_dir/42/stat.new" "$proc_dir/42/stat" ;;
    repo) echo 'is_sh_repo=wrong/repo' >>"$is_sh_dir/src/init.sh" ;;
    manifest) echo invalid >"$txn/manifest.json" ;;
    missing) mv "$txn/$(jq -r '.files[0].backup_path' "$txn/manifest.json")" "$txn/gone" ;;
    exit) exit 14 ;;
esac
INSTALL

# 新命令入口执行真实 refresh-runtime，服务和 nft 操作落到 mock 中。
sed -n '1p; /^is_sh_ver=/p' sing-box.sh >"$tmp/source/sing-box.sh"
cat >>"$tmp/source/sing-box.sh" <<'LAUNCHER'
. "$tmp/paths"
[[ $* == 'tuic hop refresh-runtime' ]] || exit 15
if read -r ignored; then exit 16; fi
"$is_core_bin" version || exit 17
TUIC_HOP_BASE_DIR=$root/etc/tuic-port-hopping
. "$is_sh_dir/src/backup.sh"
. "$is_sh_dir/src/tuic_port_hopping.sh"
[[ $fault != stale ]] || exit 0
tuic_hop_refresh_runtime || exit 18
case $fault in
    env) echo changed >>"$TUIC_HOP_INSTANCE_DIR/10443.env" ;;
    nft) echo changed >>"$TUIC_HOP_NFT_RULE_DIR/tuic-port-hopping-10443.nft" ;;
    table | active) touch "$root/$fault" ;;
    tuic-manifest) echo invalid >"$IS_BACKUP_TXN_DIR/manifest.json" ;;
    tuic-missing) mv "$IS_BACKUP_TXN_DIR/$(jq -r '.files[0].backup_path' "$IS_BACKUP_TXN_DIR/manifest.json")" "$IS_BACKUP_TXN_DIR/gone" ;;
esac
LAUNCHER

cat >"$tmp/mock/systemctl" <<'MOCK'
#!/usr/bin/env bash
[[ $init == systemd ]] || exit 19
case $* in
'show -p ActiveState -p SubState -p MainPID sing-box.service')
    pid=$(<"$root/pid")
    if [[ $pid == 0 ]]; then echo -e 'ActiveState=inactive\nSubState=dead'
    else echo -e 'ActiveState=active\nSubState=running'; fi
    echo "MainPID=$pid" ;;
'is-active tuic-port-hopping@10443.service')
    if [[ -f $root/active ]]; then echo inactive; exit 3; fi
    echo active ;;
'is-active tuic-port-hopping@443.service') echo inactive; exit 3 ;;
daemon-reload) echo "$*" >>"$root/actions" ;;
*) exit 20 ;;
esac
MOCK
cat >"$tmp/mock/nft" <<'MOCK'
#!/usr/bin/env bash
[[ $* == 'list table inet tuic_hopping_10443' && ! -f $root/table ]]
MOCK
cat >"$tmp/mock/curl" <<'MOCK'
#!/usr/bin/env bash
echo "$*" >"$tmp/download"
cat "$tmp/payload"
MOCK
cat >"$tmp/mock/wget" <<'MOCK'
#!/usr/bin/env bash
echo "$https_proxy $*" >"$tmp/download"
cat "$tmp/payload"
MOCK
chmod +x "$tmp/mock/"*

host() {
    root=$(mktemp -d "$tmp/host.XXXXXX")
    migration_paths "$root"
    export init=${1:-systemd}
    mkdir -p "$is_sh_dir/src" "$is_core_dir"/{bin,conf} "$root"/{usr/local/bin,run,proc/42}
    printf 'is_sh_ver="v1.35"\n' >"$is_sh_dir/sing-box.sh"
    cat >"$is_sh_dir/src/init.sh" <<'LEGACY'
is_sh_owner='ExNG51'
is_sh_repo=$is_sh_owner/$is_core
touch "$tmp/sourced"
LEGACY
    cat >"$is_core_bin" <<'CORE'
#!/usr/bin/env bash
[[ $1 == version ]] || exit 1
echo 'sing-box version 1.13.8'
CORE
    chmod +x "$is_core_bin"
    touch "$is_core_dir"/bin/tls.{cer,key}
    echo '{}' >"$is_core_dir/config.json"
    echo '{}' >"$is_core_dir/conf/tuic.json"
    echo 42 >"$root/pid"
    printf '%s\0run\0' "$is_core_bin" >"$proc_dir/42/cmdline"
    echo '42 (sing ) box) S 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 123' >"$proc_dir/42/stat"
}

legacy_tuic() {
    mkdir -p "$TUIC_HOP_INSTANCE_DIR" "$TUIC_HOP_NFT_RULE_DIR" \
        "$(dirname "$TUIC_HOP_APPLY_SCRIPT")" "$(dirname "$TUIC_HOP_SYSTEMD_TEMPLATE")"
    echo old-script >"$TUIC_HOP_APPLY_SCRIPT"
    echo old-template >"$TUIC_HOP_SYSTEMD_TEMPLATE"
    echo 'REAL_PORT="10443"' >"$TUIC_HOP_INSTANCE_DIR/10443.env"
    echo 'REAL_PORT="443"' >"$TUIC_HOP_INSTANCE_DIR/443.env"
    echo 'table inet tuic_hopping_10443' >"$TUIC_HOP_NFT_RULE_DIR/tuic-port-hopping-10443.nft"
}

check_run() {
    local expected=$1 rc=0 runner=$tmp/run
    fault=$2
    shift 2
    case $fault in
    tty) if { : </dev/tty; } 2>/dev/null; then runner=$tmp/tty-run; fi ;;
    cancel | no-tuic) runner=$tmp/tty-run ;;
    esac
    # 末尾哨兵保证安装器和 TUIC 子进程不会消耗管道中的输入。
    { cat "$runner"; echo 'exit 97'; } | bash -s -- "$@" >"$tmp/out" 2>&1 || rc=$?
    if [[ $rc != "$expected" || -e $tmp/sourced || -n $(ls -A "$tmp/scratch") ]]; then
        cat "$tmp/out" >&2
        echo "[FAIL] $fault $* expected=$expected actual=$rc" >&2
        exit 1
    fi
}
contains() {
    grep -Fq -- "$1" "$tmp/out" || { cat "$tmp/out" >&2; echo "[FAIL] missing: $1" >&2; exit 1; }
}
rollback_lines() { grep '^sing-box rollback ' "$tmp/out"; }

host
[[ $(script_identity) == 'v1.35 ExNG51/sing-box' ]]
legacy_tuic
cp -a "$root" "$tmp/before"
local_args=(--install-script "$tmp/installer")
for flag in --plan --dry-run; do
    check_run 0 plan "$flag" "${local_args[@]}"
    contains 'Update Script Plan'
    contains 'TUIC Port-Hopping: present'
    contains 'starttime_ticks=123'
    [[ $(<"$tmp/args") == '--update-script --dry-run' ]]
    diff -r "$tmp/before" "$root"
done
check_run 0 help --help
contains '--skip-tuic-hop'
check_run 1 bad --unknown
check_run 1 bad --install-script https://example.invalid/install.sh
check_run 1 tty "${local_args[@]}"
contains '--yes 或 --dry-run'
echo n >"$root/tty"
check_run 130 cancel "${local_args[@]}"
contains '[WARN] 已取消迁移，系统未做任何修改'
rm "$root/tty"
diff -r "$tmp/before" "$root"

for payload in html syntax marker empty; do
    case $payload in
    html) echo '<html>error</html>' >"$tmp/payload" ;;
    syntax) printf 'touch "%s/ran"\nif\n' "$tmp" >"$tmp/payload" ;;
    marker) printf 'touch "%s/ran"\n' "$tmp" >"$tmp/payload" ;;
    empty) : >"$tmp/payload" ;;
    esac
    check_run 1 "$payload" -y
    contains 'install.sh 内容或语法校验失败'
    [[ ! -e $tmp/ran ]]
done
head -n 4 install.sh >"$tmp/payload"
grep '^is_sh_repo=' install.sh >>"$tmp/payload"
echo '# --update-script' >>"$tmp/payload"
check_run 1 no-ok --yes
contains '缺少唯一的 [OK]'
diff -r "$tmp/before" "$root"
cp "$tmp/installer" "$tmp/payload"
url=https://raw.githubusercontent.com/ExNG51/envi.ruleset/main/vps/sing-box/install.sh
for downloader in curl wget; do
    check_run 0 "$downloader" --plan -p http://localhost:8888 --insecure-download
    if [[ $downloader == curl ]]; then
        grep -Fxq -- "-fsSL --proto =https --tlsv1.2 --proxy http://localhost:8888 --insecure $url" "$tmp/download"
    else
        grep -Fxq -- "http://localhost:8888 -qO- --https-only --no-hsts --no-check-certificate $url" "$tmp/download"
    fi
    [[ $(<"$tmp/args") == '--update-script --dry-run --proxy http://localhost:8888 --insecure-download' ]]
done

host
mv "$is_core_dir/config.json" "$root/saved"
check_run 0 unreadable --plan "${local_args[@]}"
contains '[WARN] 无法读取 core/config'
check_run 1 unreadable --yes "${local_args[@]}"
contains '无法读取 core/config'
[[ ! -d $is_backup_dir ]]
mv "$root/saved" "$is_core_dir/config.json"
echo 0 >"$root/pid"
echo Y >"$root/tty"
check_run 0 no-tuic "${local_args[@]}"
contains 'TUIC Port-Hopping: skipped (not present)'
contains 'inactive/dead pid=0'
contains "v1.35 ExNG51/sing-box → $version ExNG51/envi.ruleset"
tx_sh=$(<"$is_backup_dir/latest")
[[ $(rollback_lines) == "sing-box rollback $tx_sh --yes" && ! -f $root/actions ]]

host
legacy_tuic
check_run 0 both -y --proxy http://localhost:8888 --insecure-download "${local_args[@]}"
[[ $(<"$tmp/args") == '--update-script --yes --proxy http://localhost:8888 --insecure-download' ]]
contains 'TUIC Port-Hopping: refreshed'
[[ $(<"$root/actions") == daemon-reload ]]
diff -r "$tmp/before/etc/tuic-port-hopping" "$root/etc/tuic-port-hopping"
diff -r "$tmp/before/etc/nftables.d" "$TUIC_HOP_NFT_RULE_DIR"
tx_sh=$(sed -n 's/^tx_sh=//p' "$tmp/out")
tx_tuic=$(<"$is_backup_dir/latest")
validate_transaction "$tx_sh" update-sh
validate_transaction "$tx_tuic" tuic-hop-refresh-runtime
[[ $(rollback_lines) == "sing-box rollback $tx_tuic --yes
sing-box rollback $tx_sh --yes" ]]

host openrc
legacy_tuic
check_run 0 openrc --yes "${local_args[@]}"
contains '[WARN] 未找到 systemctl'
contains 'running pid=42 starttime_ticks=123'
[[ ! -e $root/actions ]]
diff -r "$tmp/before/etc/tuic-port-hopping" "$root/etc/tuic-port-hopping"
systemd=false
rm "$proc_dir/42/cmdline"
echo 42 >"$pidfile"
[[ $(service_snapshot) == 'running pid=42 starttime_ticks=123' ]]
rm "$pidfile"
[[ $(service_snapshot) == 'stopped pid=0 starttime_ticks=-' ]]

host
legacy_tuic
check_run 0 skip --skip-tuic-hop --yes "${local_args[@]}"
contains 'TUIC Port-Hopping: skipped (--skip-tuic-hop)'
[[ ! -e $root/actions ]]

host openrc
legacy_tuic
check_run 1 env-before --yes "${local_args[@]}"
contains 'TUIC .env/.nft SHA-256'
[[ ! -e $root/actions ]]

for fault in config env-before pid ticks repo manifest missing exit stale env nft active table tuic-manifest tuic-missing; do
    host
    legacy_tuic
    check_run 1 "$fault" --yes "${local_args[@]}"
    case $fault in
    config) contains 'core/config SHA-256 变化' ;;
    env-before | env | nft | active | table) contains 'TUIC .env/.nft SHA-256、服务或 nft 表状态变化' ;;
    pid | ticks) contains '服务状态、PID 或启动时间变化' ;;
    repo) contains '迁移后脚本仓库校验失败' ;;
    manifest | missing) contains '脚本备份事务校验失败' ;;
    exit) contains 'exit 14' ;;
    stale) contains 'TUIC 未生成新事务' ;;
    tuic-*) contains 'TUIC 备份事务校验失败' ;;
    esac
    if [[ $fault == env ]]; then
        [[ $(rollback_lines | head -1) == "sing-box rollback $(<"$is_backup_dir/latest") --yes" ]]
    fi
    if grep -q '迁移完成' "$tmp/out"; then exit 1; fi
done
echo '[PASS] standalone legacy VPS migration, snapshots and rollback order'
