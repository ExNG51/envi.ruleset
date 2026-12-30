#!/usr/bin/env bash
# ==============================================================================
# macOS TCP SYN 指纹对齐管理脚本（eBPF tc egress）
# ------------------------------------------------------------------------------
# 作用：
#   - 通过纯内核态 eBPF (tc egress) 将 Linux VPS 主动发起的公网双栈（IPv4/IPv6）
#     TCP SYN 首包重写为 macOS (XNU) 指纹，消除代理场景下 TCP 与 UA 不一致。
#   - 自动配置前置 sysctl（保留既有 tcp_rmem 最小/默认值，仅将上限收敛为 WScale=6，
#     关闭出站 ECN 与出站 TFO）并收敛 /etc/sysctl.conf 覆盖冲突。
#   - 零常驻用户态进程、零编译依赖（内置 SHA256 校验的预编译 eBPF 字节码），
#     自动探测全部 IPv4/IPv6 默认出口网卡，支持上线双栈门禁与完整状态回滚。
#
# 使用：
#   chmod +x tcp-fp-macos-manager.sh
#   sudo ./tcp-fp-macos-manager.sh
#   sudo ./tcp-fp-macos-manager.sh install --yes
#
# 本管理脚本自身保留所有权利（All Rights Reserved）。
# 内嵌的预编译字节码 tcp_fp_macos.o 遵循 GNU GPL v2.0。
# 本仓库 vps/ebpf/ 目录提供完整源码 tcp_fp_macos.c、可复现构建脚本 build.sh
# 及许可证全文 LICENSE。
# ==============================================================================

set -u

SCRIPT_VERSION="2026.12.07-r4"
SCRIPT_DISPLAY_NAME="macOS TCP SYN 指纹对齐管理脚本"

INSTALL_LIB_DIR="${INSTALL_LIB_DIR:-/usr/local/lib/tcp-fp-macos}"
INSTALLED_OBJ_PATH="${INSTALLED_OBJ_PATH:-${INSTALL_LIB_DIR}/tcp_fp_macos.o}"
CTL_SCRIPT_PATH="${CTL_SCRIPT_PATH:-/usr/local/sbin/tcp-fp-macos-ctl.sh}"
SYSTEMD_SERVICE_PATH="${SYSTEMD_SERVICE_PATH:-/etc/systemd/system/tcp-fp-macos.service}"
SYSCTL_DROPIN_PATH="${SYSCTL_DROPIN_PATH:-/etc/sysctl.d/99-z-tcp-fp-macos.conf}"
SYSCTL_MAIN_CONF="${SYSCTL_MAIN_CONF:-/etc/sysctl.conf}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/tcp-fp-macos}"
RUNTIME_DEVS_FILE="${RUNTIME_DEVS_FILE:-/run/tcp-fp-macos.devs}"

TC_FILTER_PRIO="${TC_FILTER_PRIO:-42100}"
TC_FILTER_HANDLE="${TC_FILTER_HANDLE:-1}"
TARGET_RMEM_MAX=4096000
TARGET_TCP_FASTOPEN=2
SYSCTL_MARKER="# [tcp-fp-macos replaced]"
TC_FILTER_MATCH_REGEX='(^|[[:space:]/])tcp_fp_macos\.o:\[tc_(eth|l3)\]|(^|[[:space:]])tcp_fp_macos_(eth|l3)([[:space:]]|$)'

# 由 vps/ebpf/build.sh --sync-manager 自动同步
EMBEDDED_EBPF_OBJ_SHA256="0cba0ed6463de162f59aded8c83cb1c0972fdbe282f1f94c4cfb3e7ca3e94ddb"

UI_TITLE_WIDTH=60
UI_KV_LABEL_WIDTH=18
UI_RETURN_TO_MENU=130

UI_COLOR_RESET=""
UI_COLOR_RED=""
UI_COLOR_GREEN=""
UI_COLOR_YELLOW=""
UI_COLOR_BLUE=""
UI_COLOR_CYAN=""
UI_COLOR_BOLD=""
UI_COLOR_DIM=""

PROMPT_FD=0
COMMAND="menu"
CUSTOM_OBJ_PATH=""
ASSUME_YES=false
SKIP_PROBE=false

# ==============================================================================
# 统一 UI Helper（遵循 docs/vps-script-interaction-spec-singbox-compatible-layout-protocol.md）
# ==============================================================================

ui_support_color() {
    [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != "dumb" ]
}

ui_color() {
    local code="$1"
    printf '\033[%sm' "${code}"
}

ui_init_colors() {
    if ui_support_color || [ "${FORCE_COLOR:-}" = "1" ]; then
        UI_COLOR_RESET="$(ui_color 0)"
        UI_COLOR_RED="$(ui_color 31)"
        UI_COLOR_GREEN="$(ui_color 32)"
        UI_COLOR_YELLOW="$(ui_color 33)"
        UI_COLOR_BLUE="$(ui_color 34)"
        UI_COLOR_CYAN="$(ui_color 36)"
        UI_COLOR_BOLD="$(ui_color 1)"
        UI_COLOR_DIM="$(ui_color 2)"
    else
        UI_COLOR_RESET=""
        UI_COLOR_RED=""
        UI_COLOR_GREEN=""
        UI_COLOR_YELLOW=""
        UI_COLOR_BLUE=""
        UI_COLOR_CYAN=""
        UI_COLOR_BOLD=""
        UI_COLOR_DIM=""
    fi
}

ui_clear() {
    clear 2>/dev/null || true
}

ui_blank() {
    printf '\n'
}

ui_text_width() {
    local text="$1" width=0 i char byte
    local LC_ALL=C

    for ((i = 0; i < ${#text}; i++)); do
        char="${text:i:1}"
        printf -v byte '%d' "'${char}"
        ((byte < 0)) && byte=$((byte + 256))

        if ((byte < 128)); then
            ((width += 1))
        elif ((byte >= 192)); then
            ((width += 2))
        fi
    done

    printf '%s' "${width}"
}

ui_center_line() {
    local text="$1" width="${2:-${UI_TITLE_WIDTH}}" text_width padding
    text_width="$(ui_text_width "${text}")"
    padding=$(((width - text_width) / 2))
    ((padding < 0)) && padding=0
    printf '%*s%s\n' "${padding}" '' "${text}"
}

ui_title() {
    local title="$1" version="${2:-}" rule
    printf -v rule '%*s' "${UI_TITLE_WIDTH}" ''
    rule="${rule// /=}"

    printf '%b' "${UI_COLOR_CYAN}${UI_COLOR_BOLD}"
    printf '%s\n' "${rule}"
    ui_center_line "${title}" "${UI_TITLE_WIDTH}"
    if [ -n "${version}" ]; then
        ui_center_line "Version: ${version}" "${UI_TITLE_WIDTH}"
    fi
    printf '%s\n' "${rule}"
    printf '%b' "${UI_COLOR_RESET}"
}

ui_print() {
    printf '%b\n' "$*"
}

ui_dim() {
    printf '%b\n' "${UI_COLOR_DIM}$*${UI_COLOR_RESET}"
}

ui_info() {
    printf '%b\n' "${UI_COLOR_CYAN}[i]${UI_COLOR_RESET} $*"
}

ui_ok() {
    printf '%b\n' "${UI_COLOR_GREEN}[OK]${UI_COLOR_RESET} $*"
}

ui_warn() {
    printf '%b\n' "${UI_COLOR_YELLOW}[WARN]${UI_COLOR_RESET} $*" >&2
}

ui_error() {
    printf '%b\n' "${UI_COLOR_RED}[ERROR]${UI_COLOR_RESET} $*" >&2
}

ui_section() {
    printf '\n%b\n' "${UI_COLOR_BLUE}${UI_COLOR_BOLD}>>> $*${UI_COLOR_RESET}"
}

ui_rule() {
    printf '%*s\n' "${UI_TITLE_WIDTH}" '' | tr ' ' '-'
}

ui_kv() {
    local label="$1" value="${2:-}" label_width padding
    label_width="$(ui_text_width "${label}")"
    padding=$((UI_KV_LABEL_WIDTH - label_width))
    ((padding < 1)) && padding=1
    printf '%s%*s%s\n' "${label}" "${padding}" '' "${value}"
}

ui_menu_item() {
    local number="$1" label="$2"
    printf ' %2s. %s\n' "${number}" "${label}"
}

ui_menu_footer() {
    ui_dim "主菜单：输入 0 退出脚本。子菜单：输入 0 返回上一级。"
    ui_dim "普通输入：输入 q 取消当前操作。"
}

ui_init_prompt_input() {
    if [ -r /dev/tty ] && { exec 3</dev/tty; } 2>/dev/null; then
        PROMPT_FD=3
    else
        PROMPT_FD=0
    fi
}

ui_read_raw() {
    local __target="$1" __prompt="$2" __value
    if ! IFS= read -r -u "${PROMPT_FD}" -p "${__prompt}" __value; then
        printf '\n' >&2
        ui_error "无法读取交互式输入。请在交互式终端运行脚本，或使用 CLI 参数配合 --yes。"
        exit 1
    fi
    __value="${__value//$'\r'/}"
    printf -v "${__target}" '%s' "${__value}"
}

ui_is_cancel() {
    case "${1:-}" in
        q|Q) return 0 ;;
        *) return 1 ;;
    esac
}

ui_read_or_cancel() {
    local __target="$1" __prompt="$2"
    ui_read_raw "${__target}" "${__prompt}"
    if ui_is_cancel "${!__target}"; then
        return "${UI_RETURN_TO_MENU}"
    fi
}

ui_read_menu_choice() {
    local __target="$1"
    ui_read_raw "${__target}" "请输入选项编号（0 退出）： "
}

ui_pause() {
    local _
    ui_blank
    ui_read_raw _ "按回车键继续..."
}

ui_confirm() {
    local prompt_text="$1" default_answer="${2:-n}" answer="" label
    if [ "${default_answer}" = "y" ] || [ "${default_answer}" = "Y" ]; then
        label="Y/n"
        default_answer="y"
    else
        label="y/N"
        default_answer="n"
    fi

    while true; do
        ui_read_or_cancel answer "${prompt_text} [${label}，q 取消]: " || return "$?"
        answer="${answer:-${default_answer}}"
        case "${answer}" in
            y|Y|yes|YES|Yes) return 0 ;;
            n|N|no|NO|No) return 1 ;;
            *) ui_error "请输入 y、n 或 q。" ;;
        esac
    done
}

ui_confirm_token() {
    local prompt_text="$1" token="$2" answer=""
    ui_read_or_cancel answer "${prompt_text} 输入 ${token} 继续，或输入 q 取消： " || return "$?"
    if [ "${answer}" = "${token}" ]; then
        return 0
    fi
    return 1
}

page_title() {
    ui_clear
    ui_title "${SCRIPT_DISPLAY_NAME}" "${SCRIPT_VERSION}"
}

