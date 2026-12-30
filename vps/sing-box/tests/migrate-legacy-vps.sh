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
        [[ $2 == curl && ( $fault == wget* || $fault == busybox ) ]] && return 1
        [[ $2 == nft && $fault == no-nft ]] && return 1
    fi
    builtin command "$@"
}
main "$@"; exit $?
RUN
sed "s|/dev/tty|\"\$root/tty\"|g" "$tmp/run" >"$tmp/tty-run"

damage_backup() {
    local txn=$1 manifest=$1/manifest.json
    case $2 in
    manifest) echo invalid >"$manifest" ;;
    missing) mv "$txn/$(jq -r '.files[0].backup_path' "$manifest")" "$txn/gone" ;;
    paths) jq 'del(.files[-1])' "$manifest" >"$txn/partial" && mv "$txn/partial" "$manifest" ;;
    esac
}

# 复用真实安装事务，允许单独篡改成功回执以验证交叉核对。
sed '/^if .*IS_INSTALL_LIB_ONLY/,$d
/^    printf .*update-script completed/i\
    if [[ $fault == receipt-ver ]]; then is_sh_ver=v0.0; fi\
    if [[ $fault == receipt-repo ]]; then is_sh_repo=wrong/repo; fi
' install.sh >"$tmp/installer"
declare -f damage_backup >>"$tmp/installer"
cat >>"$tmp/installer" <<'INSTALL'
. "$tmp/paths"
ensure_root_for_execution() { :; }
cd "$tmp/source" || exit 10
local_install=1
[[ $1 == --update-script && ( $2 == --yes || $2 == --dry-run ) ]] || exit 11
if read -r ignored; then exit 12; fi
echo "$*" >"$tmp/args"
main "$@" || exit 13
echo "$IS_LAST_BACKUP_TXN_DIR" >"$root/script-txn"
damage_backup "$IS_LAST_BACKUP_TXN_DIR" "$fault"
case $fault in
    config) echo changed >>"$is_core_dir/config.json" ;;
    env-before) echo changed >>"$TUIC_HOP_INSTANCE_DIR/10443.env" ;;
    pid) cp -R "$proc_dir/42" "$proc_dir/43"; echo 43 >"$root/pid" ;;
    ticks) sed 's/ 123$/ 456/' "$proc_dir/42/stat" >"$proc_dir/42/stat.new"; mv "$proc_dir/42/stat.new" "$proc_dir/42/stat" ;;
    repo) echo 'is_sh_repo=wrong/repo' >>"$is_sh_dir/src/init.sh" ;;
    both) echo unrelated-before >"$is_backup_dir/latest" ;;
    duplicate) echo '[OK] update-script completed duplicate' ;;
    exit) exit 14 ;;
esac
INSTALL

# 如果误用命令入口或直接加载 init.sh，模拟旧 Caddy 和缺失 TLS 文件的副作用。
sed -n '1p; /^is_sh_ver=/p' sing-box.sh >"$tmp/source/sing-box.sh"
echo ". \"\$root/etc/sing-box/sh/src/init.sh\"" >>"$tmp/source/sing-box.sh"
sed -n '/^is_sh_owner=/p; /^is_sh_repo=/p' src/init.sh >"$tmp/source/src/init.sh"
cat >>"$tmp/source/src/init.sh" <<'INIT'
touch "$tmp/sourced" "$root/etc/sing-box/bin"/tls.{cer,key}
if [[ -f $root/lib/systemd/system/caddy.service ]]; then
    echo 'restart caddy' >>"$root/actions"
fi
exit 15
INIT

