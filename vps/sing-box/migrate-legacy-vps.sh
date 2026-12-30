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
  --insecure-download     关闭下载时的 TLS 证书校验（有风险）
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
    is_core_dir=$prefix/etc/sing-box
    is_core_bin=$is_core_dir/bin/sing-box
    is_sh_dir=$is_core_dir/sh
    is_sh_bin=$prefix/usr/local/bin/sing-box
    is_backup_dir=$is_core_dir/backups
    proc_dir=$prefix/proc
    pidfile=$prefix/run/sing-box.pid
    TUIC_HOP_INSTANCE_DIR=$prefix/etc/tuic-port-hopping/instances
    TUIC_HOP_NFT_RULE_DIR=$prefix/etc/nftables.d
    TUIC_HOP_APPLY_SCRIPT=$prefix/usr/local/sbin/apply-tuic-port-hopping.sh
    TUIC_HOP_SYSTEMD_TEMPLATE=$prefix/etc/systemd/system/tuic-port-hopping@.service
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
    local -a options
    if [[ $local_inst ]]; then
        cat <"$local_inst" >"$tmp_inst" || fail '无法读取本地 install.sh'
    elif command -v curl >/dev/null 2>&1; then
        options=(-fsSL --proto '=https' --tlsv1.2)
        [[ $proxy ]] && options+=(--proxy "$proxy")
        [[ $insecure == true ]] && options+=(--insecure)
        curl "${options[@]}" "$url" >"$tmp_inst" || fail 'curl 下载 install.sh 失败'
    else
        # 避免 wget 在预览时改写用户的 HSTS 缓存。
        options=(-qO- --https-only --no-hsts)
        [[ $insecure == true ]] && options+=(--no-check-certificate)
        (if [[ $proxy ]]; then export https_proxy="$proxy"; fi
            wget "${options[@]}" "$url") >"$tmp_inst" || fail 'wget 下载 install.sh 失败'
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