show_help() {
    cat <<'EOF'
macOS TCP SYN 指纹对齐管理脚本（eBPF tc egress）

用法：
  sudo bash tcp-fp-macos-manager.sh [command] [options]

命令：
  menu       打开交互式管理菜单（默认）
  install    安装并启用 sysctl + eBPF tc egress + systemd 服务（确认后按需自动补齐依赖）
  apply      重新应用 sysctl 与全出口双栈 eBPF filter
  stop       停止服务并临时卸载 eBPF filter（保留文件与配置）
  status     查看服务状态、挂载网卡与 sysctl 生效值
  verify     执行 sysctl、tc 挂载、双栈握手与 tcpdump 实包校验（配合 --yes 可自动补齐验证依赖）
  uninstall  彻底卸载并恢复备份的 sysctl 配置

选项：
  --obj PATH     使用指定的外部 eBPF .o 文件覆盖内置预编译字节码
  --yes          跳过 CLI 交互确认（仅适用于 CLI 子命令，不影响菜单高风险确认）
  --skip-probe   安装/应用后跳过外网 TCP 握手自检（离线环境调试用）
  -h, --help     显示帮助并退出

交互语义：
  主菜单输入 0 退出脚本。
  子菜单输入 0 返回上一级。
  普通输入中输入 q 取消当前操作。
EOF
}

# ==============================================================================
# 基础检测与工具函数
# ==============================================================================

check_command_exists() {
    command -v "$1" >/dev/null 2>&1
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        ui_error "请使用 root 权限运行：sudo $0"
        exit 1
    fi
}

compute_sha256() {
    local file="$1"
    if check_command_exists sha256sum; then
        sha256sum "${file}" | awk '{print $1}'
    elif check_command_exists shasum; then
        shasum -a 256 "${file}" | awk '{print $1}'
    else
        return 1
    fi
}

validate_elf_file() {
    local file="$1" magic=""
    [ -s "${file}" ] || return 1
    magic="$(od -An -tx1 -N4 "${file}" 2>/dev/null | tr -d ' \n')"
    [ "${magic}" = "7f454c46" ]
}

list_default_route_devs_for_family() {
    local family="$1" out=""
    out="$(ip "-${family}" route show table all default 2>/dev/null || ip "-${family}" route show default 2>/dev/null || true)"
    printf '%s\n' "${out}" | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}'
}

detect_default_egress_devs() {
    {
        list_default_route_devs_for_family 4
        list_default_route_devs_for_family 6
    } | awk 'NF && $0 != "lo"' | sort -u
}

has_default_route_family() {
    local family="$1" devs=""
    devs="$(list_default_route_devs_for_family "${family}" | awk 'NF && $0 != "lo"')"
    [ -n "${devs}" ]
}

get_iface_arphrd_type() {
    local dev="$1"
    if [ -r "/sys/class/net/${dev}/type" ]; then
        cat "/sys/class/net/${dev}/type"
    else
        echo "unknown"
    fi
}

resolve_ebpf_section_for_dev() {
    local dev="$1" arphrd=""
    arphrd="$(get_iface_arphrd_type "${dev}")"
    case "${arphrd}" in
        1)
            printf '%s\n' "tc_eth"
            return 0
            ;;
        65534)
            printf '%s\n' "tc_l3"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

calc_expected_wscale_from_space() {
    local rmem_max="$1" tcp_rmem_max="$2" space=0 wscale=0
    if ! [[ "${rmem_max}" =~ ^[0-9]+$ ]] || ! [[ "${tcp_rmem_max}" =~ ^[0-9]+$ ]]; then
        echo "unknown"
        return 0
    fi
    space="${rmem_max}"
    if ((tcp_rmem_max > space)); then
        space="${tcp_rmem_max}"
    fi
    while ((space > 65535 && wscale < 14)); do
        space=$((space >> 1))
        wscale=$((wscale + 1))
    done
    printf '%s\n' "${wscale}"
}

get_current_wscale() {
    local rmem_max="" tcp_rmem="" tcp_rmem_max=""
    rmem_max="$(sysctl -n net.core.rmem_max 2>/dev/null || echo "")"
    tcp_rmem="$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null || echo "")"
    tcp_rmem_max="$(printf '%s' "${tcp_rmem}" | awk '{print $3}')"
    calc_expected_wscale_from_space "${rmem_max}" "${tcp_rmem_max}"
}

tc_handle_regex() {
    local handle_num="$1" handle_hex=""
    if [[ "${handle_num}" =~ ^[0-9]+$ ]]; then
        handle_hex="$(printf '0x%x' "${handle_num}")"
        printf 'handle (%s|%s)([[:space:]]|$)' "${handle_hex}" "${handle_num}"
    else
        printf 'handle %s([[:space:]]|$)' "${handle_num}"
    fi
}

get_slot_filter_lines() {
    local dev="$1" pref="$2" handle_num="$3" hre=""
    hre="$(tc_handle_regex "${handle_num}")"
    tc filter show dev "${dev}" egress pref "${pref}" 2>/dev/null | grep -E "${hre}" || true
}

is_ebpf_attached_on_dev() {
    local dev="$1" slot_lines=""
    slot_lines="$(get_slot_filter_lines "${dev}" "${TC_FILTER_PRIO}" "${TC_FILTER_HANDLE}")"
    printf '%s\n' "${slot_lines}" | grep -Eq "${TC_FILTER_MATCH_REGEX}"
}

is_filter_slot_occupied_by_other() {
    local dev="$1" all_pref="" slot_lines=""
    all_pref="$(tc filter show dev "${dev}" egress pref "${TC_FILTER_PRIO}" 2>/dev/null || true)"
    [ -n "${all_pref}" ] || return 1
    # 同一 pref 下若存在非 bpf 类型 filter（如 u32/flower），内核不允许混挂 bpf，判定冲突
    if printf '%s\n' "${all_pref}" | grep -Eq 'filter protocol .* pref '"${TC_FILTER_PRIO}"' ' \
        && ! printf '%s\n' "${all_pref}" | grep -Eq 'pref '"${TC_FILTER_PRIO}"' bpf([[:space:]]|$)'; then
        return 0
    fi
    slot_lines="$(get_slot_filter_lines "${dev}" "${TC_FILTER_PRIO}" "${TC_FILTER_HANDLE}")"
    [ -n "${slot_lines}" ] || return 1
    if printf '%s\n' "${slot_lines}" | grep -Eq "${TC_FILTER_MATCH_REGEX}"; then
        return 1
    fi
    return 0
}

get_service_state() {
    if ! check_command_exists systemctl; then
        echo "missing"
        return 0
    fi
    if systemctl is-active --quiet tcp-fp-macos.service 2>/dev/null; then
        echo "active"
    elif [ -f "${SYSTEMD_SERVICE_PATH}" ]; then
        echo "inactive"
    else
        echo "missing"
    fi
}

get_ebpf_attach_summary() {
    local devs="" dev="" total=0 attached=0
    devs="$(detect_default_egress_devs)"
    if [ -z "${devs}" ]; then
        echo "missing"
        return 0
    fi
    while IFS= read -r dev; do
        [ -n "${dev}" ] || continue
        total=$((total + 1))
        if is_ebpf_attached_on_dev "${dev}"; then
            attached=$((attached + 1))
        fi
    done <<< "${devs}"
    if ((attached == total && total > 0)); then
        printf 'active(%s/%s)' "${attached}" "${total}"
    elif ((attached > 0)); then
        printf 'partial(%s/%s)' "${attached}" "${total}"
    else
        printf 'inactive(0/%s)' "${total}"
    fi
}

build_status_line() {
    local svc_state="" ebpf_state="" wscale="" devs_csv=""
    svc_state="$(get_service_state)"
    ebpf_state="$(get_ebpf_attach_summary)"
    wscale="$(get_current_wscale)"
    devs_csv="$(detect_default_egress_devs | paste -sd ',' -)"
    printf 'Service: %s | eBPF: %s | WScale: %s | Dev: %s' \
        "${svc_state:-unknown}" \
        "${ebpf_state:-unknown}" \
        "${wscale:-unknown}" \
        "${devs_csv:-missing}"
}

# ==============================================================================
# 内嵌 eBPF 字节码解压与校验
# ==============================================================================

# tcp_fp_macos.o 遵循 GPL-2.0，源码与许可证见 vps/ebpf/ 下的 tcp_fp_macos.c 和 LICENSE。
emit_embedded_ebpf_gzip_base64() {
    cat <<'EMBEDDED_EOF'
# BEGIN EMBEDDED_EBPF_OBJ_GZIP_BASE64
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
# END EMBEDDED_EBPF_OBJ_GZIP_BASE64
EMBEDDED_EOF
}

extract_ebpf_object_to() {
    local target_path="$1" tmp_file="" actual_sha=""
    tmp_file="$(mktemp "${target_path}.tmp.XXXXXX")" || return 1

    if [ -n "${CUSTOM_OBJ_PATH}" ]; then
        if [ ! -r "${CUSTOM_OBJ_PATH}" ]; then
            rm -f "${tmp_file}"
            ui_error "指定的外部 eBPF 文件不可读：${CUSTOM_OBJ_PATH}"
            return 1
        fi
        if ! cp "${CUSTOM_OBJ_PATH}" "${tmp_file}"; then
            rm -f "${tmp_file}"
            ui_error "复制外部 eBPF 文件失败：${CUSTOM_OBJ_PATH}"
            return 1
        fi
        if ! validate_elf_file "${tmp_file}"; then
            rm -f "${tmp_file}"
            ui_error "外部 eBPF 文件不是合法 ELF 目标文件：${CUSTOM_OBJ_PATH}"
            return 1
        fi
    else
        if [ -z "${EMBEDDED_EBPF_OBJ_SHA256}" ]; then
            rm -f "${tmp_file}"
            ui_error "脚本尚未同步内置 eBPF 字节码，请先运行 bash vps/ebpf/build.sh --sync-manager。"
            return 1
        fi
        if ! emit_embedded_ebpf_gzip_base64 | grep -v '^#' | base64 -d 2>/dev/null | gzip -dc > "${tmp_file}" 2>/dev/null; then
            rm -f "${tmp_file}"
            ui_error "内置 eBPF 字节码解压失败。"
            return 1
        fi
        actual_sha="$(compute_sha256 "${tmp_file}")" || {
            rm -f "${tmp_file}"
            ui_error "缺少 sha256sum/shasum，无法校验 eBPF 字节码完整性。"
            return 1
        }
        if [ "${actual_sha}" != "${EMBEDDED_EBPF_OBJ_SHA256}" ]; then
            rm -f "${tmp_file}"
            ui_error "内置 eBPF 字节码 SHA256 校验失败（期望 ${EMBEDDED_EBPF_OBJ_SHA256}，实际 ${actual_sha}）。"
            return 1
        fi
        if ! validate_elf_file "${tmp_file}"; then
            rm -f "${tmp_file}"
            ui_error "内置 eBPF 字节码 ELF 头校验失败。"
            return 1
        fi
    fi

    chmod 0644 "${tmp_file}" || {
        rm -f "${tmp_file}"
        return 1
    }
    mv -f "${tmp_file}" "${target_path}"
}

# ==============================================================================
# sysctl 管理与 /etc/sysctl.conf 冲突收敛
# ==============================================================================