# 真实模块在事务提交后才打印结果，在此模拟并发事务和故障。
declare -f damage_backup >>"$tmp/source/src/tuic_port_hopping.sh"
cat >>"$tmp/source/src/tuic_port_hopping.sh" <<'TUIC'
tuic_hop_print() {
    if read -r ignored; then return 16; fi
    echo "$IS_LAST_BACKUP_TXN_DIR" >"$root/tuic-txn"
    damage_backup "$IS_LAST_BACKUP_TXN_DIR" "${fault#tuic-}"
    case $fault in
    both)
        cp -R "$IS_LAST_BACKUP_TXN_DIR" "$is_backup_dir/concurrent"
        echo concurrent >"$is_backup_dir/latest" ;;
    env) echo changed >>"$TUIC_HOP_INSTANCE_DIR/10443.env" ;;
    nft) echo changed >>"$TUIC_HOP_NFT_RULE_DIR/tuic-port-hopping-10443.nft" ;;
    table | rules | active) touch "$root/$fault" ;;
    esac
    echo "$*"
}
TUIC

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
    case $fault in
    unknown) echo unknown; exit 3 ;;
    empty-unit) exit 3 ;;
    unit-error) echo inactive; echo 'Failed to connect to bus' >&2; exit 1 ;;
    esac
    if [[ -f $root/active ]]; then echo inactive; exit 3; fi
    echo active ;;
'is-active tuic-port-hopping@443.service') echo inactive; exit 3 ;;
daemon-reload) echo "$*" >>"$root/actions"; [[ $fault != reload ]] ;;
*) exit 20 ;;
esac
MOCK
cat >"$tmp/mock/nft" <<'MOCK'
#!/usr/bin/env bash
case $fault in
nft-empty) exit 1 ;;
nft-denied) echo 'Operation not permitted' >&2; exit 1 ;;
nft-cache) echo 'netlink: Error: cache initialization failed: No such file or directory' >&2; exit 1 ;;
nft-mixed) printf 'Error: No such file or directory\n%s\nOperation not permitted\n' "$*" >&2; exit 1 ;;
nft-other) echo 'table inet tuic_hopping_4430 does not exist' >&2; exit 1 ;;
esac
if [[ $* == 'list table inet tuic_hopping_443' ]]; then
    printf 'Error: No such file or directory\n%s\n                ^^^^^^^^^^^^^^^^\n' "$*" >&2
    exit 1
fi
[[ $* == 'list table inet tuic_hopping_10443' ]] || exit 21
if [[ $fault == residual || -f $root/table ]]; then echo 'table inet tuic_hopping_10443 does not exist' >&2; exit 1; fi
if [[ -f $root/rules ]]; then port=9999; else port=10443; fi
echo "table inet tuic_hopping_10443 { chain prerouting { udp dport 52100-52500 redirect to :$port } }"
MOCK
cat >"$tmp/mock/curl" <<'MOCK'
#!/usr/bin/env bash
echo "$*" >"$tmp/download"
[[ $fault != curl-ca ]] || exit 60
cat "$tmp/payload"
MOCK
cat >"$tmp/mock/wget" <<'MOCK'
#!/usr/bin/env bash
if [[ $1 == --help ]]; then
    case $fault in
    busybox) echo 'BusyBox wget -q -O FILE' >&2; exit 1 ;;
    wget-busybox) echo 'BusyBox wget --https-only --ca-certificate=FILE' ;;
    wget-no-ca) echo '--https-only' ;;
    wget-no-https) echo '--ca-certificate=FILE' ;;
    *) echo '--ca-certificate=FILE --https-only --no-hsts' ;;
    esac
    exit 0
fi
echo "$https_proxy $*" >"$tmp/download"
[[ $fault != wget-ca ]] || exit 5
cat "$tmp/payload"
MOCK
chmod +x "$tmp/mock/"*

