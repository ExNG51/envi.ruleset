#!/usr/bin/env bash
# 临时迁移入口。可独立下载，不依赖旧管理脚本的初始化逻辑。

usage() {
    cat <<'HELP'
用法: bash migrate-legacy-vps.sh [选项]
仅更新已安装的 sing-box 管理脚本，按需刷新 TUIC Port-Hopping 公共文件。
  --dry-run, --plan       只读预览，无需确认
  -y, --yes               跳过终端确认
  --skip-tuic-hop         保留现有 TUIC 公共文件
  -p, --proxy <addr>      下载及安装器使用的代理
  --insecure-download     仅透传给安装器，下载 install.sh 仍校验 TLS
  --install-script <path> 使用可信本地 install.sh（不接受 URL）
  -h, --help              显示帮助
HELP
}

fail() {
    printf '[ERROR] %s\n' "$*" >&2
    exit 1
}

migration_paths() {
    local prefix=${1:-}
    is_core=sing-box
    is_core_dir=$prefix/etc/$is_core
    is_core_bin=$is_core_dir/bin/$is_core
    is_sh_dir=$is_core_dir/sh
    is_sh_bin=$prefix/usr/local/bin/$is_core
    is_sh_repo=ExNG51/envi.ruleset
    is_backup_dir=$is_core_dir/backups
    proc_dir=$prefix/proc
    pidfile=$prefix/run/sing-box.pid
    TUIC_HOP_BASE_DIR=$prefix/etc/tuic-port-hopping
    TUIC_HOP_INSTANCE_DIR=$TUIC_HOP_BASE_DIR/instances
    TUIC_HOP_NFT_RULE_DIR=$prefix/etc/nftables.d
    TUIC_HOP_APPLY_SCRIPT=$prefix/usr/local/sbin/apply-tuic-port-hopping.sh
    TUIC_HOP_SYSTEMD_TEMPLATE=$prefix/etc/systemd/system/tuic-port-hopping@.service
    TUIC_HOP_NFT_TABLE_PREFIX=tuic_hopping_
}

require_root() {
    [[ $EUID == 0 ]] || fail '执行迁移需要 root 权限，可先使用 --dry-run'
}

confirm_migration() {
    local reply
    if [[ -r /dev/tty ]] && { exec 3</dev/tty; } 2>/dev/null; then
        printf '确认执行上述迁移？[y/N] ' >&2
        IFS= read -r reply <&3 || reply=
        exec 3<&-
        case $reply in
        y | Y) return 0 ;;
        *) printf '[WARN] 已取消迁移，系统未做任何修改\n' >&2; exit 130 ;;
        esac
    fi
    fail '无法打开 /dev/tty，请显式使用 --yes 或 --dry-run'
}