build_target_tcp_rmem() {
    local cur="" min_v="" def_v=""
    cur="$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null || echo "")"
    min_v="$(printf '%s' "${cur}" | awk '{print $1}')"
    def_v="$(printf '%s' "${cur}" | awk '{print $2}')"
    [[ "${min_v}" =~ ^[0-9]+$ ]] || min_v="4096"
    [[ "${def_v}" =~ ^[0-9]+$ ]] || def_v="87380"
    if ((min_v > TARGET_RMEM_MAX)); then
        min_v="4096"
    fi
    if ((def_v > TARGET_RMEM_MAX)); then
        def_v="87380"
    fi
    printf '%s %s %s\n' "${min_v}" "${def_v}" "${TARGET_RMEM_MAX}"
}

write_sysctl_dropin() {
    local tmp_file="" target_tcp_rmem=""
    target_tcp_rmem="$(build_target_tcp_rmem)"
    mkdir -p "$(dirname "${SYSCTL_DROPIN_PATH}")" || return 1
    tmp_file="$(mktemp "${SYSCTL_DROPIN_PATH}.tmp.XXXXXX")" || return 1
    cat > "${tmp_file}" <<EOF
# Managed by tcp-fp-macos-manager.sh (${SCRIPT_VERSION})
# 1. 对齐 Linux 原生 Window Scale = 6（必须 <= 4194240 且 > 2097120），保留原 tcp_rmem 最小/默认值
net.core.rmem_max = ${TARGET_RMEM_MAX}
net.ipv4.tcp_rmem = ${target_tcp_rmem}

# 2. 禁止出站 SYN 携带 ECN 与出站 TFO，同时保留入站 TFO (2)
net.ipv4.tcp_ecn = 0
net.ipv4.tcp_fastopen = ${TARGET_TCP_FASTOPEN}

# 3. 保证标准 SYN 选项集始终开启
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_sack = 1
EOF
    chmod 0644 "${tmp_file}" || { rm -f "${tmp_file}"; return 1; }
    mv -f "${tmp_file}" "${SYSCTL_DROPIN_PATH}"
}

sysctl_main_conf_has_conflicts() {
    [ -f "${SYSCTL_MAIN_CONF}" ] || return 1
    grep -Eq '^[[:space:]]*(net\.core\.rmem_max|net\.ipv4\.tcp_rmem|net\.ipv4\.tcp_ecn|net\.ipv4\.tcp_fastopen|net\.ipv4\.tcp_window_scaling|net\.ipv4\.tcp_timestamps|net\.ipv4\.tcp_sack)[[:space:]]*=' "${SYSCTL_MAIN_CONF}"
}

neutralize_sysctl_main_conf_conflicts() {
    local tmp_file=""
    sysctl_main_conf_has_conflicts || return 0

    mkdir -p "${BACKUP_DIR}" || return 1
    if [ ! -f "${BACKUP_DIR}/sysctl.conf.orig" ]; then
        cp -p "${SYSCTL_MAIN_CONF}" "${BACKUP_DIR}/sysctl.conf.orig" || return 1
    fi

    tmp_file="$(mktemp "${SYSCTL_MAIN_CONF}.tmp.XXXXXX")" || return 1
    awk -v marker="${SYSCTL_MARKER}" '
        /^[[:space:]]*(net\.core\.rmem_max|net\.ipv4\.tcp_rmem|net\.ipv4\.tcp_ecn|net\.ipv4\.tcp_fastopen|net\.ipv4\.tcp_window_scaling|net\.ipv4\.tcp_timestamps|net\.ipv4\.tcp_sack)[[:space:]]*=/ {
            print marker " " $0
            next
        }
        { print }
    ' "${SYSCTL_MAIN_CONF}" > "${tmp_file}" || {
        rm -f "${tmp_file}"
        return 1
    }
    chmod --reference="${SYSCTL_MAIN_CONF}" "${tmp_file}" 2>/dev/null || chmod 0644 "${tmp_file}"
    mv -f "${tmp_file}" "${SYSCTL_MAIN_CONF}"
}

restore_sysctl_main_conf() {
    local tmp_file=""
    if [ -f "${BACKUP_DIR}/sysctl.conf.orig" ] && [ -f "${SYSCTL_MAIN_CONF}" ]; then
        tmp_file="$(mktemp "${SYSCTL_MAIN_CONF}.tmp.XXXXXX")" || return 1
        awk -v marker="${SYSCTL_MARKER} " '
            index($0, marker) == 1 {
                print substr($0, length(marker) + 1)
                next
            }
            { print }
        ' "${SYSCTL_MAIN_CONF}" > "${tmp_file}" || {
            rm -f "${tmp_file}"
            return 1
        }
        chmod --reference="${SYSCTL_MAIN_CONF}" "${tmp_file}" 2>/dev/null || chmod 0644 "${tmp_file}"
        mv -f "${tmp_file}" "${SYSCTL_MAIN_CONF}"
    fi
}

verify_sysctl_runtime() {
    local rmem_max="" tcp_rmem_max="" tcp_ecn="" tcp_fastopen="" wscale=""
    local ws_ok="" ts_ok="" sack_ok=""
    rmem_max="$(sysctl -n net.core.rmem_max 2>/dev/null || echo "")"
    tcp_rmem_max="$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null | awk '{print $3}')"
    tcp_ecn="$(sysctl -n net.ipv4.tcp_ecn 2>/dev/null || echo "")"
    tcp_fastopen="$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo "")"
    ws_ok="$(sysctl -n net.ipv4.tcp_window_scaling 2>/dev/null || echo "")"
    ts_ok="$(sysctl -n net.ipv4.tcp_timestamps 2>/dev/null || echo "")"
    sack_ok="$(sysctl -n net.ipv4.tcp_sack 2>/dev/null || echo "")"
    wscale="$(calc_expected_wscale_from_space "${rmem_max}" "${tcp_rmem_max}")"

    if ! [[ "${rmem_max}" =~ ^[0-9]+$ ]] || ! [[ "${tcp_rmem_max}" =~ ^[0-9]+$ ]] \
        || ((rmem_max > 4194240)) || ((tcp_rmem_max > 4194240)) || [ "${wscale}" != "6" ]; then
        ui_error "sysctl 校验失败：当前推导 WScale=${wscale}（rmem_max=${rmem_max}, tcp_rmem_max=${tcp_rmem_max}），期望上限 <= 4194240 且 WScale=6。"
        return 1
    fi
    if [ "${tcp_ecn}" != "0" ]; then
        ui_error "sysctl 校验失败：net.ipv4.tcp_ecn=${tcp_ecn}，期望 0。"
        return 1
    fi
    if [ "${tcp_fastopen}" != "${TARGET_TCP_FASTOPEN}" ]; then
        ui_error "sysctl 校验失败：net.ipv4.tcp_fastopen=${tcp_fastopen}，期望 ${TARGET_TCP_FASTOPEN}。"
        return 1
    fi
    if [ "${ws_ok}" != "1" ] || [ "${ts_ok}" != "1" ] || [ "${sack_ok}" != "1" ]; then
        ui_error "sysctl 校验失败：标准选项未全开（window_scaling=${ws_ok}, timestamps=${ts_ok}, sack=${sack_ok}）。"
        return 1
    fi
    return 0
}

# ==============================================================================
# 独立运行时控制脚本（由 systemd oneshot 调用）与 systemd 单元生成
# ==============================================================================

write_ctl_script() {
    local tmp_file=""
    mkdir -p "$(dirname "${CTL_SCRIPT_PATH}")" || return 1
    tmp_file="$(mktemp "${CTL_SCRIPT_PATH}.tmp.XXXXXX")" || return 1
    cat > "${tmp_file}" <<EOF
#!/usr/bin/env bash
set -euo pipefail

OBJ_PATH="${INSTALLED_OBJ_PATH}"
SYSCTL_FILE="${SYSCTL_DROPIN_PATH}"
DEVS_FILE="${RUNTIME_DEVS_FILE}"
FILTER_PRIO="${TC_FILTER_PRIO}"
FILTER_HANDLE="${TC_FILTER_HANDLE}"
MATCH_REGEX='${TC_FILTER_MATCH_REGEX}'

ui_warn() { printf '[WARN] %s\n' "\$*" >&2; }
ui_error() { printf '[ERROR] %s\n' "\$*" >&2; }

detect_devs() {
    {
        (ip -4 route show table all default 2>/dev/null || ip -4 route show default 2>/dev/null || true) \
            | awk '{for(i=1;i<=NF;i++) if(\$i=="dev") print \$(i+1)}'
        (ip -6 route show table all default 2>/dev/null || ip -6 route show default 2>/dev/null || true) \
            | awk '{for(i=1;i<=NF;i++) if(\$i=="dev") print \$(i+1)}'
    } | awk 'NF && \$0 != "lo"' | sort -u
}

resolve_section() {
    local dev="\$1" arphrd=""
    arphrd="\$(cat "/sys/class/net/\${dev}/type" 2>/dev/null || echo unknown)"
    case "\${arphrd}" in
        1) printf '%s\n' "tc_eth" ;;
        65534) printf '%s\n' "tc_l3" ;;
        *) return 1 ;;
    esac
}

load_modules() {
    if command -v modprobe >/dev/null 2>&1; then
        modprobe sch_ingress 2>/dev/null || true
        modprobe cls_bpf 2>/dev/null || true
    fi
}

handle_regex() {
    local handle_num="\$1" handle_hex=""
    if [[ "\${handle_num}" =~ ^[0-9]+\$ ]]; then
        handle_hex="\$(printf '0x%x' "\${handle_num}")"
        printf 'handle (%s|%s)([[:space:]]|\$)' "\${handle_hex}" "\${handle_num}"
    else
        printf 'handle %s([[:space:]]|\$)' "\${handle_num}"
    fi
}

slot_lines_on_dev() {
    local dev="\$1" pref="\$2" handle_num="\$3" hre=""
    hre="\$(handle_regex "\${handle_num}")"
    tc filter show dev "\${dev}" egress pref "\${pref}" 2>/dev/null | grep -E "\${hre}" || true
}

is_ours_in_slot() {
    local dev="\$1" pref="\$2" handle_num="\$3" lines=""
    lines="\$(slot_lines_on_dev "\${dev}" "\${pref}" "\${handle_num}")"
    printf '%s\n' "\${lines}" | grep -Eq "\${MATCH_REGEX}"
}

is_slot_occupied_by_other() {
    local dev="\$1" all_pref="" lines=""
    all_pref="\$(tc filter show dev "\${dev}" egress pref "\${FILTER_PRIO}" 2>/dev/null || true)"
    [ -n "\${all_pref}" ] || return 1
    if printf '%s\n' "\${all_pref}" | grep -Eq "filter protocol .* pref \${FILTER_PRIO} " \
        && ! printf '%s\n' "\${all_pref}" | grep -Eq "pref \${FILTER_PRIO} bpf([[:space:]]|\$)"; then
        return 0
    fi
    lines="\$(slot_lines_on_dev "\${dev}" "\${FILTER_PRIO}" "\${FILTER_HANDLE}")"
    [ -n "\${lines}" ] || return 1
    if printf '%s\n' "\${lines}" | grep -Eq "\${MATCH_REGEX}"; then
        return 1
    fi
    return 0
}