host() {
    root=$(mktemp -d "$tmp/host.XXXXXX")
    migration_paths "$root"
    export init=${1:-systemd}
    export MIGRATE_SYSTEMD_RUN_DIR=$root/run/systemd/system
    if [[ $init == systemd ]]; then mkdir -p "$MIGRATE_SYSTEMD_RUN_DIR"; fi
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
    mkdir "$proc_dir/self"
    cp "$proc_dir/42/stat" "$proc_dir/self/stat"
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
    local expected_rc=$1 rc=0 runner=$tmp/run
    fault=$2
    shift 2
    case $fault in
    tty) if { : </dev/tty; } 2>/dev/null; then runner=$tmp/tty-run; fi ;;
    cancel | no-tuic) runner=$tmp/tty-run ;;
    esac
    # 末尾哨兵保证安装器和 TUIC 子进程不会消耗管道中的输入。
    { cat "$runner"; echo 'exit 97'; } | bash -s -- "$@" >"$tmp/out" 2>&1 || rc=$?
    if [[ $rc != "$expected_rc" || -e $tmp/sourced || -n $(ls -A "$tmp/scratch") ]]; then
        cat "$tmp/out" >&2
        echo "[FAIL] $fault $* expected=$expected_rc actual=$rc" >&2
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
    case $downloader in
    curl) grep -Fxq -- "-q -fsSL --proto =https --tlsv1.2 --proxy http://localhost:8888 $url" "$tmp/download" ;;
    wget) grep -Fxq -- "http://localhost:8888 -qO- --https-only --no-hsts $url" "$tmp/download" ;;
    esac
    [[ $(<"$tmp/args") == '--update-script --dry-run --proxy http://localhost:8888 --insecure-download' ]]
done
rm "$tmp/download"
for fault in busybox wget-busybox wget-no-ca wget-no-https; do
    check_run 1 "$fault" --plan --insecure-download
    contains '请安装 curl 或完整版 wget，或使用 --install-script <local_path>'
    [[ ! -e $tmp/download ]]
done
for fault in curl-ca wget-ca; do
    check_run 1 "$fault" --yes --insecure-download
    contains '--install-script <local_path>'
done

for fault in unknown empty-unit unit-error no-nft nft-empty nft-denied nft-cache nft-mixed nft-other; do
    check_run 1 "$fault" --yes "${local_args[@]}"
    contains '无法读取 TUIC 快照'
    [[ ! -d $is_backup_dir ]]