worker_pid() {
    local path arg pid
    for path in "$proc_dir"/[0-9]*/cmdline; do
        IFS= read -r -d '' arg 2>/dev/null <"$path" || continue
        if [[ $arg == "$is_core_bin" ]]; then
            pid=${path%/*}
            printf '%s\n' "${pid##*/}"
            return
        fi
    done
    if [[ -r $pidfile ]]; then
        pid=$(<"$pidfile")
        if [[ $pid =~ ^[1-9][0-9]*$ && -d $proc_dir/$pid ]]; then
            printf '%s\n' "$pid"
            return
        fi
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
    if [[ $pid != 0 && -e $proc_dir/$pid/stat ]]; then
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
    local instances=("$TUIC_HOP_INSTANCE_DIR"/*.env)
    [[ ${#instances[@]} -gt 0 || -f $TUIC_HOP_APPLY_SCRIPT || -f $TUIC_HOP_SYSTEMD_TEMPLATE ]]
}

tuic_snapshot() {
    local path port state table error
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
        state=$(systemctl is-active "tuic-port-hopping@$port.service") || [[ $state ]] || return 1
        table=unavailable
        if command -v nft >/dev/null 2>&1; then
            if error=$(LC_ALL=C nft list table inet "tuic_hopping_$port" 2>&1 >/dev/null); then
                table=present
            elif [[ ! $error || $error == *'No such file or directory'* ]]; then
                table=absent
            else
                printf '%s\n' "$error" >&2
                return 1
            fi
        fi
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
    rollback_instructions >&2
    exit 1
}

validate_transaction() (
    local id=$1 dir=$is_backup_dir/$1 manifest=$is_backup_dir/$1/manifest.json
    [[ $id =~ ^[A-Za-z0-9._-]+$ && $id != -* && $id != . && $id != *..* && ! -L $dir ]] || return 1
    # 只在更新成功并核对仓库后，隔离加载新版备份校验函数。
    # shellcheck source=/dev/null
    . "$is_sh_dir/src/backup.sh" || return 1
    rollback_validate_manifest "$manifest" &&
        rollback_preflight_backup_files "$dir" "$manifest" &&
        jq -e --arg op "$2" '.operation == $op and (.files | length > 0)' "$manifest" >/dev/null
)

update_script() {
    local output line rc=0
    output=$(bash "$tmp_inst" --update-script --yes "${forward[@]}" </dev/null 2>&1) || rc=$?
    printf '%s\n' "$output"
    (( rc == 0 )) || fail "install.sh 执行失败 (exit $rc)"
    line=$(awk '/^\[OK\] update-script completed / {print; count++}
        END { if (count != 1) exit 1 }' <<<"$output") ||
        fail '缺少唯一的 [OK] update-script completed 事务记录'
    tx_sh=${line#* tx_id=}
    tx_sh=${tx_sh%% *}
    [[ $tx_sh && $line == *" tx_id=$tx_sh path=$is_backup_dir/$tx_sh" ]] ||
        fail '脚本事务 ID 或备份路径不符'
    new_identity=$(script_identity) && [[ ${new_identity#* } == ExNG51/envi.ruleset ]] ||
        fail '迁移后脚本仓库校验失败'
    validate_transaction "$tx_sh" update-sh || fail "脚本备份事务校验失败: $tx_sh"
}

refresh_tuic() {
    [[ $(<"$is_backup_dir/latest") == "$tx_sh" ]] || fail '刷新前 latest 与脚本事务不符'
    "$is_sh_bin" tuic hop refresh-runtime </dev/null || fail 'TUIC refresh-runtime 执行失败'
    tx_tuic=$(<"$is_backup_dir/latest")
    [[ $tx_tuic && $tx_tuic != "$tx_sh" ]] || fail 'TUIC 未生成新事务'
    validate_transaction "$tx_tuic" tuic-hop-refresh-runtime ||
        fail "TUIC 备份事务校验失败: $tx_tuic"
    tuic_status='refreshed (.env/.nft and service states unchanged)'
    if command -v nft >/dev/null 2>&1; then
        tuic_status+=' (nft tables unchanged)'
    else
        tuic_status+=' (nft unavailable)'
    fi
}

rollback_instructions() {
    printf '如需回滚，请依次执行:\n'
    [[ $tx_tuic ]] && printf 'sing-box rollback %s --yes\n' "$tx_tuic"
    printf 'sing-box rollback %s --yes\n' "$tx_sh"
}

main() (
    set -o pipefail
    shopt -s nullglob
    local dry_run=false yes=false skip=false proxy='' insecure=false local_inst=''
    local systemd=false refresh=false tuic_status dep tmp_inst
    local old_identity new_identity service_before core_before tuic_before tx_sh tx_tuic=''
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
        --insecure-download) insecure=true; forward+=(--insecure-download) ;;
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
    [[ $insecure == true ]] && printf '[WARN] 已禁用下载时的 TLS 证书校验\n' >&2
    command -v systemctl >/dev/null 2>&1 && systemd=true
    if ! tuic_present; then
        tuic_status='skipped (not present)'
    elif [[ $skip == true ]]; then
        tuic_status='skipped (--skip-tuic-hop)'
    elif [[ $systemd != true ]]; then
        tuic_status='skipped (no systemctl)'
        printf '[WARN] 未找到 systemctl，跳过 TUIC 公共文件刷新，仍校验 .env\n' >&2
    else
        refresh=true
        tuic_status='present → sing-box tuic hop refresh-runtime'
    fi
    old_identity=$(baseline script_identity '脚本版本与仓库') || exit 1
    service_before=$(baseline service_snapshot 'sing-box 服务状态') || exit 1
    core_before=$(baseline core_snapshot 'core/config SHA-256') || exit 1
    tuic_before=$(baseline tuic_snapshot 'TUIC 快照') || exit 1
    printf '当前脚本: %s → ExNG51/envi.ruleset\n服务: %s\n' "${old_identity:-unknown}" "${service_before:-unknown}"
    printf '计划: install.sh --update-script，校验备份，核对服务、core、配置和 TUIC 实例是否保持不变\n'
    printf 'TUIC Port-Hopping: %s\n' "$tuic_status"
    if [[ $dry_run != true && $yes != true ]]; then confirm_migration; fi
    tmp_inst=$(mktemp) || fail '无法创建安装器临时文件'
    trap 'rm -f -- "$tmp_inst"' EXIT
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