delete_our_slot_if_present() {
    local dev="\$1" pref="\$2" handle_num="\$3"
    if ! is_ours_in_slot "\${dev}" "\${pref}" "\${handle_num}"; then
        return 0
    fi
    # 严禁回退到无 handle 的裸 pref 删除，避免误删第三方规则
    if ! tc filter del dev "\${dev}" egress pref "\${pref}" handle "\${handle_num}" bpf 2>/dev/null; then
        if is_ours_in_slot "\${dev}" "\${pref}" "\${handle_num}"; then
            ui_error "未能卸载网卡 \${dev} 上 pref=\${pref} handle=\${handle_num} 的 eBPF filter。"
            return 1
        fi
    fi
    return 0
}

cleanup_recorded_devs() {
    local dev="" all_devs="" failed=0
    all_devs="\$( { [ -f "\${DEVS_FILE}" ] && cat "\${DEVS_FILE}" || true; detect_devs; } | awk 'NF' | sort -u )"
    while IFS= read -r dev; do
        [ -n "\${dev}" ] || continue
        delete_our_slot_if_present "\${dev}" "\${FILTER_PRIO}" "\${FILTER_HANDLE}" || failed=1
        # 兼容清理早期 r1 默认槽位（pref=10 handle=1），仅当确认归属本工具时才删
        if [ "\${FILTER_PRIO}" != "10" ]; then
            delete_our_slot_if_present "\${dev}" "10" "1" || failed=1
        fi
    done <<< "\${all_devs}"
    if [ "\${failed}" -eq 0 ]; then
        rm -f "\${DEVS_FILE}"
        return 0
    fi
    return 1
}

do_apply() {
    [ -r "\${OBJ_PATH}" ] || { ui_error "缺少 eBPF 对象文件：\${OBJ_PATH}"; return 1; }
    load_modules

    if [ -r "\${SYSCTL_FILE}" ]; then
        sysctl -p "\${SYSCTL_FILE}" >/dev/null
    fi

    local devs="" dev="" section="" attached_list=""
    devs="\$(detect_devs)"
    [ -n "\${devs}" ] || { ui_error "未检测到默认公网出口网卡。"; return 1; }

    cleanup_recorded_devs

    while IFS= read -r dev; do
        [ -n "\${dev}" ] || continue
        if is_slot_occupied_by_other "\${dev}"; then
            ui_error "网卡 \${dev} 的 egress pref=\${FILTER_PRIO} 已被其他非本工具 filter 占用，拒绝覆盖。"
            cleanup_recorded_devs || true
            return 1
        fi
        section="\$(resolve_section "\${dev}")" || {
            ui_error "网卡 \${dev} 的链路类型不受支持（仅支持 arphrd 1=Ethernet / 65534=L3）。"
            cleanup_recorded_devs || true
            return 1
        }
        if ! tc qdisc show dev "\${dev}" 2>/dev/null | grep -q 'qdisc clsact'; then
            tc qdisc add dev "\${dev}" clsact
        fi
        if ! tc filter replace dev "\${dev}" egress pref "\${FILTER_PRIO}" handle "\${FILTER_HANDLE}" bpf da obj "\${OBJ_PATH}" sec "\${section}"; then
            ui_error "在网卡 \${dev} 挂载 eBPF section=\${section} 失败。"
            cleanup_recorded_devs || true
            return 1
        fi
        attached_list="\${attached_list}\${dev}"\$'\n'
    done <<< "\${devs}"

    printf '%s' "\${attached_list}" > "\${DEVS_FILE}"
}

do_stop() {
    cleanup_recorded_devs
}

case "\${1:-}" in
    apply) do_apply ;;
    stop) do_stop ;;
    *)
        ui_error "用法：\$0 {apply|stop}"
        exit 1
        ;;
esac
EOF
    chmod 0755 "${tmp_file}" || { rm -f "${tmp_file}"; return 1; }
    mv -f "${tmp_file}" "${CTL_SCRIPT_PATH}"
}

write_systemd_service() {
    local tmp_file=""
    mkdir -p "$(dirname "${SYSTEMD_SERVICE_PATH}")" || return 1
    tmp_file="$(mktemp "${SYSTEMD_SERVICE_PATH}.tmp.XXXXXX")" || return 1
    cat > "${tmp_file}" <<EOF
[Unit]
Description=macOS TCP SYN Fingerprint Alignment (eBPF tc egress)
After=network-online.target systemd-sysctl.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${CTL_SCRIPT_PATH} apply
ExecStop=${CTL_SCRIPT_PATH} stop

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "${tmp_file}" || { rm -f "${tmp_file}"; return 1; }
    mv -f "${tmp_file}" "${SYSTEMD_SERVICE_PATH}"
}

# ==============================================================================
# 抓包验证依赖自动安装（支持 apt/dnf/yum/apk，失败安全降级）
# ==============================================================================

detect_package_manager() {
    if check_command_exists apt-get; then
        printf '%s\n' "apt"
    elif check_command_exists dnf; then
        printf '%s\n' "dnf"
    elif check_command_exists yum; then
        printf '%s\n' "yum"
    elif check_command_exists apk; then
        printf '%s\n' "apk"
    else
        return 1
    fi
}

install_system_packages() {
    local pkg_mgr="$1" err_file="" err_tail="" rc=0
    shift
    [ "$#" -gt 0 ] || return 0

    err_file="$(mktemp "${TMPDIR:-/tmp}/tcp-fp-pkg.XXXXXX")" || err_file=""

    # 使用包管理器原生网络超时参数，避免用外层 timeout 强杀 dpkg/rpm 留下半配置状态
    case "${pkg_mgr}" in
        apt)
            if [ -n "${err_file}" ]; then
                DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 update -qq >/dev/null 2>"${err_file}" \
                    && DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 install -y --no-install-recommends "$@" >/dev/null 2>"${err_file}"
                rc=$?
            else
                DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 update -qq >/dev/null 2>&1 \
                    && DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=1 install -y --no-install-recommends "$@" >/dev/null 2>&1
                rc=$?
            fi
            ;;
        dnf)
            dnf --setopt=timeout=15 --setopt=retries=1 install -y "$@" >/dev/null 2>"${err_file:-/dev/null}"
            rc=$?
            ;;
        yum)
            yum --setopt=timeout=15 --setopt=retries=1 install -y "$@" >/dev/null 2>"${err_file:-/dev/null}"
            rc=$?
            ;;
        apk)
            apk add --no-cache "$@" >/dev/null 2>"${err_file:-/dev/null}"
            rc=$?
            ;;
        *)
            [ -n "${err_file}" ] && rm -f "${err_file}"
            return 1
            ;;
    esac

    if [ "${rc}" -ne 0 ] && [ -n "${err_file}" ] && [ -s "${err_file}" ]; then
        err_tail="$(tail -n 2 "${err_file}" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/ $//')"
        [ -n "${err_tail}" ] && ui_warn "包管理器错误摘要（rc=${rc}）：${err_tail}"
    fi
    [ -n "${err_file}" ] && rm -f "${err_file}"
    return "${rc}"
}

map_cmd_to_pkg() {
    local pkg_mgr="$1" cmd="$2"
    case "${cmd}" in
        ip)
            case "${pkg_mgr}" in
                apt|apk) printf '%s\n' "iproute2" ;;
                dnf|yum) printf '%s\n' "iproute" ;;
                *) return 1 ;;
            esac
            ;;
        tc)
            case "${pkg_mgr}" in
                apt) printf '%s\n' "iproute2" ;;
                dnf) printf '%s\n' "iproute-tc" ;;
                # yum 仅在无 dnf 时使用：CentOS 7 的 tc 在 iproute，Amazon Linux 2 拆分为 iproute-tc；
                # 两者同时请求，yum 3 默认 skip_missing_names_on_install 会跳过不存在的包名
                yum) printf '%s\n' "iproute iproute-tc" ;;
                apk) printf '%s\n' "iproute2-tc" ;;
                *) return 1 ;;
            esac
            ;;
        sysctl)
            case "${pkg_mgr}" in
                apt|apk) printf '%s\n' "procps" ;;
                dnf|yum) printf '%s\n' "procps-ng" ;;
                *) return 1 ;;
            esac
            ;;
        base64|od|sha256sum|timeout)
            printf '%s\n' "coreutils"
            ;;
        gzip)
            printf '%s\n' "gzip"
            ;;
        awk)
            printf '%s\n' "gawk"
            ;;
        curl)
            printf '%s\n' "curl"
            ;;
        tcpdump)
            printf '%s\n' "tcpdump"
            ;;
        *)
            return 1
            ;;
    esac
}

resolve_packages_for_cmds() {
    local pkg_mgr="$1" cmd="" pkgs="" pkg="" seen=" " out=()
    shift
    for cmd in "$@"; do
        [ -n "${cmd}" ] || continue
        pkgs="$(map_cmd_to_pkg "${pkg_mgr}" "${cmd}")" || return 1
        # 单个命令可能对应多个候选包名，逐个去重
        for pkg in ${pkgs}; do
            case "${seen}" in
                *" ${pkg} "*) ;;
                *)
                    seen="${seen}${pkg} "
                    out+=("${pkg}")
                    ;;
            esac
        done
    done
    [ "${#out[@]}" -gt 0 ] && printf '%s\n' "${out[*]}"
    return 0
}

describe_missing_core_deps() {
    local missing=() cmd=""
    for cmd in ip tc sysctl base64 gzip od awk; do
        check_command_exists "${cmd}" || missing+=("${cmd}")
    done
    if ! check_command_exists sha256sum && ! check_command_exists shasum; then
        missing+=("sha256sum")
    fi
    if [ "${#missing[@]}" -eq 0 ]; then
        return 1
    fi
    printf '%s\n' "${missing[*]}"
    return 0
}

describe_missing_capture_deps() {
    local missing=()
    check_command_exists tcpdump || missing+=("tcpdump")
    check_command_exists timeout || missing+=("timeout")
    if [ "${#missing[@]}" -eq 0 ]; then
        return 1
    fi
    printf '%s\n' "${missing[*]}"
    return 0
}

describe_missing_verify_deps() {
    local missing=()
    check_command_exists curl || missing+=("curl")
    check_command_exists tcpdump || missing+=("tcpdump")
    check_command_exists timeout || missing+=("timeout")
    if [ "${#missing[@]}" -eq 0 ]; then
        return 1
    fi
    printf '%s\n' "${missing[*]}"
    return 0
}