done
mv "$proc_dir/42/stat" "$root/valid-stat"
check_run 1 missing-stat --yes "${local_args[@]}"
contains '无法读取 sing-box 服务状态'
sed 's/ 123$/ invalid/' "$root/valid-stat" >"$proc_dir/42/stat"
check_run 1 bad-stat --yes "${local_args[@]}"
contains '无法读取 sing-box 服务状态'
[[ ! -d $is_backup_dir ]]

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
rm "$is_core_dir"/bin/tls.{cer,key}
mkdir -p "$root/lib/systemd/system"
echo 'legacy caddy' >"$root/lib/systemd/system/caddy.service"
check_run 0 both -y --proxy http://localhost:8888 --insecure-download "${local_args[@]}"
[[ $(<"$tmp/args") == '--update-script --yes --proxy http://localhost:8888 --insecure-download' ]]
contains 'TUIC Port-Hopping: refreshed'
[[ $(<"$root/actions") == daemon-reload ]]
[[ ! -e $is_core_dir/bin/tls.cer && ! -e $is_core_dir/bin/tls.key ]]
[[ $(<"$root/lib/systemd/system/caddy.service") == 'legacy caddy' ]]
diff -r "$tmp/before/etc/tuic-port-hopping" "$root/etc/tuic-port-hopping"
diff -r "$tmp/before/etc/nftables.d" "$TUIC_HOP_NFT_RULE_DIR"
tx_sh=$(sed -n 's/^tx_sh=//p' "$tmp/out")
tx_tuic=$(basename "$(<"$root/tuic-txn")")
[[ $(<"$is_backup_dir/latest") == concurrent && $tx_tuic != concurrent ]]
contains "tx_tuic=$tx_tuic"
validate_transaction "$tx_sh" update-sh
validate_transaction "$tx_tuic" tuic-hop-refresh-runtime
[[ $(rollback_lines) == "sing-box rollback $tx_tuic --yes
sing-box rollback $tx_sh --yes" ]]

host
mkdir "$TUIC_HOP_NFT_RULE_DIR"
echo old-rule >"$TUIC_HOP_NFT_RULE_DIR/tuic-port-hopping-10443.nft"
check_run 0 residual --yes "${local_args[@]}"
contains 'TUIC Port-Hopping: refreshed'
[[ $(<"$root/actions") == daemon-reload ]]

host openrc
legacy_tuic
check_run 0 openrc --yes "${local_args[@]}"
contains '[WARN] 未检测到运行中的 systemd'
contains 'running pid=42 starttime_ticks=123'
[[ ! -e $root/actions ]]
diff -r "$tmp/before/etc/tuic-port-hopping" "$root/etc/tuic-port-hopping"
systemd=false
printf '/unrelated\0' >"$proc_dir/42/cmdline"
echo 42 >"$pidfile"
if service_snapshot; then exit 1; fi
rm "$proc_dir/42/cmdline"
if service_snapshot; then exit 1; fi
rm "$pidfile"
[[ $(service_snapshot) == 'stopped pid=0 starttime_ticks=-' ]]
mv "$proc_dir" "$root/hidden-proc"
if service_snapshot; then exit 1; fi
mkdir "$proc_dir"
if service_snapshot; then exit 1; fi
mkdir "$proc_dir/self"
: >"$proc_dir/self/stat"
if service_snapshot; then exit 1; fi

host systemctl-only
legacy_tuic
[[ -x $tmp/mock/systemctl && ! -d $MIGRATE_SYSTEMD_RUN_DIR ]]
check_run 0 systemctl-only --yes "${local_args[@]}"
contains 'skipped (no running systemd)'
[[ ! -e $root/actions ]]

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

for fault in config env-before pid ticks repo receipt-ver receipt-repo manifest missing paths exit duplicate \
    reload env nft active table rules tuic-manifest tuic-missing tuic-paths; do
    host
    legacy_tuic
    check_run 1 "$fault" --yes "${local_args[@]}"
    case $fault in
    config) contains 'core/config SHA-256 变化' ;;
    env-before | env | nft | active | table | rules) contains 'TUIC .env/.nft SHA-256、服务或 nft 表状态变化' ;;
    pid | ticks) contains '服务状态、PID 或启动时间变化' ;;
    repo | receipt-*) contains '迁移后脚本版本或仓库与安装回执不符' ;;
    manifest | missing | paths) contains '脚本备份事务校验失败' ;;
    exit) contains 'exit 14' ;;
    duplicate) contains '重复的 [OK]' ;;
    reload) contains 'TUIC refresh-runtime 执行失败' ;;
    tuic-*) contains 'TUIC 备份事务校验失败' ;;
    esac
    contains '如需回滚'
    tx_sh=$(basename "$(<"$root/script-txn")")
    case $fault in
    manifest | missing | paths | exit | duplicate | repo | receipt-*)
        contains "$is_backup_dir/$tx_sh/manifest.json"
        if rollback_lines; then exit 1; fi ;;
    tuic-* | reload)
        txn_dirs=("$is_backup_dir"/*_tuic-hop-refresh-runtime)
        contains "${txn_dirs[0]}/manifest.json"
        [[ $(rollback_lines) == "sing-box rollback $tx_sh --yes" ]]
        [[ $(tail -2 "$tmp/out" | head -1) == *"${txn_dirs[0]}/manifest.json"* ]] ;;
    env | nft | active | table | rules)
        tx_tuic=$(basename "$(<"$root/tuic-txn")")
        [[ $(rollback_lines) == "sing-box rollback $tx_tuic --yes
sing-box rollback $tx_sh --yes" ]] ;;
    *) [[ $(rollback_lines) == "sing-box rollback $tx_sh --yes" ]] ;;
    esac
    if grep -q '迁移完成' "$tmp/out"; then exit 1; fi
done
echo '[PASS] standalone legacy VPS migration, snapshots and rollback order'