prepare_installer() {
    local url=https://raw.githubusercontent.com/ExNG51/envi.ruleset/main/vps/sing-box/install.sh
    local help download_error='HTTPS 下载 install.sh 失败，请检查 CA 或使用 --install-script <local_path> 指定可信副本'
    local -a options
    [[ $url == https://* ]] || fail '只允许 HTTPS 下载 install.sh'
    if [[ $local_inst ]]; then
        cat <"$local_inst" >"$tmp_inst" || fail '无法读取本地 install.sh'
    elif command -v curl >/dev/null 2>&1; then
        options=(-q -fsSL --proto '=https' --tlsv1.2)
        [[ $proxy ]] && options+=(--proxy "$proxy")
        curl "${options[@]}" "$url" >"$tmp_inst" || fail "$download_error"
    else
        help=$(wget --help 2>&1) || :
        [[ $help != *BusyBox* && $help == *--ca-certificate* && $help == *--https-only* ]] ||
            fail '无法确认 wget 支持 TLS 校验，请安装 curl 或完整版 wget，或使用 --install-script <local_path>'
        options=(-qO- --https-only)
        [[ $help == *--no-hsts* ]] && options+=(--no-hsts)
        [[ $help == *--no-config* ]] && options+=(--no-config)
        (if [[ $proxy ]]; then export https_proxy="$proxy"; fi
            wget "${options[@]}" "$url") >"$tmp_inst" || fail "$download_error"
    fi
    if [[ ! -f $tmp_inst || ! -s $tmp_inst ]] || ! bash -n "$tmp_inst" ||
        ! grep -Fq "is_sh_repo=\${is_sh_owner}/envi.ruleset" "$tmp_inst" ||
        ! grep -Fq -- '--update-script' "$tmp_inst"; then
        fail 'install.sh 内容或语法校验失败'
    fi
}

# 只读赋值，不执行旧 init.sh 中的命令或变量展开。
script_identity() {
    [[ -r $is_sh_dir/sing-box.sh && -r $is_sh_dir/src/init.sh ]] || return 1
    awk '
        BEGIN { core="sing-box" }
        /^[[:space:]]*is_(sh_ver|sh_owner|sh_repo|core)=/ {
            sub(/^[[:space:]]*/, "")
            key=$0; sub(/=.*/, "", key)
            sub(/^[^=]*=/, ""); sub(/[[:space:]]*#.*/, "")
            gsub(/["\047[:space:]]/, "")
            if (key=="is_sh_ver") ver=$0
            if (key=="is_sh_owner") owner=$0
            if (key=="is_sh_repo") repo=$0
            if (key=="is_core") core=$0
        }
        END {
            sub(/\$(\{is_sh_owner\}|is_sh_owner)/, owner, repo)
            sub(/\$(\{is_core\}|is_core)/, core, repo)
            if (!ver || !repo) exit 1
            print ver, repo
        }
    ' "$is_sh_dir/sing-box.sh" "$is_sh_dir/src/init.sh"
}

matches_worker() {
    local arg
    IFS= read -r -d '' arg 2>/dev/null <"$1" && [[ $arg == "$is_core_bin" ]]
}

worker_pid() {
    local path pid
    [[ -d $proc_dir && -r $proc_dir && -x $proc_dir ]] || return 1
    [[ -r $proc_dir/self/stat && -n $(<"$proc_dir/self/stat") ]] || return 1
    for path in "$proc_dir"/[0-9]*/cmdline; do
        if matches_worker "$path"; then
            pid=${path%/*}
            printf '%s\n' "${pid##*/}"
            return
        fi
    done
    if [[ -e $pidfile ]]; then
        pid=$(<"$pidfile") || return 1
        [[ $pid =~ ^[1-9][0-9]*$ ]] && matches_worker "$proc_dir/$pid/cmdline" || return 1
        printf '%s\n' "$pid"
        return
    fi
    printf '0\n'
}

service_snapshot() {
    local props key value active='' sub='' pid='' ticks=-
    if [[ $systemd == true ]]; then
        props=$(systemctl show -p ActiveState -p SubState -p MainPID sing-box.service) || return 1
        while IFS='=' read -r key value; do
            case $key in
            ActiveState) active=$value ;;
            SubState) sub=$value ;;
            MainPID) pid=$value ;;
            esac
        done <<<"$props"
        [[ $active && $sub && $pid =~ ^[0-9]+$ ]] || return 1
        active=$active/$sub
    else
        pid=$(worker_pid) || return 1
        if [[ $pid == 0 ]]; then active=stopped; else active=running; fi
    fi
    if [[ $pid != 0 ]]; then
        [[ -f $proc_dir/$pid/stat && -r $proc_dir/$pid/stat ]] || return 1
        ticks=$(awk '{sub(/^.*\)[[:space:]]*/, ""); print $20}' "$proc_dir/$pid/stat") || return 1
        [[ $ticks =~ ^[0-9]+$ ]] || return 1
    fi
    printf '%s pid=%s starttime_ticks=%s\n' "$active" "$pid" "$ticks"
}

checksums() {
    local file
    (( $# )) || return 0
    for file in "$@"; do
        [[ -f $file && -r $file ]] || return 1
    done
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$@"
    else
        shasum -a 256 "$@"
    fi | LC_ALL=C sort
}

core_snapshot() {
    [[ ! -d $is_core_dir/conf || ( -r $is_core_dir/conf && -x $is_core_dir/conf ) ]] || return 1
    checksums "$is_core_bin" "$is_core_dir/config.json" "$is_core_dir"/conf/*.json
}

tuic_present() {
    local instances=("$TUIC_HOP_INSTANCE_DIR"/*.env "$TUIC_HOP_NFT_RULE_DIR"/tuic-port-hopping-*.nft)
    [[ ${#instances[@]} -gt 0 || -f $TUIC_HOP_APPLY_SCRIPT || -f $TUIC_HOP_SYSTEMD_TEMPLATE ]]
}

tuic_unit_state() {
    local unit=tuic-port-hopping@$1.service state rc=0
    state=$(systemctl is-active "$unit" 2>"$work/err") || rc=$?
    if (( rc != 0 )) && [[ -s $work/err ]]; then
        cat "$work/err" >&2
        return 1
    fi
    case $state in
    active | inactive | failed | activating | deactivating | reloading | maintenance) printf '%s\n' "$state" ;;
    *) printf '无法确认 %s 的状态 (%s)\n' "$unit" "$state" >&2; return 1 ;;
    esac
}

tuic_table_state() {
    local table=$TUIC_HOP_NFT_TABLE_PREFIX$1 error digest
    command -v nft >/dev/null 2>&1 || { printf '缺少 nft，无法核对 %s\n' "$table" >&2; return 1; }
    if LC_ALL=C nft list table inet "$table" >"$work/table" 2>"$work/err"; then
        digest=$(checksums "$work/table") || return 1
        digest=${digest%% *}
        [[ $digest =~ ^[[:xdigit:]]{64}$ ]] || return 1
        printf 'sha256:%s\n' "$digest"
    else
        error=$(<"$work/err")
        error=${error#Error: }
        local missing="^No such file or directory[[:space:]]+list table inet $table([[:space:]]+\\^+)?$"
        [[ $error =~ $missing || $error == "table inet $table does not exist" || $error == "table $table does not exist" ]] ||
            { printf '无法读取 nft 表 %s: %s\n' "$table" "$error" >&2; return 1; }
        printf 'absent\n'
    fi
}

tuic_snapshot() {
    local path port state table
    local files=("$TUIC_HOP_INSTANCE_DIR"/*.env)
    [[ ! -d $TUIC_HOP_INSTANCE_DIR || ( -r $TUIC_HOP_INSTANCE_DIR && -x $TUIC_HOP_INSTANCE_DIR ) ]] || return 1
    if [[ $refresh != true ]]; then
        checksums "${files[@]}"
        return
    fi
    [[ ! -d $TUIC_HOP_NFT_RULE_DIR || ( -r $TUIC_HOP_NFT_RULE_DIR && -x $TUIC_HOP_NFT_RULE_DIR ) ]] || return 1
    files+=("$TUIC_HOP_NFT_RULE_DIR"/tuic-port-hopping-*.nft)
    checksums "${files[@]}" || return 1
    # 同一端口的实例和规则只查询一次，也覆盖仅留下规则文件的端口。
    for path in "${files[@]}"; do
        port=${path##*/}
        port=${port#tuic-port-hopping-}
        port=${port%.*}
        if [[ $port =~ ^[0-9]+$ ]]; then printf '%s\n' "$port"; fi
    done | LC_ALL=C sort -u | while read -r port; do
        state=$(tuic_unit_state "$port") || return 1
        table=$(tuic_table_state "$port") || return 1
        printf 'port=%s state=%s table=%s\n' "$port" "$state" "$table"
    done
}

baseline() {
    "$1" && return 0
    if [[ $dry_run == true ]]; then
        printf '[WARN] 无法读取 %s，预览信息不完整，请检查权限和依赖\n' "$2" >&2
    else
        fail "无法读取 $2，终止迁移"
    fi
}

verify_snapshots() {
    local current problem
    if ! current=$(service_snapshot) || [[ $current != "$service_before" ]]; then
        problem="sing-box 服务状态、PID 或启动时间变化: $service_before → $current"
    elif ! current=$(core_snapshot) || [[ $current != "$core_before" ]]; then
        problem='core/config SHA-256 变化或读取失败'
    elif ! current=$(tuic_snapshot) || [[ $current != "$tuic_before" ]]; then
        problem='TUIC .env/.nft SHA-256、服务或 nft 表状态变化或读取失败'
    else
        return 0
    fi
    printf '[ERROR] %s。请人工核对，回滚仅覆盖事务内的文件。\n' "$problem" >&2
    exit 1
}

valid_tx_id() {
    [[ $1 =~ ^[A-Za-z0-9._-]+$ && $1 != -* && $1 != . && $1 != *..* ]]
}

validate_transaction() (
    local dir=$is_backup_dir/$1 manifest=$is_backup_dir/$1/manifest.json
    local -a expected
    valid_tx_id "$1" && [[ ! -L $dir ]] || return 1
    case $2 in
    update-sh) expected=("$is_sh_dir" "$is_sh_bin" "${is_sh_bin/$is_core/sb}") ;;
    tuic-hop-refresh-runtime) expected=("$TUIC_HOP_APPLY_SCRIPT" "$TUIC_HOP_SYSTEMD_TEMPLATE") ;;
    *) return 1 ;;
    esac
    # shellcheck source=/dev/null
    . "$is_sh_dir/src/backup.sh" || return 1
    rollback_validate_manifest "$manifest" &&
        rollback_preflight_backup_files "$dir" "$manifest" &&
        jq -e --arg op "$2" '.operation == $op and
            ([.files[].path] | sort) == ($ARGS.positional | sort)' \
            --args "${expected[@]}" <"$manifest" >/dev/null
)

update_script() {
    local output line ver repo rc=0
    output=$(bash "$tmp_inst" --update-script --yes "${forward[@]}" </dev/null 2>&1) || rc=$?
    printf '%s\n' "$output"
    line=$(awk '/^\[OK\] update-script completed /' <<<"$output")
    if [[ ! $line ]]; then
        # 安装器写入失败时会报告正在自动恢复的事务目录。
        tx_sh=$(awk -v prefix="正在恢复 $is_backup_dir/" 'index($0,prefix) {
            print substr($0,index($0,prefix)+length(prefix)); exit
        }' <<<"$output")
        fail "缺少唯一的 [OK] update-script completed 事务记录 (exit $rc)"
    fi
    tx_sh=${line#* tx_id=}
    tx_sh=${tx_sh%% *}
    [[ $line != *$'\n'* ]] || fail '重复的 [OK] update-script completed 事务记录'
    (( rc == 0 )) || fail "install.sh 执行失败 (exit $rc)"
    ver=${line#* ver=}
    ver=${ver%% *}
    repo=${line#* repo=}
    repo=${repo%% *}
    valid_tx_id "$tx_sh" && [[ $line == "[OK] update-script completed ver=$ver repo=$repo tx_id=$tx_sh path=$is_backup_dir/$tx_sh" ]] ||
        fail '脚本事务 ID 或备份路径不符'
    new_identity=$(script_identity) && [[ $repo == "$is_sh_repo" && $new_identity == "$ver $repo" ]] ||
        fail '迁移后脚本版本或仓库与安装回执不符'
    validate_transaction "$tx_sh" update-sh || fail "脚本备份事务校验失败: $tx_sh"
    verified_sh=true
}

run_tuic_refresh() (
    # 继承 migration_paths 已固定的路径，只加载刷新所需的两个新版模块。
    # backup.sh 写入 manifest 时使用该版本。
    # shellcheck disable=SC2034
    is_sh_ver=${new_identity%% *}
    unset IS_BACKUP_ACTIVE IS_LAST_BACKUP_TXN_DIR BACKUP_TRANSACTION_DIR
    # shellcheck source=/dev/null
    . "$is_sh_dir/src/backup.sh" || return 1
    # shellcheck source=/dev/null
    . "$is_sh_dir/src/tuic_port_hopping.sh" || return 1
    # 模块复用活动事务。提前保留 ID，避免失败时自动回滚的新事务覆盖它。
    init_backup_transaction tuic-hop-refresh-runtime || return 1
    local started=$IS_BACKUP_TXN_ID
    if ! tuic_hop_refresh_runtime >&2 || [[ $IS_LAST_BACKUP_TXN_DIR != "$is_backup_dir/$started" ]]; then
        printf 'MIGRATE_TUIC_TX_ID=%s\n' "$started"
        return 1
    fi
    printf 'MIGRATE_TUIC_TX_ID=%s\n' "$(basename "$IS_LAST_BACKUP_TXN_DIR")"
)

refresh_tuic() {
    local receipt rc=0
    receipt=$(run_tuic_refresh </dev/null) || rc=$?
    [[ $receipt == MIGRATE_TUIC_TX_ID=* ]] || fail 'TUIC refresh-runtime 未返回事务 ID'
    tx_tuic=${receipt#MIGRATE_TUIC_TX_ID=}
    (( rc == 0 )) || fail 'TUIC refresh-runtime 执行失败，请核对自动恢复结果'
    valid_tx_id "$tx_tuic" && [[ $tx_tuic != "$tx_sh" ]] || fail 'TUIC 未生成新事务'
    validate_transaction "$tx_tuic" tuic-hop-refresh-runtime ||
        fail "TUIC 备份事务校验失败: $tx_tuic"
    verified_tuic=true
    tuic_status='refreshed (.env/.nft, service states and nft rules unchanged)'
}

recovery_step() {
    local id=$1 verified=$2
    if ! valid_tx_id "$id"; then
        printf '事务 ID 无效，请人工检查 %s\n' "$is_backup_dir"
    elif [[ $verified == true ]]; then
        printf 'sing-box rollback %s --yes\n' "$id"
    else
        printf '[WARN] 事务 %s 未通过校验，使用 --yes 前须先检查 %s/%s/manifest.json 和备份文件。\n' \
            "$id" "$is_backup_dir" "$id"
    fi
}

rollback_instructions() {
    printf '如需回滚，请依次执行:\n'
    [[ $tx_tuic ]] && recovery_step "$tx_tuic" "$verified_tuic"
    recovery_step "$tx_sh" "$verified_sh"
}

finish_migration() {
    if (( $1 != 0 )) && [[ $tx_sh || $tx_tuic ]]; then
        rollback_instructions >&2
    fi
    rm -rf -- "$work"
}

main() (
    set -o pipefail
    shopt -s nullglob
    local dry_run=false yes=false skip=false proxy='' local_inst=''
    local systemd=false refresh=false tuic_status dep work tmp_inst
    local old_identity new_identity service_before core_before tuic_before
    local tx_sh='' tx_tuic='' verified_sh=false verified_tuic=false
    local forward=()
    migration_paths
    while (( $# )); do
        case $1 in
        --dry-run | --plan) dry_run=true ;;
        -y | --yes) yes=true ;;
        --skip-tuic-hop) skip=true ;;
        -p | --proxy)
            [[ ${2:-} && $2 != -* ]] || fail "$1 需要代理地址"
            proxy=$2
            forward+=(--proxy "$proxy")
            shift ;;
        --insecure-download) forward+=(--insecure-download) ;;
        --install-script)
            [[ ${2:-} && $2 != *://* && -f $2 && -r $2 ]] || fail '--install-script 只接受可读的本地文件'
            local_inst=$2
            shift ;;
        -h | --help) usage; exit 0 ;;
        *) fail "未知参数: $1" ;;
        esac
        shift
    done
    if [[ $dry_run != true ]]; then
        require_root
        [[ -d $is_sh_dir ]] || fail "未检测到安装目录 $is_sh_dir"
        for dep in wget tar jq; do
            command -v "$dep" >/dev/null 2>&1 || fail "缺少依赖: $dep"
        done
        command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 ||
            fail '需要 sha256sum 或 shasum'
    fi
    if command -v systemctl >/dev/null 2>&1 && [[ -d ${MIGRATE_SYSTEMD_RUN_DIR:-/run/systemd/system} ]]; then
        systemd=true
    fi
    if ! tuic_present; then
        tuic_status='skipped (not present)'
    elif [[ $skip == true ]]; then
        tuic_status='skipped (--skip-tuic-hop)'
    elif [[ $systemd != true ]]; then
        tuic_status='skipped (no running systemd)'
        printf '[WARN] 未检测到运行中的 systemd，跳过 TUIC 公共文件刷新，仍校验 .env\n' >&2
    else
        refresh=true
        tuic_status='present → refresh-runtime'
    fi
    work=$(mktemp -d) || fail '无法创建临时目录'
    trap 'finish_migration "$?"' EXIT
    tmp_inst=$work/install.sh
    old_identity=$(baseline script_identity '脚本版本与仓库') || exit 1
    service_before=$(baseline service_snapshot 'sing-box 服务状态') || exit 1
    core_before=$(baseline core_snapshot 'core/config SHA-256') || exit 1
    tuic_before=$(baseline tuic_snapshot 'TUIC 快照') || exit 1
    printf '当前脚本: %s → ExNG51/envi.ruleset\n服务: %s\n' "${old_identity:-unknown}" "${service_before:-unknown}"
    printf '计划: install.sh --update-script，校验备份，核对服务、core、配置和 TUIC 实例是否保持不变\n'
    printf 'TUIC Port-Hopping: %s\n' "$tuic_status"
    if [[ $dry_run != true && $yes != true ]]; then confirm_migration; fi
    prepare_installer
    if [[ $dry_run == true ]]; then
        bash "$tmp_inst" --update-script --dry-run "${forward[@]}" </dev/null
        exit $?
    fi

    update_script
    verify_snapshots
    if [[ $refresh == true ]]; then
        refresh_tuic
        verify_snapshots
    fi
    printf '[OK] 迁移完成 ver/repo: %s → %s\n' "$old_identity" "$new_identity"
    printf 'Service: unchanged (%s)\nCore/config SHA-256: unchanged\n' "$service_before"
    printf 'TUIC Port-Hopping: %s\ntx_sh=%s\n' "$tuic_status" "$tx_sh"
    [[ $tx_tuic ]] && printf 'tx_tuic=%s\n' "$tx_tuic"
    rollback_instructions
)

if [[ "${IS_MIGRATE_LIB_ONLY:-false}" != true ]]; then
    main "$@"
fi
# END migrate-legacy-vps.sh