ensure_install_dependencies() {
    local missing_core="" missing_opt="" pkg_mgr=""
    local core_pkgs_str="" all_pkgs_str="" remain_core="" remain_opt=""
    local -a core_cmds=() opt_cmds=() core_pkgs=() all_pkgs=()

    missing_core="$(describe_missing_core_deps || true)"
    missing_opt="$(describe_missing_verify_deps || true)"
    if [ -z "${missing_core}" ] && [ -z "${missing_opt}" ]; then
        return 0
    fi

    pkg_mgr="$(detect_package_manager)" || {
        if [ -n "${missing_core}" ]; then
            ui_error "缺少核心系统依赖：${missing_core}，且未识别受支持的包管理器（apt/dnf/yum/apk）。"
            return 1
        fi
        ui_warn "缺少可选验证依赖：${missing_opt}，且未识别受支持的包管理器（apt/dnf/yum/apk），将继续执行降级验证。"
        return 0
    }

    if [ -n "${missing_core}" ]; then
        read -r -a core_cmds <<< "${missing_core}"
        core_pkgs_str="$(resolve_packages_for_cmds "${pkg_mgr}" "${core_cmds[@]}")" || {
            ui_error "无法映射核心依赖包名（${missing_core}）。"
            return 1
        }
        read -r -a core_pkgs <<< "${core_pkgs_str}"
    fi
    if [ -n "${missing_opt}" ]; then
        read -r -a opt_cmds <<< "${missing_opt}"
    fi

    all_pkgs_str="$(resolve_packages_for_cmds "${pkg_mgr}" "${core_cmds[@]+"${core_cmds[@]}"}" "${opt_cmds[@]+"${opt_cmds[@]}"}")" || {
        ui_error "无法映射依赖包名。"
        return 1
    }
    read -r -a all_pkgs <<< "${all_pkgs_str}"

    ui_section "补齐缺失系统依赖"
    ui_info "正在通过 ${pkg_mgr} 自动安装缺失依赖（${all_pkgs[*]}）..."
    if ! install_system_packages "${pkg_mgr}" "${all_pkgs[@]}"; then
        # 若合并安装失败且包含核心依赖，单独重试核心依赖，避免可选包（如 tcpdump）阻塞核心安装
        if [ "${#core_pkgs[@]}" -gt 0 ] && [ "${#opt_cmds[@]}" -gt 0 ]; then
            ui_warn "合并安装全部依赖失败，正在回退为仅安装核心依赖（${core_pkgs[*]}）..."
            install_system_packages "${pkg_mgr}" "${core_pkgs[@]}" || true
        fi
    fi

    remain_core="$(describe_missing_core_deps || true)"
    if [ -n "${remain_core}" ]; then
        ui_error "核心系统依赖未能自动补齐，仍缺少：${remain_core}"
        return 1
    fi

    remain_opt="$(describe_missing_verify_deps || true)"
    if [ -n "${remain_opt}" ]; then
        ui_ok "核心系统依赖已就绪。"
        ui_warn "以下可选验证依赖未能自动安装（将安全降级）：${remain_opt}"
    else
        ui_ok "核心与验证依赖已全部就绪（${all_pkgs[*]}）。"
    fi
    return 0
}

ensure_verify_dependencies() {
    local from_menu="${1:-false}"
    local missing_cmds="" pkg_mgr="" pkgs_str="" remain=""
    local -a cmds=() pkgs=()

    missing_cmds="$(describe_missing_verify_deps)" || return 0
    read -r -a cmds <<< "${missing_cmds}"

    pkg_mgr="$(detect_package_manager)" || {
        ui_warn "缺少 ${missing_cmds}，且未识别受支持的包管理器（apt/dnf/yum/apk），无法自动安装。"
        return 1
    }

    pkgs_str="$(resolve_packages_for_cmds "${pkg_mgr}" "${cmds[@]}")" || {
        ui_warn "无法映射验证依赖包名（${missing_cmds}），将继续执行降级验证。"
        return 1
    }
    read -r -a pkgs <<< "${pkgs_str}"

    if [ "${from_menu}" = "true" ]; then
        ui_warn "未检测到完整验证依赖：${missing_cmds}（需通过 ${pkg_mgr} 安装 ${pkgs[*]}）。"
        ui_blank
        if ! ui_confirm "是否自动安装 ${pkgs[*]} 以完成完整双栈探活与实包抽样验证？" "y"; then
            ui_warn "已跳过自动安装，将执行降级验证。"
            return 1
        fi
    fi

    ui_info "未检测到 ${missing_cmds}，正在通过 ${pkg_mgr} 自动安装验证依赖（${pkgs[*]}）..."
    if install_system_packages "${pkg_mgr}" "${pkgs[@]}"; then
        remain="$(describe_missing_verify_deps || true)"
        if [ -z "${remain}" ]; then
            ui_ok "验证依赖已全部就绪（${pkgs[*]}）。"
            return 0
        fi
        ui_warn "验证依赖部分未就绪（仍缺少 ${remain}），将继续执行降级验证。"
        return 1
    fi

    ui_warn "自动安装验证依赖（${pkgs[*]}）失败，将继续执行降级验证。"
    return 1
}

resolve_route_dev_for_target() {
    local family="$1" host="$2" dev=""
    dev="$(ip "-${family}" route get "${host}" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true)"
    if [ -n "${dev}" ] && [ "${dev}" != "lo" ]; then
        printf '%s\n' "${dev}"
        return 0
    fi
    list_default_route_devs_for_family "${family}" | awk 'NF && $0 != "lo"' | head -n 1
}

capture_and_verify_syn_sample() {
    local family="$1" host="$2" capture_dev="" capture_filter="" tcpdump_out=""
    local cap_out="" cap_err="" td_pid="" ready=false
    capture_dev="$(resolve_route_dev_for_target "${family}" "${host}")"
    [ -n "${capture_dev}" ] || return 1

    if [ "${family}" = "4" ]; then
        capture_filter="ip and dst host ${host} and tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn and dst port 443"
    else
        capture_filter="ip6 and dst host ${host} and tcp and dst port 443 and (ip6[53] & 0x12 == 0x02)"
    fi

    cap_out="$(mktemp "${TMPDIR:-/tmp}/tcp-fp-cap-out.XXXXXX")" || return 1
    cap_err="$(mktemp "${TMPDIR:-/tmp}/tcp-fp-cap-err.XXXXXX")" || { rm -f "${cap_out}"; return 1; }

    ui_info "正在网卡 ${capture_dev} 抓取 1 个出站 IPv${family} (${host}:443) SYN 包..."
    # 后台启动 tcpdump 并严格等待 listening on 就绪信号后再前台探活，彻底消除竞态与孤儿进程
    timeout 8 tcpdump -l -c 1 -nnvvv -i "${capture_dev}" "${capture_filter}" >"${cap_out}" 2>"${cap_err}" &
    td_pid=$!

    while kill -0 "${td_pid}" 2>/dev/null; do
        if grep -q 'listening on' "${cap_err}" 2>/dev/null; then
            ready=true
            break
        fi
        sleep 1
    done

    if [ "${ready}" = "true" ] && kill -0 "${td_pid}" 2>/dev/null; then
        probe_tcp_endpoint "${family}" "${host}" "443" >/dev/null 2>&1 || true
    fi
    if [ "${ready}" = "true" ] && kill -0 "${td_pid}" 2>/dev/null; then
        sleep 1
        if kill -0 "${td_pid}" 2>/dev/null; then
            probe_tcp_endpoint "${family}" "${host}" "443" >/dev/null 2>&1 || true
        fi
    fi

    wait "${td_pid}" 2>/dev/null || true
    tcpdump_out="$(cat "${cap_out}" 2>/dev/null || true)"
    rm -f "${cap_out}" "${cap_err}"

    if [ -z "${tcpdump_out}" ]; then
        if [ "${ready}" != "true" ]; then
            ui_warn "tcpdump 未能在限定时间内于网卡 ${capture_dev} 就绪监听，已跳过 IPv${family} 抓包。"
        else
            ui_warn "未在 8 秒内于网卡 ${capture_dev} 捕获到出站 IPv${family}:443 SYN 包。"
        fi
        return 1
    fi

    ui_blank
    ui_print "${tcpdump_out}"
    ui_blank
    if printf '%s' "${tcpdump_out}" | grep -q 'win 65535' \
        && printf '%s' "${tcpdump_out}" | grep -q 'mss .*,nop,wscale 6,nop,nop,TS .*,sackOK,eol'; then
        ui_ok "IPv${family} 实包抽样命中 macOS (XNU) TCP SYN 指纹！"
        return 0
    fi
    ui_warn "IPv${family} 已抓到 SYN 包，但未完整匹配预期 macOS 字段，请核对上方抓包详情。"
    return 1
}

# ==============================================================================
# 双栈 TCP 握手连通性探活（禁用代理环境变量干扰；严格区分 0=成功 / 1=失败 / 127=缺工具）
# ==============================================================================

probe_tcp_endpoint() {
    local family="$1" host="$2" port="$3"
    # 仅验证握手可达；-k 避免最小化系统缺少 ca-certificates 时误判为失败
    if check_command_exists curl; then
        if [ "${family}" = "4" ]; then
            curl --noproxy '*' -4 -k -sS --connect-timeout 4 --max-time 6 -o /dev/null "https://${host}:${port}" 2>/dev/null && return 0 || return 1
        else
            curl --noproxy '*' -6 -k -sS --connect-timeout 4 --max-time 6 -o /dev/null "https://[${host}]:${port}" 2>/dev/null && return 0 || return 1
        fi
    fi
    if check_command_exists timeout; then
        timeout 4 bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null && return 0 || return 1
    fi
    return 127
}

probe_family_connectivity() {
    local family="$1" host="" rc=1
    local -a hosts=()
    if [ "${family}" = "4" ]; then
        hosts=("1.1.1.1" "8.8.8.8")
    else
        hosts=("2606:4700:4700::1111" "2001:4860:4860::8888")
    fi

    for host in "${hosts[@]}"; do
        probe_tcp_endpoint "${family}" "${host}" "443"
        rc=$?
        if [ "${rc}" -eq 0 ]; then
            return 0
        fi
        if [ "${rc}" -eq 127 ]; then
            return 127
        fi
    done
    return 1
}

# ==============================================================================
# 环境预检、完整状态快照与回滚
# ==============================================================================

check_install_prerequisites() {
    local missing_core="" devs="" dev=""
    missing_core="$(describe_missing_core_deps || true)"
    if [ -n "${missing_core}" ]; then
        ui_error "缺少必要系统命令：${missing_core}"
        return 1
    fi

    devs="$(detect_default_egress_devs)"
    if [ -z "${devs}" ]; then
        ui_error "未检测到任何 IPv4/IPv6 默认公网出口网卡。"
        return 1
    fi

    while IFS= read -r dev; do
        [ -n "${dev}" ] || continue
        if ! resolve_ebpf_section_for_dev "${dev}" >/dev/null; then
            ui_error "默认出口网卡 ${dev} 的链路类型不受支持（arphrd=$(get_iface_arphrd_type "${dev}")）。"
            return 1
        fi
        if is_filter_slot_occupied_by_other "${dev}"; then
            ui_error "网卡 ${dev} 的 egress pref=${TC_FILTER_PRIO} 已被其他非本工具 filter 占用，请调整 TC_FILTER_PRIO 后重试。"
            return 1
        fi
    done <<< "${devs}"

    return 0
}

backup_state_for_rollback() {
    local snap_dir="$1" key="" val="" devs="" dev="" was_attached="false"
    mkdir -p "${snap_dir}" || return 1

    if [ -f "${INSTALLED_OBJ_PATH}" ]; then
        cp -p "${INSTALLED_OBJ_PATH}" "${snap_dir}/tcp_fp_macos.o" || return 1
    fi
    if [ -f "${CTL_SCRIPT_PATH}" ]; then
        cp -p "${CTL_SCRIPT_PATH}" "${snap_dir}/tcp-fp-macos-ctl.sh" || return 1
    fi
    if [ -f "${SYSTEMD_SERVICE_PATH}" ]; then
        cp -p "${SYSTEMD_SERVICE_PATH}" "${snap_dir}/tcp-fp-macos.service" || return 1
    fi
    if [ -f "${SYSCTL_DROPIN_PATH}" ]; then
        cp -p "${SYSCTL_DROPIN_PATH}" "${snap_dir}/99-z-tcp-fp-macos.conf" || return 1
    fi
    if [ -f "${SYSCTL_MAIN_CONF}" ]; then
        cp -p "${SYSCTL_MAIN_CONF}" "${snap_dir}/sysctl.conf" || return 1
    fi
    if [ -f "${RUNTIME_DEVS_FILE}" ]; then
        cp -p "${RUNTIME_DEVS_FILE}" "${snap_dir}/runtime.devs" || return 1
    fi

    # 记录安装前的真实运行态 sysctl，确保回滚能还原仅存在于运行态的原值
    : > "${snap_dir}/runtime.sysctl" || return 1
    for key in net.core.rmem_max net.ipv4.tcp_rmem net.ipv4.tcp_ecn net.ipv4.tcp_fastopen net.ipv4.tcp_window_scaling net.ipv4.tcp_timestamps net.ipv4.tcp_sack; do
        val="$(sysctl -n "${key}" 2>/dev/null || true)"
        if [ -n "${val}" ]; then
            printf '%s=%s\n' "${key}" "${val}" >> "${snap_dir}/runtime.sysctl" || return 1
        fi
    done

    # 首次安装时保留一份原始运行态 sysctl 供将来彻底卸载精确恢复
    mkdir -p "${BACKUP_DIR}" || return 1
    if [ ! -f "${BACKUP_DIR}/runtime.sysctl.orig" ]; then
        cp -p "${snap_dir}/runtime.sysctl" "${BACKUP_DIR}/runtime.sysctl.orig" || return 1
    fi

    devs="$(detect_default_egress_devs)"
    while IFS= read -r dev; do
        [ -n "${dev}" ] || continue
        if is_ebpf_attached_on_dev "${dev}" \
            || { [ "${TC_FILTER_PRIO}" != "10" ] && get_slot_filter_lines "${dev}" "10" "1" | grep -Eq "${TC_FILTER_MATCH_REGEX}"; }; then
            was_attached="true"
            break
        fi
    done <<< "${devs}"
    printf '%s\n' "${was_attached}" > "${snap_dir}/was_attached" || return 1
    return 0
}

restore_runtime_sysctl_from_file() {
    local file="$1" line="" key="" val="" rc=0
    [ -f "${file}" ] || return 0
    while IFS= read -r line; do
        [ -n "${line}" ] || continue
        key="${line%%=*}"
        val="${line#*=}"
        if ! sysctl -w "${key}=${val}" >/dev/null 2>&1; then
            ui_warn "恢复运行态 sysctl 失败：${key}=${val}"
            rc=1
        fi
    done < "${file}"
    return "${rc}"
}

rollback_from_snapshot() {
    local snap_dir="$1" was_attached="false" rollback_ok=true
    ui_warn "检测到异常，正在执行自动回滚..."

    if [ -x "${CTL_SCRIPT_PATH}" ]; then
        if ! "${CTL_SCRIPT_PATH}" stop >/dev/null 2>&1; then
            ui_warn "回滚阶段卸载新挂载的 eBPF filter 返回非零。"
            rollback_ok=false
        fi
    fi

    if [ -f "${snap_dir}/tcp_fp_macos.o" ]; then
        cp -p "${snap_dir}/tcp_fp_macos.o" "${INSTALLED_OBJ_PATH}" || { ui_warn "恢复 ${INSTALLED_OBJ_PATH} 失败。"; rollback_ok=false; }
    else
        rm -f "${INSTALLED_OBJ_PATH}" || rollback_ok=false
    fi

    if [ -f "${snap_dir}/tcp-fp-macos-ctl.sh" ]; then
        cp -p "${snap_dir}/tcp-fp-macos-ctl.sh" "${CTL_SCRIPT_PATH}" || { ui_warn "恢复 ${CTL_SCRIPT_PATH} 失败。"; rollback_ok=false; }
    else
        rm -f "${CTL_SCRIPT_PATH}" || rollback_ok=false
    fi

    if [ -f "${snap_dir}/tcp-fp-macos.service" ]; then
        cp -p "${snap_dir}/tcp-fp-macos.service" "${SYSTEMD_SERVICE_PATH}" || { ui_warn "恢复 ${SYSTEMD_SERVICE_PATH} 失败。"; rollback_ok=false; }
    else
        if check_command_exists systemctl; then
            systemctl disable --now tcp-fp-macos.service >/dev/null 2>&1 || true
        fi
        rm -f "${SYSTEMD_SERVICE_PATH}" || rollback_ok=false
    fi

    if [ -f "${snap_dir}/99-z-tcp-fp-macos.conf" ]; then
        cp -p "${snap_dir}/99-z-tcp-fp-macos.conf" "${SYSCTL_DROPIN_PATH}" || { ui_warn "恢复 ${SYSCTL_DROPIN_PATH} 失败。"; rollback_ok=false; }
    else
        rm -f "${SYSCTL_DROPIN_PATH}" || rollback_ok=false
    fi

    if [ -f "${snap_dir}/sysctl.conf" ]; then
        cp -p "${snap_dir}/sysctl.conf" "${SYSCTL_MAIN_CONF}" || { ui_warn "恢复 ${SYSCTL_MAIN_CONF} 失败。"; rollback_ok=false; }
    fi

    if [ -f "${snap_dir}/runtime.devs" ]; then
        cp -p "${snap_dir}/runtime.devs" "${RUNTIME_DEVS_FILE}" || rollback_ok=false
    else
        rm -f "${RUNTIME_DEVS_FILE}" || rollback_ok=false
    fi

    if check_command_exists systemctl; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi

    # 若为覆盖安装且安装前原本已启用，先重新挂载恢复后的旧版本，再用精确运行态 sysctl 覆盖还原
    [ -f "${snap_dir}/was_attached" ] && was_attached="$(cat "${snap_dir}/was_attached")"
    if [ "${was_attached}" = "true" ] && [ -x "${CTL_SCRIPT_PATH}" ]; then
        if check_command_exists systemctl && [ -f "${SYSTEMD_SERVICE_PATH}" ]; then
            if ! systemctl restart tcp-fp-macos.service >/dev/null 2>&1; then
                "${CTL_SCRIPT_PATH}" apply >/dev/null 2>&1 || { ui_warn "覆盖回滚重新挂载旧版本失败。"; rollback_ok=false; }
            fi
        else
            "${CTL_SCRIPT_PATH}" apply >/dev/null 2>&1 || { ui_warn "覆盖回滚重新挂载旧版本失败。"; rollback_ok=false; }
        fi
    fi

    if ! restore_runtime_sysctl_from_file "${snap_dir}/runtime.sysctl"; then
        rollback_ok=false
    fi

    if [ "${rollback_ok}" = "true" ]; then
        ui_warn "回滚完成，已恢复安装前的网络与 sysctl 状态。"
        return 0
    fi
    ui_error "回滚未完全成功，已保留快照目录供人工核查：${snap_dir}"
    return 1
}

install_fail_and_rollback() {
    local snap_dir="$1" from_menu="$2" err_msg="${3:-}"
    [ -n "${err_msg}" ] && ui_error "${err_msg}"
    if rollback_from_snapshot "${snap_dir}"; then
        rm -rf "${snap_dir}"
    fi
    [ "${from_menu}" = "true" ] && ui_pause
    return 1
}

# ==============================================================================
# 核心业务动作
# ==============================================================================

action_install() {
    local from_menu="${1:-false}"
    local devs="" dev="" sec="" snap_dir=""
    local base_v4=127 base_v6=127 after_v4=127 after_v6=127
    local missing_core="" missing_opt="" pkg_mgr="" planned_pkgs=""
    local -a plan_cmds=()

    ui_section "安装 / 启用 macOS TCP SYN 指纹对齐"
    ui_info "正在检查运行环境、系统依赖与默认出口网卡..."

    missing_core="$(describe_missing_core_deps || true)"
    missing_opt="$(describe_missing_verify_deps || true)"
    pkg_mgr="$(detect_package_manager 2>/dev/null || true)"

    if [ -n "${missing_core}" ] && [ -z "${pkg_mgr}" ]; then
        ui_error "缺少必要系统命令：${missing_core}，且未识别受支持的包管理器（apt/dnf/yum/apk）。"
        [ "${from_menu}" = "true" ] && ui_pause
        return 1
    fi

    if [ -z "${missing_core}" ]; then
        if ! check_install_prerequisites; then
            [ "${from_menu}" = "true" ] && ui_pause
            return 1
        fi
    fi

    if [ -n "${pkg_mgr}" ] && { [ -n "${missing_core}" ] || [ -n "${missing_opt}" ]; }; then
        read -r -a plan_cmds <<< "${missing_core} ${missing_opt}"
        planned_pkgs="$(resolve_packages_for_cmds "${pkg_mgr}" "${plan_cmds[@]}" 2>/dev/null || true)"
    fi

    ui_section "影响范围与部署参数"
    if check_command_exists ip && check_command_exists awk; then
        devs="$(detect_default_egress_devs)"
        if [ -n "${devs}" ]; then
            ui_kv "出口网卡" "$(printf '%s' "${devs}" | paste -sd ', ' -)"
            while IFS= read -r dev; do
                [ -n "${dev}" ] || continue
                sec="$(resolve_ebpf_section_for_dev "${dev}" 2>/dev/null || echo "unsupported")"
                ui_kv "网卡 ${dev}" "arphrd=$(get_iface_arphrd_type "${dev}") -> section=${sec}"
            done <<< "${devs}"
        else
            ui_kv "出口网卡" "待补齐依赖后探测"
        fi
    else
        ui_kv "出口网卡" "待补齐核心网络工具后自动探测"
    fi
    ui_kv "tc filter 槽位" "egress pref ${TC_FILTER_PRIO} handle ${TC_FILTER_HANDLE} (da)"
    ui_kv "eBPF 产物路径" "${INSTALLED_OBJ_PATH}"
    ui_kv "sysctl 调优文件" "${SYSCTL_DROPIN_PATH}"
    ui_kv "目标 WScale" "6（rmem_max=${TARGET_RMEM_MAX}, tcp_fastopen=${TARGET_TCP_FASTOPEN}）"
    if sysctl_main_conf_has_conflicts; then
        ui_kv "sysctl.conf 冲突" "发现冲突项，将备份并注释冲突行"
    else
        ui_kv "sysctl.conf 冲突" "无"
    fi
    if [ -z "${missing_core}" ] && [ -z "${missing_opt}" ]; then
        ui_kv "系统依赖状态" "全部已就绪"
    elif [ -n "${planned_pkgs}" ]; then
        ui_kv "系统依赖状态" "缺少 ${missing_core:+核心[${missing_core}] }${missing_opt:+验证[${missing_opt}]}（确认后将通过 ${pkg_mgr} 安装 ${planned_pkgs}）"
    else
        ui_kv "系统依赖状态" "缺少验证[${missing_opt}]（无受支持包管理器，将降级验证）"
    fi

    # 菜单路径必须人工确认；--yes 仅适用于 CLI 非交互调用（依赖安装严格在确认后执行）
    if [ "${from_menu}" = "true" ] || [ "${ASSUME_YES}" != "true" ]; then
        ui_blank
        if ! ui_confirm "确认安装并立即启用 eBPF TCP SYN 指纹对齐？" "y"; then
            ui_warn "已取消安装。"
            [ "${from_menu}" = "true" ] && ui_pause
            return 0
        fi
    fi

    if ! ensure_install_dependencies; then
        [ "${from_menu}" = "true" ] && ui_pause
        return 1
    fi

    # 确认前因缺核心依赖跳过的完整预检，在补齐后补做
    if [ -n "${missing_core}" ] && ! check_install_prerequisites; then
        [ "${from_menu}" = "true" ] && ui_pause
        return 1
    fi

    if [ "${SKIP_PROBE}" != "true" ]; then
        ui_section "记录挂载前连通性基准"
        if has_default_route_family 4; then
            probe_family_connectivity 4
            base_v4=$?
            if [ "${base_v4}" -eq 127 ]; then
                ui_warn "缺少 curl 与 timeout，挂载后将无法自动校验 IPv4 握手连通性。"
            else
                ui_info "IPv4 挂载前外网握手基准：rc=${base_v4}"
            fi
        fi
        if has_default_route_family 6; then
            probe_family_connectivity 6
            base_v6=$?
            if [ "${base_v6}" -eq 127 ]; then
                ui_warn "缺少 curl 与 timeout，挂载后将无法自动校验 IPv6 握手连通性。"
            else
                ui_info "IPv6 挂载前外网握手基准：rc=${base_v6}"
            fi
        fi
    fi

    snap_dir="$(mktemp -d "${TMPDIR:-/tmp}/tcp-fp-macos-snap.XXXXXX")" || {
        ui_error "创建回滚快照目录失败。"
        [ "${from_menu}" = "true" ] && ui_pause
        return 1
    }
    backup_state_for_rollback "${snap_dir}" || {
        rm -rf "${snap_dir}"
        ui_error "创建状态备份失败，已中止安装。"
        [ "${from_menu}" = "true" ] && ui_pause
        return 1
    }

    ui_section "写入文件并启用服务"
    mkdir -p "${INSTALL_LIB_DIR}" "${BACKUP_DIR}" || {
        install_fail_and_rollback "${snap_dir}" "${from_menu}" "创建安装目录失败。"
        return 1
    }

    ui_info "正在释放并校验 eBPF 字节码..."
    if ! extract_ebpf_object_to "${INSTALLED_OBJ_PATH}"; then
        install_fail_and_rollback "${snap_dir}" "${from_menu}" ""
        return 1
    fi
    ui_ok "eBPF 字节码已校验写入：${INSTALLED_OBJ_PATH}"

    ui_info "正在写入前置 sysctl 调优并收敛冲突..."
    if ! write_sysctl_dropin || ! neutralize_sysctl_main_conf_conflicts; then
        install_fail_and_rollback "${snap_dir}" "${from_menu}" "写入 sysctl 配置失败。"
        return 1
    fi

    ui_info "正在写入运行时控制脚本与 systemd 服务..."
    if ! write_ctl_script; then
        install_fail_and_rollback "${snap_dir}" "${from_menu}" "写入控制脚本失败。"
        return 1
    fi

    if check_command_exists systemctl; then
        if ! write_systemd_service || ! systemctl daemon-reload || ! systemctl enable tcp-fp-macos.service >/dev/null 2>&1 || ! systemctl restart tcp-fp-macos.service; then
            install_fail_and_rollback "${snap_dir}" "${from_menu}" "启动 tcp-fp-macos.service 失败。"
            return 1
        fi
    else
        if ! "${CTL_SCRIPT_PATH}" apply; then
            install_fail_and_rollback "${snap_dir}" "${from_menu}" "执行 eBPF 挂载失败。"
            return 1
        fi
    fi

    if ! verify_sysctl_runtime; then
        install_fail_and_rollback "${snap_dir}" "${from_menu}" ""
        return 1
    fi
    ui_ok "sysctl 与 eBPF tc egress 挂载成功。"

    if [ "${SKIP_PROBE}" != "true" ]; then
        ui_section "上线后双栈连通性门禁校验"
        if [ "${base_v4}" -eq 0 ]; then
            probe_family_connectivity 4
            after_v4=$?
            if [ "${after_v4}" -ne 0 ]; then
                install_fail_and_rollback "${snap_dir}" "${from_menu}" "IPv4 挂载后 TCP 握手失败（挂载前正常），触发自动回滚！"
                return 1
            fi
            ui_ok "IPv4 挂载后外网 HTTPS/TCP 握手正常。"
        fi
        if [ "${base_v6}" -eq 0 ]; then
            probe_family_connectivity 6
            after_v6=$?
            if [ "${after_v6}" -ne 0 ]; then
                install_fail_and_rollback "${snap_dir}" "${from_menu}" "IPv6 挂载后 TCP 握手失败（挂载前正常），触发自动回滚！"
                return 1
            fi
            ui_ok "IPv6 挂载后外网 HTTPS/TCP 握手正常。"
        fi
    fi

    rm -rf "${snap_dir}"
    ui_ok "macOS TCP SYN 指纹对齐已部署并生效。"
    [ "${from_menu}" = "true" ] && ui_pause
    return 0
}

action_apply() {
    local from_menu="${1:-false}"
    local rc4=127 rc6=127

    ui_section "重新应用 sysctl 与 eBPF tc egress"
    if [ ! -x "${CTL_SCRIPT_PATH}" ]; then
        ui_error "尚未安装，请先执行 install。"
        [ "${from_menu}" = "true" ] && ui_pause
        return 1
    fi
    if check_command_exists systemctl && [ -f "${SYSTEMD_SERVICE_PATH}" ]; then
        systemctl restart tcp-fp-macos.service || {
            ui_error "重启 tcp-fp-macos.service 失败。"
            [ "${from_menu}" = "true" ] && ui_pause
            return 1
        }
    else
        "${CTL_SCRIPT_PATH}" apply || {
            ui_error "重新挂载 eBPF 失败。"
            [ "${from_menu}" = "true" ] && ui_pause
            return 1
        }
    fi
    verify_sysctl_runtime || {
        "${CTL_SCRIPT_PATH}" stop >/dev/null 2>&1 || true
        [ "${from_menu}" = "true" ] && ui_pause
        return 1
    }

    if [ "${SKIP_PROBE}" != "true" ]; then
        if has_default_route_family 4; then
            probe_family_connectivity 4
            rc4=$?
            if [ "${rc4}" -eq 1 ]; then
                if "${CTL_SCRIPT_PATH}" stop >/dev/null 2>&1; then
                    ui_error "重新应用后 IPv4 外网握手失败，已自动卸载出口 eBPF filter 防止断流！"
                else
                    ui_error "重新应用后 IPv4 外网握手失败，且自动卸载 eBPF filter 失败（规则可能仍在生效），请立即排查！"
                fi
                [ "${from_menu}" = "true" ] && ui_pause
                return 1
            elif [ "${rc4}" -eq 127 ]; then
                ui_warn "缺少 curl 与 timeout，已跳过 IPv4 握手复核。"
            fi
        fi
        if has_default_route_family 6; then
            probe_family_connectivity 6
            rc6=$?
            if [ "${rc6}" -eq 1 ]; then
                if "${CTL_SCRIPT_PATH}" stop >/dev/null 2>&1; then
                    ui_error "重新应用后 IPv6 外网握手失败，已自动卸载出口 eBPF filter 防止断流！"
                else
                    ui_error "重新应用后 IPv6 外网握手失败，且自动卸载 eBPF filter 失败（规则可能仍在生效），请立即排查！"
                fi
                [ "${from_menu}" = "true" ] && ui_pause
                return 1
            elif [ "${rc6}" -eq 127 ]; then
                ui_warn "缺少 curl 与 timeout，已跳过 IPv6 握手复核。"
            fi
        fi
    fi

    ui_ok "已重新应用并确认生效。"
    [ "${from_menu}" = "true" ] && ui_pause
    return 0
}

action_stop() {
    local from_menu="${1:-false}"
    local stop_ok=true devs="" dev=""

    ui_section "停止服务并临时卸载 eBPF filter"
    if check_command_exists systemctl && [ -f "${SYSTEMD_SERVICE_PATH}" ]; then
        if ! systemctl stop tcp-fp-macos.service >/dev/null 2>&1; then
            ui_warn "systemctl stop tcp-fp-macos.service 返回非零，继续直接执行控制脚本清理。"
            if systemctl is-active --quiet tcp-fp-macos.service 2>/dev/null; then
                ui_error "tcp-fp-macos.service 仍处于 active 状态。"
                stop_ok=false
            fi
        fi
    fi
    if [ -x "${CTL_SCRIPT_PATH}" ]; then
        if ! "${CTL_SCRIPT_PATH}" stop; then
            stop_ok=false
        fi
    fi

    devs="$(detect_default_egress_devs)"
    while IFS= read -r dev; do
        [ -n "${dev}" ] || continue
        if is_ebpf_attached_on_dev "${dev}"; then
            ui_error "网卡 ${dev} 上仍检测到 tcp_fp_macos eBPF filter，卸载未完成。"
            stop_ok=false
        fi
    done <<< "${devs}"

    if [ "${stop_ok}" = "true" ]; then
        ui_ok "已卸载出口 eBPF filter（文件与 systemd 配置已保留，可随时重新应用）。"
    else
        ui_error "停止或卸载 eBPF filter 失败，请运行 status 检查残留规则。"
    fi
    [ "${from_menu}" = "true" ] && ui_pause
    [ "${stop_ok}" = "true" ]
}

action_status() {
    local from_menu="${1:-false}"
    local devs="" dev=""

    ui_section "运行状态概览"
    ui_kv "服务状态" "$(get_service_state)"
    ui_kv "eBPF 挂载状态" "$(get_ebpf_attach_summary)"
    ui_kv "tc filter 槽位" "egress pref ${TC_FILTER_PRIO} handle ${TC_FILTER_HANDLE}"
    ui_kv "推导 WScale" "$(get_current_wscale)"
    ui_kv "rmem_max" "$(sysctl -n net.core.rmem_max 2>/dev/null || echo unknown)"
    ui_kv "tcp_rmem" "$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null || echo unknown)"
    ui_kv "tcp_ecn" "$(sysctl -n net.ipv4.tcp_ecn 2>/dev/null || echo unknown)"
    ui_kv "tcp_fastopen" "$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo unknown)"
    ui_kv "字节码文件" "$( [ -f "${INSTALLED_OBJ_PATH}" ] && echo "${INSTALLED_OBJ_PATH}" || echo missing )"

    devs="$(detect_default_egress_devs)"
    if [ -n "${devs}" ]; then
        ui_section "默认出口网卡与 tc egress 详情"
        while IFS= read -r dev; do
            [ -n "${dev}" ] || continue
            ui_info "网卡 ${dev}（arphrd=$(get_iface_arphrd_type "${dev}")）"
            ui_blank
            tc filter show dev "${dev}" egress 2>/dev/null || true
        done <<< "${devs}"
    fi

    [ "${from_menu}" = "true" ] && ui_pause
    return 0
}

action_verify() {
    local from_menu="${1:-false}"
    local devs="" dev="" ok_all=true rc4=127 rc6=127

    ui_section "校验 sysctl 与 eBPF 挂载"
    if verify_sysctl_runtime; then
        ui_ok "sysctl 参数校验通过（原生 WScale=6, ECN=0, tcp_fastopen=${TARGET_TCP_FASTOPEN}）。"
    else
        ok_all=false
    fi

    devs="$(detect_default_egress_devs)"
    if [ -z "${devs}" ]; then
        ui_error "未检测到默认出口网卡。"
        ok_all=false
    else
        while IFS= read -r dev; do
            [ -n "${dev}" ] || continue
            if is_ebpf_attached_on_dev "${dev}"; then
                ui_ok "网卡 ${dev} 已挂载 tcp_fp_macos eBPF filter。"
            else
                ui_error "网卡 ${dev} 未检测到 tcp_fp_macos eBPF filter。"
                ok_all=false
            fi
        done <<< "${devs}"
    fi

    if describe_missing_verify_deps >/dev/null; then
        # 菜单路径询问确认，CLI 路径仅在显式 --yes 时自动补齐；默认只读 verify 不改动系统包
        if [ "${from_menu}" = "true" ] || [ "${ASSUME_YES}" = "true" ]; then
            ui_section "检查并补齐验证依赖"
            ensure_verify_dependencies "${from_menu}" || true
        fi
    fi

    ui_section "校验双栈外网 TCP 握手"
    if has_default_route_family 4; then
        probe_family_connectivity 4
        rc4=$?
        if [ "${rc4}" -eq 0 ]; then
            ui_ok "IPv4 外网 HTTPS/TCP 握手成功。"
        elif [ "${rc4}" -eq 127 ]; then
            ui_warn "缺少 curl 与 timeout，无法执行 IPv4 握手自动探测（验证降级）。"
        else
            ui_error "IPv4 外网 HTTPS/TCP 握手失败。"
            ok_all=false
        fi
    else
        ui_info "未配置 IPv4 默认路由，跳过 IPv4 握手测试。"
    fi

    if has_default_route_family 6; then
        probe_family_connectivity 6
        rc6=$?
        if [ "${rc6}" -eq 0 ]; then
            ui_ok "IPv6 外网 HTTPS/TCP 握手成功。"
        elif [ "${rc6}" -eq 127 ]; then
            ui_warn "缺少 curl 与 timeout，无法执行 IPv6 握手自动探测（验证降级）。"
        else
            ui_error "IPv6 外网 HTTPS/TCP 握手失败。"
            ok_all=false
        fi
    else
        ui_info "未配置 IPv6 默认路由，跳过 IPv6 握手测试。"
    fi

    local missing_cap=""
    if has_default_route_family 4 || has_default_route_family 6; then
        ui_section "tcpdump 出站 SYN 实包抽样验证"
        if check_command_exists tcpdump && check_command_exists timeout; then
            if has_default_route_family 4; then
                capture_and_verify_syn_sample 4 "1.1.1.1" || ok_all=false
            fi
            if has_default_route_family 6; then
                capture_and_verify_syn_sample 6 "2606:4700:4700::1111" || ok_all=false
            fi
        else
            missing_cap="$(describe_missing_capture_deps || true)"
            ui_warn "缺少 ${missing_cap:-tcpdump/timeout}，已跳过本机实包抓包抽样（验证降级；可运行 verify --yes 或 install 自动补齐依赖，或经 Surge 访问 browserleaks.com/ip 核验）。"
        fi
    fi

    [ "${from_menu}" = "true" ] && ui_pause
    [ "${ok_all}" = "true" ]
}

action_uninstall() {
    local from_menu="${1:-false}"
    local rc=0 uninstall_ok=true recorded_devs=""

    if [ -f "${RUNTIME_DEVS_FILE}" ]; then
        recorded_devs="$(awk 'NF' "${RUNTIME_DEVS_FILE}" | paste -sd ', ' -)"
    fi

    ui_section "高风险操作确认"
    ui_warn "此操作将卸载 macOS TCP SYN 指纹对齐并清理以下对象："
    ui_kv "eBPF filter" "所有默认出口及已记录网卡（pref ${TC_FILTER_PRIO} handle ${TC_FILTER_HANDLE}）"
    ui_kv "运行时网卡记录" "${RUNTIME_DEVS_FILE}（已记录：${recorded_devs:-none}）"
    ui_kv "systemd 服务" "${SYSTEMD_SERVICE_PATH}"
    ui_kv "sysctl 调优" "${SYSCTL_DROPIN_PATH}（并恢复 ${SYSCTL_MAIN_CONF} 原注释行）"
    ui_kv "程序文件" "${INSTALL_LIB_DIR} 与 ${CTL_SCRIPT_PATH}"

    # 菜单路径必须通过 UNINSTALL token 确认，不受 menu --yes 绕过
    if [ "${from_menu}" = "true" ] || [ "${ASSUME_YES}" != "true" ]; then
        ui_blank
        ui_confirm_token "确认彻底卸载 TCP SYN 指纹对齐？" "UNINSTALL"
        rc=$?
        if [ "${rc}" -ne 0 ]; then
            ui_warn "已取消。"
            [ "${from_menu}" = "true" ] && ui_pause
            return 0
        fi
    fi

    ui_section "正在卸载"
    if check_command_exists systemctl && [ -f "${SYSTEMD_SERVICE_PATH}" ]; then
        if ! systemctl disable --now tcp-fp-macos.service >/dev/null 2>&1; then
            ui_warn "禁用或停止 tcp-fp-macos.service 返回非零，继续执行底层清理。"
            if systemctl is-active --quiet tcp-fp-macos.service 2>/dev/null; then
                ui_error "tcp-fp-macos.service 仍处于 active 状态。"
                uninstall_ok=false
            fi
        fi
    fi
    if [ -x "${CTL_SCRIPT_PATH}" ]; then
        if ! "${CTL_SCRIPT_PATH}" stop; then
            ui_error "卸载出口 eBPF filter 失败。"
            uninstall_ok=false
        fi
    fi

    rm -f "${SYSTEMD_SERVICE_PATH}" "${CTL_SCRIPT_PATH}" "${SYSCTL_DROPIN_PATH}" "${RUNTIME_DEVS_FILE}" || uninstall_ok=false
    rm -rf "${INSTALL_LIB_DIR}" || uninstall_ok=false
    if ! restore_sysctl_main_conf; then
        ui_error "恢复 ${SYSCTL_MAIN_CONF} 失败，请手动检查 ${BACKUP_DIR}/sysctl.conf.orig。"
        uninstall_ok=false
    fi

    if check_command_exists systemctl; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    if [ -f "${BACKUP_DIR}/runtime.sysctl.orig" ]; then
        if ! restore_runtime_sysctl_from_file "${BACKUP_DIR}/runtime.sysctl.orig"; then
            ui_error "恢复原始运行态 sysctl 失败，请手动检查 ${BACKUP_DIR}/runtime.sysctl.orig。"
            uninstall_ok=false
        fi
    else
        if ! sysctl --system >/dev/null 2>&1; then
            ui_error "sysctl --system 重新加载失败，请检查系统 sysctl 配置。"
            uninstall_ok=false
        fi
    fi

    if [ "${uninstall_ok}" = "true" ]; then
        # 恢复成功后清理基线快照，避免未来重新安装沿用过期基线
        if ! rm -f "${BACKUP_DIR}/runtime.sysctl.orig" "${BACKUP_DIR}/sysctl.conf.orig"; then
            ui_error "清理历史基线备份文件失败，请手动清理 ${BACKUP_DIR}。"
            uninstall_ok=false
        else
            rmdir "${BACKUP_DIR}" 2>/dev/null || true
        fi
    fi

    if [ "${uninstall_ok}" = "true" ]; then
        ui_ok "已彻底卸载 macOS TCP SYN 指纹对齐并恢复系统配置。"
    else
        ui_error "卸载过程中存在失败项，请按上方提示检查残留状态。"
    fi
    [ "${from_menu}" = "true" ] && ui_pause
    [ "${uninstall_ok}" = "true" ]
}

# ==============================================================================
# 主菜单与命令行解析
# ==============================================================================

show_main_menu() {
    local choice=""
    while true; do
        page_title
        ui_dim "$(build_status_line)"
        ui_blank
        ui_print "请选择操作："
        ui_blank
        ui_menu_item "1" "安装 / 覆盖安装并启用 macOS TCP SYN 指纹对齐"
        ui_menu_item "2" "查看当前运行状态、双栈网卡与 sysctl"
        ui_menu_item "3" "执行连通性与 TCP SYN 实包校验（缺失验证依赖时询问自动补齐）"
        ui_menu_item "4" "重新应用 eBPF 挂载与 sysctl"
        ui_menu_item "5" "停止服务并临时卸载 eBPF filter（保留文件）"
        ui_menu_item "6" "彻底卸载（移除服务、sysctl 与全部文件）"
        ui_menu_item "0" "退出"
        ui_blank
        ui_menu_footer
        ui_blank
        ui_read_menu_choice choice

        case "${choice}" in
            1) action_install true || true ;;
            2) action_status true || true ;;
            3) action_verify true || true ;;
            4) action_apply true || true ;;
            5) action_stop true || true ;;
            6) action_uninstall true || true ;;
            0)
                ui_blank
                ui_info "已退出。"
                return 0
                ;;
            q|Q)
                ui_warn "主菜单请使用 0 退出脚本。"
                ui_blank
                sleep 1
                ;;
            *)
                ui_error "无效选项，请重新输入。"
                ui_blank
                sleep 1
                ;;
        esac
    done
}

parse_arguments() {
    COMMAND="menu"
    CUSTOM_OBJ_PATH=""
    ASSUME_YES=false
    SKIP_PROBE=false

    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                COMMAND="help"
                shift
                ;;
            menu|install|apply|stop|status|verify|uninstall)
                COMMAND="$1"
                shift
                ;;
            --obj)
                shift
                if [ "$#" -eq 0 ]; then
                    ui_error "--obj 缺少文件路径参数。"
                    exit 1
                fi
                CUSTOM_OBJ_PATH="$1"
                shift
                ;;
            --yes|-y)
                ASSUME_YES=true
                shift
                ;;
            --skip-probe)
                SKIP_PROBE=true
                shift
                ;;
            *)
                ui_error "未知参数：$1"
                show_help
                exit 1
                ;;
        esac
    done
}

main() {
    ui_init_colors
    ui_init_prompt_input
    parse_arguments "$@"

    case "${COMMAND}" in
        help)
            show_help
            return 0
            ;;
        menu)
            require_root
            show_main_menu
            ;;
        install)
            require_root
            action_install false
            ;;
        apply)
            require_root
            action_apply false
            ;;
        stop)
            require_root
            action_stop false
            ;;
        status)
            require_root
            action_status false
            ;;
        verify)
            require_root
            action_verify false
            ;;
        uninstall)
            require_root
            action_uninstall false
            ;;
        *)
            ui_error "未知命令：${COMMAND}"
            return 1
            ;;
    esac
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]:-}" == "$0" ]]; then
    main "$@"
fi
