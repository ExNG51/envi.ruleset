#!/usr/bin/env bash
# ==============================================================================
# Snell Server 统一管理脚本
# ------------------------------------------------------------------------------
# 作用：
#   - 安装、更新、配置、查询 Snell Server。
#   - 支持 v4 / v5 / v6 安装与更新，默认安装 v6（armv7l 默认安装 v5）。
#   - 兼容安全接管旧配置路径与旧 systemd 服务名。
#   - 保持中文输出、清晰菜单、状态表格和低侵入系统修改。
#
# 使用：
#   chmod +x snell-manager.sh
#   sudo ./snell-manager.sh
#   sudo ./snell-manager.sh install
# ==============================================================================

set +e
set -uo pipefail

SCRIPT_VERSION="2026.12.01-r14"
SNELL_V5_VERSION="5.0.1"
SNELL_V4_VERSION="4.1.1"
SNELL_V6_VERSION="6.0.0"
SNELL_MODE_DEFAULT="default"
SNELL_DNS_IP_PREFERENCE_DEFAULT="default"
SNELL_PORT_DEFAULT="16386"
SNELL_DNS_DEFAULT="1.1.1.1, 9.9.9.9"
SNELL_OBFS_HOST_DEFAULT="gateway.icloud.com"

SNELL_CONFIG_DIR="/etc/snell"
SNELL_CONFIG_FILE="${SNELL_CONFIG_DIR}/snell-server.conf"
OLD_SNELL_CONFIG_FILE="/etc/snell/config.conf"
OLD_SNELL_VERSION_FILE="/etc/snell/ver.txt"
SNELL_VERSION_FILE="${SNELL_CONFIG_DIR}/version.txt"
SNELL_BINARY_PATH="/usr/local/bin/snell-server"
SNELL_SERVICE_FILE="/etc/systemd/system/snell.service"
OLD_SNELL_SERVICE_FILE="/etc/systemd/system/snell-server.service"
SNELL_SYSCTL_FILE="/etc/sysctl.d/99-snell-network.conf"

UI_COLOR_RESET=""
UI_COLOR_RED=""
UI_COLOR_GREEN=""
UI_COLOR_YELLOW=""
UI_COLOR_BLUE=""
UI_COLOR_CYAN=""
UI_COLOR_BOLD=""
UI_COLOR_DIM=""
UI_TITLE_WIDTH=60
UI_KV_LABEL_WIDTH=18

PKG_MANAGER=""
ARCH=""
UI_PROMPT_FD=0
PROMPT_FD=0
UI_PAUSE_ENABLED=false
UI_MENU_CONTEXT=false
COMMAND="menu"
LEGACY_LISTEN=""
LEGACY_PORT=""
LEGACY_PSK=""
LEGACY_IPV6="false"
LEGACY_DNS="${SNELL_DNS_DEFAULT}"
LEGACY_OBFS="off"
LEGACY_OBFS_HOST=""
LEGACY_TFO="false"
LEGACY_PROTOCOL_VERSION="5"
LEGACY_MODE=""
LEGACY_DNS_IP_PREFERENCE=""
LEGACY_BINARY_VERSION="unknown"
LEGACY_SERVICE_STATE="inactive"
LEGACY_WAS_ACTIVE=false
UI_RETURN_TO_MENU=130
RETURN_TO_MENU="${UI_RETURN_TO_MENU}"
UNINSTALL_MODE_STANDARD="standard"
UNINSTALL_MODE_PURGE="purge"
readonly SCRIPT_VERSION SNELL_V5_VERSION SNELL_V4_VERSION \
         SNELL_V6_VERSION SNELL_MODE_DEFAULT SNELL_DNS_IP_PREFERENCE_DEFAULT \
         SNELL_PORT_DEFAULT SNELL_DNS_DEFAULT SNELL_OBFS_HOST_DEFAULT \
         UNINSTALL_MODE_STANDARD UNINSTALL_MODE_PURGE \
         UI_RETURN_TO_MENU RETURN_TO_MENU UI_TITLE_WIDTH UI_KV_LABEL_WIDTH

freeze_snell_paths() {
    readonly SNELL_CONFIG_DIR SNELL_CONFIG_FILE \
             OLD_SNELL_CONFIG_FILE OLD_SNELL_VERSION_FILE \
             SNELL_VERSION_FILE SNELL_BINARY_PATH \
             SNELL_SERVICE_FILE OLD_SNELL_SERVICE_FILE \
             SNELL_SYSCTL_FILE
}

ui_init_colors() {
    UI_COLOR_RESET='\033[0m'
    UI_COLOR_RED='\033[31m'
    UI_COLOR_GREEN='\033[32m'
    UI_COLOR_YELLOW='\033[33m'
    UI_COLOR_BLUE='\033[34m'
    UI_COLOR_CYAN='\033[36m'
    UI_COLOR_BOLD='\033[1m'
    UI_COLOR_DIM='\033[2m'

    if [[ -n "${NO_COLOR:-}" || "${TERM:-}" == "dumb" || ! -t 1 ]]; then
        UI_COLOR_RESET=""
        UI_COLOR_RED=""
        UI_COLOR_GREEN=""
        UI_COLOR_YELLOW=""
        UI_COLOR_BLUE=""
        UI_COLOR_CYAN=""
        UI_COLOR_BOLD=""
        UI_COLOR_DIM=""
    fi

    if [[ "${FORCE_COLOR:-}" == "1" ]]; then
        UI_COLOR_RESET='\033[0m'
        UI_COLOR_RED='\033[31m'
        UI_COLOR_GREEN='\033[32m'
        UI_COLOR_YELLOW='\033[33m'
        UI_COLOR_BLUE='\033[34m'
        UI_COLOR_CYAN='\033[36m'
        UI_COLOR_BOLD='\033[1m'
        UI_COLOR_DIM='\033[2m'
    fi
}

ui_init_prompt_input() {
    if [[ -r /dev/tty ]] && { exec 3</dev/tty; } 2>/dev/null; then
        UI_PROMPT_FD=3
    else
        UI_PROMPT_FD=0
    fi
    PROMPT_FD="${UI_PROMPT_FD}"
}

ui_info() { printf '%b\n' "${UI_COLOR_CYAN}[i]${UI_COLOR_RESET} $*"; }
ui_ok() { printf '%b\n' "${UI_COLOR_GREEN}[OK]${UI_COLOR_RESET} $*"; }
ui_warn() { printf '%b\n' "${UI_COLOR_YELLOW}[WARN]${UI_COLOR_RESET} $*" >&2; }
ui_error() { printf '%b\n' "${UI_COLOR_RED}[ERROR]${UI_COLOR_RESET} $*" >&2; }
ui_dim() { printf '%b\n' "${UI_COLOR_DIM}$*${UI_COLOR_RESET}"; }
ui_section() { printf '\n%b\n' "${UI_COLOR_BLUE}${UI_COLOR_BOLD}>>> $*${UI_COLOR_RESET}"; }
ui_print() { printf '%b\n' "$*"; }
ui_blank() { printf '\n'; }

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

ui_kv() {
    local label="$1" value="${2:-}" width padding
    width="$(ui_text_width "${label}")"
    padding=$((UI_KV_LABEL_WIDTH - width))
    ((padding < 1)) && padding=1
    printf '%s%*s%s\n' "${label}" "${padding}" "" "${value}"
}

ui_clear() {
    [[ -t 1 ]] && clear 2>/dev/null || true
}

ui_center_text() {
    local text="$1" width padding
    width="$(ui_text_width "${text}")"
    padding=$(((UI_TITLE_WIDTH - width) / 2))
    ((padding < 0)) && padding=0
    printf '%*s%s\n' "${padding}" "" "${text}"
}

ui_title() {
    local title="$1" version="${2:-}" border version_text=""
    border="$(printf '%*s' "${UI_TITLE_WIDTH}" '' | tr ' ' '=')"
    [[ -n "${version}" ]] && version_text="Version: ${version}"
    printf '%b' "${UI_COLOR_CYAN}${UI_COLOR_BOLD}"
    printf '%s\n' "${border}"
    ui_center_text "${title}"
    [[ -n "${version_text}" ]] && ui_center_text "${version_text}"
    printf '%s\n' "${border}"
    printf '%b' "${UI_COLOR_RESET}"
}

ui_render_title() {
    [[ "${UI_MENU_CONTEXT}" == "true" ]] && ui_clear
    ui_title "Snell Server 统一管理脚本" "${SCRIPT_VERSION}"
}

ui_menu_item() {
    local number="$1" label="$2"
    printf ' %2s. %s\n' "${number}" "${label}"
}

ui_read_raw() {
    local __target="$1" __prompt="$2" __value
    if ! IFS= read -r -u "${UI_PROMPT_FD}" -p "${__prompt}" __value; then
        printf '\n' >&2
        ui_error "无法读取交互式输入。请在交互式终端运行脚本。"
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

ui_read_secret_raw() {
    local __secret_target="$1" __secret_prompt="$2" __raw_value
    if ! IFS= read -r -s -u "${UI_PROMPT_FD}" -p "${__secret_prompt}" __raw_value; then
        printf '\n' >&2
        ui_error "无法读取密钥输入。"
        exit 1
    fi
    printf '\n'
    __raw_value="${__raw_value//$'\r'/}"
    printf -v "${__secret_target}" '%s' "${__raw_value}"
}

ui_read_secret_or_cancel() {
    local __target="$1" __prompt="$2" __secret_value
    ui_read_secret_raw __secret_value "${__prompt}"
    if ui_is_cancel "${__secret_value}"; then
        return "${UI_RETURN_TO_MENU}"
    fi
    printf -v "${__target}" '%s' "${__secret_value}"
}

ui_read_main_menu_choice() {
    local __target="$1"
    ui_read_raw "${__target}" "请输入选项编号（0 退出）： "
}

ui_read_submenu_choice() {
    local __target="$1"
    ui_read_raw "${__target}" "请输入选项编号（0 返回）： "
    if [[ "${!__target}" == "0" ]] || ui_is_cancel "${!__target}"; then
        return "${UI_RETURN_TO_MENU}"
    fi
}

ui_confirm() {
    local prompt="$1" default_answer="${2:-n}" answer label
    if [[ "${default_answer}" =~ ^[Yy]$ ]]; then
        label="Y/n"
        default_answer="y"
    else
        label="y/N"
        default_answer="n"
    fi

    while true; do
        ui_read_or_cancel answer "${prompt} [${label}，q 取消]: " || return "$?"
        answer="${answer:-${default_answer}}"
        case "${answer}" in
            y|Y|yes|YES|Yes) return 0 ;;
            n|N|no|NO|No) return 1 ;;
            *) ui_error "请输入 y、n 或 q。" ;;
        esac
    done
}

ui_confirm_or_default() {
    local prompt="$1" default_answer="${2:-n}" noninteractive="${3:-false}"
    if [[ "${noninteractive}" == "true" ]]; then
        [[ "${default_answer}" =~ ^[Yy]$ ]]
        return
    fi
    ui_confirm "${prompt}" "${default_answer}"
}

ui_confirm_or_yes() {
    local prompt="$1" default_answer="${2:-n}" assume_yes="${3:-false}"
    if [[ "${assume_yes}" == "true" ]]; then
        return 0
    fi
    ui_confirm "${prompt}" "${default_answer}"
}

ui_confirm_token() {
    local prompt="$1" token="$2" answer
    ui_read_raw answer "${prompt} 输入 ${token} 继续，或输入 q 取消： "
    ui_is_cancel "${answer}" && return "${UI_RETURN_TO_MENU}"
    [[ "${answer}" == "${token}" ]]
}

ui_pause() {
    local _
    [[ "${UI_PAUSE_ENABLED}" == "true" ]] || return 0
    printf '\n'
    ui_read_raw _ "按回车键继续..."
}

ui_run_menu_action() {
    local __action_name="$1" __rc=0 __previous_pause="${UI_PAUSE_ENABLED}"
    shift

    UI_PAUSE_ENABLED=true
    "$@" || __rc=$?
    UI_PAUSE_ENABLED="${__previous_pause}"
    case "${__rc}" in
        0) return 0 ;;
        "${UI_RETURN_TO_MENU}")
            ui_warn "${__action_name} 已取消，已返回上一级菜单。"
            return 0
            ;;
        *)
            ui_error "${__action_name} 执行失败，退出码：${__rc}。"
            ui_warn "脚本将保留在菜单中，请根据上方错误信息处理后重试。"
            return 0
            ;;
    esac
}

is_cancel_input() {
    case "${1:-}" in
        q|Q) return 0 ;;
        *) return 1 ;;
    esac
}

is_back_input() {
    [ "${1:-}" = "0" ]
}

ui_menu_footer() {
    ui_dim "主菜单：输入 0 退出脚本。子菜单：输入 0 返回上一级。"
    ui_dim "普通输入：输入 q 取消当前操作。"
}

show_help() {
    cat <<'EOF'
Snell Server 统一管理脚本

用法：
  sudo bash snell-manager.sh [command]

Commands:
  install      安装 / 覆盖安装 Snell Server
  view         查看当前配置和客户端连接信息
  config       修改 Snell 配置
  update       更新 Snell Server，支持指定版本更新
  service      启动 / 停止 / 重启服务
  validate     运行服务验证
  status       查看服务状态和日志提示
  tune         应用 / 更新网络优化
  takeover     检测 / 接管旧 Snell 服务与配置
  migrate      takeover 的兼容别名
  uninstall    卸载 Snell Server
  menu         打开交互式管理菜单（默认）

Options:
  -h, --help   显示帮助
EOF
}

init_prompt_input() {
    ui_init_prompt_input
}

read_prompt() {
    UI_PROMPT_FD="${PROMPT_FD}"
    ui_read_raw "$@"
}

read_secret() {
    UI_PROMPT_FD="${PROMPT_FD}"
    ui_read_secret_raw "$@"
}

read_prompt_or_cancel() {
    UI_PROMPT_FD="${PROMPT_FD}"
    ui_read_or_cancel "$@"
}

read_secret_or_cancel() {
    UI_PROMPT_FD="${PROMPT_FD}"
    ui_read_secret_or_cancel "$@"
}

read_menu_choice() {
    local __target="$1" __prompt="$2"
    read_prompt "${__target}" "${__prompt}"
    if is_cancel_input "${!__target}" || is_back_input "${!__target}"; then
        return "${RETURN_TO_MENU}"
    fi
}

pause_screen() {
    ui_pause
}

confirm_yes_no() {
    ui_confirm "$@"
}

run_menu_action() {
    ui_run_menu_action "$@"
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        ui_error "请使用 root 权限运行：sudo $0"
        exit 1
    fi
}

check_command_exists() { command -v "$1" >/dev/null 2>&1; }

require_systemd() {
    if ! check_command_exists systemctl; then
        ui_error "当前系统未检测到 systemd，无法自动管理 Snell 服务。"
        exit 1
    fi
}

detect_package_manager() {
    if check_command_exists apk; then
        PKG_MANAGER="apk"
    elif check_command_exists apt-get; then
        PKG_MANAGER="apt"
    elif check_command_exists dnf; then
        PKG_MANAGER="dnf"
    elif check_command_exists yum; then
        PKG_MANAGER="yum"
    else
        ui_error "未找到受支持的包管理器（apk/apt/dnf/yum）。"
        exit 1
    fi
}

detect_architecture() {
    case "$(uname -m)" in
        x86_64|amd64) ARCH="amd64" ;;
        i386|i686) ARCH="i386" ;;
        aarch64|arm64) ARCH="aarch64" ;;
        armv7l|armv7) ARCH="armv7l" ;;
        *)
            ui_error "不支持的系统架构：$(uname -m)"
            exit 1
            ;;
    esac
}

architecture_supports_snell_v6() {
    case "${ARCH}" in
        amd64|i386|aarch64) return 0 ;;
        *) return 1 ;;
    esac
}

detect_system_info() {
    require_systemd
    detect_package_manager
    detect_architecture
}

install_packages() {
    [ "$#" -gt 0 ] || return 0
    case "${PKG_MANAGER}" in
        apk) apk add --no-cache "$@" >/dev/null || return 1 ;;
        apt)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update >/dev/null || return 1
            apt-get install -y "$@" >/dev/null || return 1
            ;;
        dnf) dnf install -y "$@" >/dev/null || return 1 ;;
        yum) yum install -y "$@" >/dev/null || return 1 ;;
    esac
}

ensure_snell_install_dependencies() {
    ui_section "检查基础依赖"
    case "${PKG_MANAGER}" in
        apk) install_packages curl openssl unzip ca-certificates iproute2 || return 1 ;;
        apt) install_packages curl openssl unzip ca-certificates iproute2 || return 1 ;;
        dnf|yum) install_packages curl openssl unzip ca-certificates iproute || return 1 ;;
        *)
            ui_error "未识别的包管理器：${PKG_MANAGER}"
            return 1
            ;;
    esac
    ui_ok "基础依赖已就绪。"
}

has_runtime_port_probe_tool() {
    check_command_exists ss || check_command_exists netstat
}

install_runtime_port_probe_dependency() {
    case "${PKG_MANAGER}" in
        apk) install_packages iproute2 || return 1 ;;
        apt) install_packages iproute2 || return 1 ;;
        dnf|yum) install_packages iproute || return 1 ;;
        *) return 1 ;;
    esac
}

ensure_snell_validation_dependencies() {
    if has_runtime_port_probe_tool; then
        return 0
    fi

    ui_warn "未检测到 ss/netstat，正在安装运行验证依赖。"

    if install_runtime_port_probe_dependency && has_runtime_port_probe_tool; then
        ui_ok "运行验证依赖已就绪。"
        return 0
    fi

    ui_warn "运行验证依赖未能自动就绪，将仅进行 systemd active 验证。"
    return 0
}

warn_missing_runtime_probe_tool_for_readonly() {
    if ! has_runtime_port_probe_tool; then
        ui_warn "未检测到 ss/netstat，端口监听验证将跳过；可在安装/更新/配置/接管动作中自动补齐 iproute2/iproute。"
        return 1
    fi

    return 0
}

normalize_version() {
    local version="$1"
    version="${version#v}"
    printf '%s' "${version}"
}

snell_major_version() {
    local version="$1"
    version="$(normalize_version "${version}")"
    printf '%s' "${version%%.*}"
}

validate_version() {
    [[ "$1" =~ ^v?[0-9]+(\.[0-9]+){1,2}([a-zA-Z0-9._-]+)?$ ]]
}

validate_port() {
    local port="$1"
    [[ "${port}" =~ ^[0-9]+$ ]] || return 1
    [ "${port}" -ge 1 ] && [ "${port}" -le 65535 ]
}

validate_single_line() {
    case "$1" in
        *$'\n'*|*$'\r'*) return 1 ;;
        *) return 0 ;;
    esac
}

validate_psk() {
    local psk="$1" protocol_version="${2:-}" psk_length
    validate_single_line "${psk}" || return 1
    [ -n "${psk}" ] || return 1
    if [ "${protocol_version}" = "6" ]; then
        local LC_ALL=C
        psk_length="${#psk}"
        [ "${psk_length}" -ge 12 ] && [ "${psk_length}" -le 255 ]
    else
        [ "${#psk}" -le 256 ]
    fi
}

validate_dns() {
    local dns="$1" dns_pattern='^[0-9A-Fa-f:. ,_-]+$'
    validate_single_line "${dns}" || return 1
    [[ "${dns}" =~ ${dns_pattern} ]] || return 1
    [[ "${dns}" =~ [0-9A-Fa-f] ]]
}

validate_boolean_value() {
    case "$1" in
        true|false) return 0 ;;
        *) return 1 ;;
    esac
}

validate_obfs_mode() {
    case "$1" in
        off|http|tls) return 0 ;;
        *) return 1 ;;
    esac
}

validate_obfs_host() {
    local host="$1"
    validate_single_line "${host}" || return 1
    [ -n "${host}" ] || return 1
    [ "${#host}" -le 253 ] || return 1
    [[ "${host}" =~ ^[A-Za-z0-9._-]+$ ]]
}

validate_snell_mode() {
    case "$1" in
        default|unshaped|unsafe-raw) return 0 ;;
        *) return 1 ;;
    esac
}

validate_dns_ip_preference() {
    case "$1" in
        default|prefer-ipv4|prefer-ipv6|ipv4-only|ipv6-only) return 0 ;;
        *) return 1 ;;
    esac
}

append_report_item() {
    local __var_name="$1" item="$2"
    local current_value="${!__var_name:-}"

    if [ -n "${current_value}" ]; then
        printf -v "${__var_name}" '%s\n%s' "${current_value}" "${item}"
    else
        printf -v "${__var_name}" '%s' "${item}"
    fi
}

append_report_item_once() {
    local __var_name="$1" item="$2"
    local current_value="${!__var_name:-}"

    if [ -n "${current_value}" ] && printf '%s\n' "${current_value}" | grep -Fqx -- "${item}"; then
        return 0
    fi

    append_report_item "${__var_name}" "${item}"
}

validate_protocol_version() {
    case "$1" in
        4|5|6) return 0 ;;
        *) return 1 ;;
    esac
}

is_port_in_use() {
    local port="$1"
    if check_command_exists ss; then
        ss -tuln 2>/dev/null | grep -qE "[:.]${port}[[:space:]]"
    elif check_command_exists netstat; then
        netstat -tuln 2>/dev/null | grep -qE "[:.]${port}[[:space:]]"
    else
        return 1
    fi
}

is_tcp_port_listening() {
    local port="$1"

    validate_port "${port}" || return 1

    if check_command_exists ss; then
        ss -H -ltn 2>/dev/null | awk -v expected_port="${port}" '
            function extract_port(listen_addr, parts, n) {
                n = split(listen_addr, parts, ":")
                if (n > 1 && parts[n] ~ /^[0-9]+$/) return parts[n]
                n = split(listen_addr, parts, ".")
                if (n > 1 && parts[n] ~ /^[0-9]+$/) return parts[n]
                return ""
            }
            {
                if (extract_port($4) == expected_port) {
                    found = 1
                }
            }
            END { exit found ? 0 : 1 }
        '
        return "$?"
    fi

    if check_command_exists netstat; then
        netstat -ltn 2>/dev/null | awk -v expected_port="${port}" '
            function extract_port(listen_addr, parts, n) {
                n = split(listen_addr, parts, ":")
                if (n > 1 && parts[n] ~ /^[0-9]+$/) return parts[n]
                n = split(listen_addr, parts, ".")
                if (n > 1 && parts[n] ~ /^[0-9]+$/) return parts[n]
                return ""
            }
            NR > 2 {
                if ($1 ~ /^tcp/ && extract_port($4) == expected_port) {
                    found = 1
                }
            }
            END { exit found ? 0 : 1 }
        ' && return 0

        netstat -an -p tcp 2>/dev/null | awk -v expected_port="${port}" '
            function extract_port(listen_addr, parts, n) {
                n = split(listen_addr, parts, ":")
                if (n > 1 && parts[n] ~ /^[0-9]+$/) return parts[n]
                n = split(listen_addr, parts, ".")
                if (n > 1 && parts[n] ~ /^[0-9]+$/) return parts[n]
                return ""
            }
            NR > 2 {
                if ($1 ~ /^tcp/ && $0 ~ /LISTEN/ && extract_port($4) == expected_port) {
                    found = 1
                }
            }
            END { exit found ? 0 : 1 }
        '
        return "$?"
    fi

    return 2
}

read_ini_value() {
    local key="$1" file="$2"
    [ -f "${file}" ] || return 1
    awk -v wanted_key="${key}" '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*;/ { next }
        /^[[:space:]]*$/ { next }
        /^[[:space:]]*\[/ {
            in_section = ($0 ~ /^[[:space:]]*\[snell-server\][[:space:]]*$/)
            next
        }
        in_section {
            pos = index($0, "=")
            if (pos == 0) next
            found_key = substr($0, 1, pos - 1)
            value = substr($0, pos + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", found_key)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            if (found_key == wanted_key) {
                found = 1
                print value
                exit
            }
        }
        END { exit found ? 0 : 1 }
    ' "${file}"
}

ensure_snell_listen_unchanged() {
    local config_file="$1" expected_listen="$2"
    if [ "${expected_listen}" != "$(read_ini_value listen "${config_file}" || true)" ]; then
        ui_error "操作期间监听配置已变更，已停止。请确认配置后重试。"
        [ "${UI_PAUSE_ENABLED}" != true ] || ui_pause
        return 1
    fi
}

parse_listen_value() {
    local __listen_value="$1" __port_target="${2:-}" __ipv6_target="${3:-}"
    local __listen_address __listen_host __listen_port __first_port="" __has_ipv6=false
    local -a __listen_addresses=()
    local IFS=','

    case "${__listen_value}" in
        ""|,*|*,) return 1 ;;
    esac

    read -r -a __listen_addresses <<< "${__listen_value}"
    [ "${#__listen_addresses[@]}" -gt 0 ] || return 1

    for __listen_address in "${__listen_addresses[@]}"; do
        __listen_address="${__listen_address#"${__listen_address%%[![:space:]]*}"}"
        __listen_address="${__listen_address%"${__listen_address##*[![:space:]]}"}"
        if [[ "${__listen_address}" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
            __listen_host="${BASH_REMATCH[1]}"
            __listen_port="${BASH_REMATCH[2]}"
            __has_ipv6=true
        elif [[ "${__listen_address}" =~ ^(.+):([0-9]+)$ ]]; then
            __listen_host="${BASH_REMATCH[1]}"
            __listen_port="${BASH_REMATCH[2]}"
            [[ "${__listen_host}" == *:* ]] && __has_ipv6=true
        else
            return 1
        fi
        validate_port "${__listen_port}" || return 1
        if [ -z "${__first_port}" ]; then
            __first_port="${__listen_port}"
        elif [ "${__first_port}" != "${__listen_port}" ]; then
            return 1
        fi
    done

    [ -z "${__port_target}" ] || printf -v "${__port_target}" '%s' "${__first_port}"
    [ -z "${__ipv6_target}" ] || printf -v "${__ipv6_target}" '%s' "${__has_ipv6}"
}

read_version_file() {
    local version_file="$1" version_value
    [ -f "${version_file}" ] || return 1
    version_value="$(sed 's/^v//' "${version_file}" | head -n 1)"
    validate_version "${version_value}" || return 1
    printf '%s' "${version_value}"
}

get_binary_reported_version() {
    local binary_path="${1:-${SNELL_BINARY_PATH}}" version_output
    [ -x "${binary_path}" ] || return 1
    version_output="$("${binary_path}" --version 2>/dev/null || true)"
    if [[ "${version_output}" =~ v?([0-9]+(\.[0-9]+){1,2}([a-zA-Z0-9._-]+)?) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

resolve_protocol_version() {
    local config_file="$1" version_file="$2" binary_path="$3"
    local config_version="" stored_version="" binary_version="" candidate major resolved=""

    config_version="$(read_ini_value "version" "${config_file}" || true)"
    stored_version="$(read_version_file "${version_file}" || true)"
    binary_version="$(get_binary_reported_version "${binary_path}" || true)"

    for candidate in "${config_version}" "${stored_version}" "${binary_version}"; do
        [ -n "${candidate}" ] || continue
        major="$(snell_major_version "${candidate}")"
        validate_protocol_version "${major}" || return 3
        if [ -z "${resolved}" ]; then
            resolved="${major}"
        elif [ "${resolved}" != "${major}" ]; then
            return 2
        fi
    done

    [ -n "${resolved}" ] || return 1
    printf '%s' "${resolved}"
}

get_config_port() {
    local listen parsed_port
    listen="$(read_ini_value "listen" "${SNELL_CONFIG_FILE}" || true)"
    [ -n "${listen}" ] || return 1
    parse_listen_value "${listen}" parsed_port || return 1
    printf '%s' "${parsed_port}"
}

get_config_psk() { read_ini_value "psk" "${SNELL_CONFIG_FILE}" || true; }
get_config_ipv6() {
    local listen parsed_ipv6 configured_ipv6
    listen="$(read_ini_value "listen" "${SNELL_CONFIG_FILE}" || true)"
    if [ -n "${listen}" ] && parse_listen_value "${listen}" "" parsed_ipv6; then
        printf '%s' "${parsed_ipv6}"
        return 0
    fi
    configured_ipv6="$(read_ini_value "ipv6" "${SNELL_CONFIG_FILE}" || true)"
    validate_boolean_value "${configured_ipv6}" || configured_ipv6=false
    printf '%s' "${configured_ipv6}"
}
get_config_dns() { read_ini_value "dns" "${SNELL_CONFIG_FILE}" || true; }
get_config_obfs() { read_ini_value "obfs" "${SNELL_CONFIG_FILE}" || echo "off"; }
get_config_obfs_host() { read_ini_value "obfs-host" "${SNELL_CONFIG_FILE}" || true; }
get_config_tfo() { read_ini_value "tfo" "${SNELL_CONFIG_FILE}" || echo "false"; }
get_config_protocol_version() {
    resolve_protocol_version "${SNELL_CONFIG_FILE}" "${SNELL_VERSION_FILE}" "${SNELL_BINARY_PATH}"
}
get_config_mode() { read_ini_value "mode" "${SNELL_CONFIG_FILE}" || echo "${SNELL_MODE_DEFAULT}"; }
get_config_dns_ip_preference() { read_ini_value "dns-ip-preference" "${SNELL_CONFIG_FILE}" || echo "${SNELL_DNS_IP_PREFERENCE_DEFAULT}"; }

get_installed_binary_version() {
    read_version_file "${SNELL_VERSION_FILE}" \
        || get_binary_reported_version "${SNELL_BINARY_PATH}" \
        || echo "unknown"
}

service_state() {
    if systemctl is-active --quiet snell 2>/dev/null; then
        echo "active"
    else
        echo "inactive"
    fi
}

build_status_line() {
    local state port version protocol legacy
    state="$(service_state)"
    port="$(get_config_port 2>/dev/null || echo "unknown")"
    version="$(get_installed_binary_version)"
    protocol="$(get_config_protocol_version 2>/dev/null || true)"
    protocol="${protocol:-unknown}"
    if [[ "${protocol}" =~ ^[0-9]+$ ]]; then
        protocol="v${protocol}"
    fi
    if has_legacy_layout; then
        legacy="yes"
    else
        legacy="no"
    fi

    printf 'Snell: %s | Port: %s | Version: %s | Protocol: %s | Legacy: %s' \
        "${state}" "${port}" "${version}" "${protocol}" "${legacy}"
}

backup_file() {
    local file_path="$1" backup_path
    [ -e "${file_path}" ] || return 0
    backup_path="${file_path}.bak.$(date +%Y%m%d_%H%M%S)"
    cp -a "${file_path}" "${backup_path}"
    ui_ok "已备份：${backup_path}"
}

backup_path_for_rollback() {
    local file_path="$1"
    [ -e "${file_path}" ] || return 0
    local backup_path
    backup_path="${file_path}.rollback.$(date +%Y%m%d_%H%M%S)"
    cp -a "${file_path}" "${backup_path}" || return 1
    printf '%s\n' "${backup_path}"
}

restore_path_for_rollback() {
    local backup_path="$1" target_path="$2"
    [ -n "${backup_path}" ] && [ -e "${backup_path}" ] || return 1
    cp -a "${backup_path}" "${target_path}"
}

has_current_snell_installation() {
    [ -f "${SNELL_BINARY_PATH}" ] \
        || [ -f "${SNELL_CONFIG_FILE}" ] \
        || [ -f "${SNELL_VERSION_FILE}" ] \
        || [ -f "${SNELL_SERVICE_FILE}" ]
}

backup_snell_installation_for_rollback() {
    local __binary_var="$1" __config_var="$2" __version_var="$3" __service_var="$4"
    local saved_binary_backup="" saved_config_backup="" saved_version_backup="" saved_service_backup=""

    saved_binary_backup="$(backup_path_for_rollback "${SNELL_BINARY_PATH}")" || return 1
    saved_config_backup="$(backup_path_for_rollback "${SNELL_CONFIG_FILE}")" || return 1
    saved_version_backup="$(backup_path_for_rollback "${SNELL_VERSION_FILE}")" || return 1
    saved_service_backup="$(backup_path_for_rollback "${SNELL_SERVICE_FILE}")" || return 1

    if [ -z "${saved_binary_backup}" ] && [ -z "${saved_config_backup}" ] && [ -z "${saved_version_backup}" ] && [ -z "${saved_service_backup}" ]; then
        return 1
    fi

    printf -v "${__binary_var}" '%s' "${saved_binary_backup}"
    printf -v "${__config_var}" '%s' "${saved_config_backup}"
    printf -v "${__version_var}" '%s' "${saved_version_backup}"
    printf -v "${__service_var}" '%s' "${saved_service_backup}"
}

rollback_snell_installation_change() {
    local binary_backup="$1" config_backup="$2" version_backup="$3" service_backup="$4"
    local rollback_failed=0

    ui_warn "操作失败，正在恢复旧 Snell 状态。"

    if [ -n "${binary_backup}" ]; then
        restore_path_for_rollback "${binary_backup}" "${SNELL_BINARY_PATH}" || {
            ui_error "旧二进制恢复失败：${binary_backup}"
            rollback_failed=1
        }
    elif [ -e "${SNELL_BINARY_PATH}" ]; then
        rm -f "${SNELL_BINARY_PATH}" 2>/dev/null || {
            ui_error "新二进制清理失败：${SNELL_BINARY_PATH}"
            rollback_failed=1
        }
    fi

    if [ -n "${config_backup}" ]; then
        restore_path_for_rollback "${config_backup}" "${SNELL_CONFIG_FILE}" || {
            ui_error "旧配置恢复失败：${config_backup}"
            rollback_failed=1
        }
    elif [ -e "${SNELL_CONFIG_FILE}" ]; then
        rm -f "${SNELL_CONFIG_FILE}" 2>/dev/null || {
            ui_error "新配置清理失败：${SNELL_CONFIG_FILE}"
            rollback_failed=1
        }
    fi

    if [ -n "${version_backup}" ]; then
        restore_path_for_rollback "${version_backup}" "${SNELL_VERSION_FILE}" || {
            ui_error "旧版本文件恢复失败：${version_backup}"
            rollback_failed=1
        }
    elif [ -e "${SNELL_VERSION_FILE}" ]; then
        rm -f "${SNELL_VERSION_FILE}" 2>/dev/null || {
            ui_error "新版本文件清理失败：${SNELL_VERSION_FILE}"
            rollback_failed=1
        }
    fi

    if [ -n "${service_backup}" ]; then
        restore_path_for_rollback "${service_backup}" "${SNELL_SERVICE_FILE}" || {
            ui_error "旧 systemd service 恢复失败：${service_backup}"
            rollback_failed=1
        }
    elif [ -e "${SNELL_SERVICE_FILE}" ]; then
        rm -f "${SNELL_SERVICE_FILE}" 2>/dev/null || {
            ui_error "新 systemd service 清理失败：${SNELL_SERVICE_FILE}"
            rollback_failed=1
        }
    fi

    rm -f "${SNELL_BINARY_PATH}.new" 2>/dev/null || true
    systemctl daemon-reload >/dev/null 2>&1 || true

    if [ -n "${service_backup}" ] || [ -f "${SNELL_SERVICE_FILE}" ]; then
        if systemctl restart snell >/dev/null 2>&1 && systemctl is-active --quiet snell 2>/dev/null; then
            ui_ok "旧 Snell 服务已恢复运行。"
        else
            ui_error "旧 Snell 服务未能自动恢复，请立即手动检查。"
            ui_warn "建议执行："
            ui_print "journalctl -u snell -n 80 --no-pager"
            ui_print "systemctl status snell --no-pager"
            ui_print "systemctl restart snell"
            return 1
        fi
    fi

    if [ "${rollback_failed}" -ne 0 ]; then
        ui_error "旧 Snell 状态未完全恢复，请根据上方错误信息手动检查。"
        return 1
    fi

    return 0
}

cleanup_failed_fresh_snell_installation() {
    local residual_items=""

    ui_warn "全新安装未完成，正在清理本次创建的不完整对象。"

    if systemctl disable --now snell >/dev/null 2>&1; then
        ui_ok "新 snell 服务已停止并取消启用。"
    elif systemctl is-active --quiet snell 2>/dev/null \
        || systemctl is-enabled --quiet snell 2>/dev/null; then
        ui_warn "新 snell 服务停止 / disable 失败。"
        append_report_item_once residual_items "systemctl disable --now snell"
    else
        ui_dim "未发现 active/enabled 的新 snell 服务。"
    fi

    remove_file_with_report "${SNELL_SERVICE_FILE}" residual_items
    remove_file_with_report "${SNELL_BINARY_PATH}" residual_items
    remove_file_with_report "${SNELL_BINARY_PATH}.new" residual_items
    remove_file_with_report "${SNELL_CONFIG_FILE}" residual_items
    remove_file_with_report "${SNELL_VERSION_FILE}" residual_items

    if [ -d "${SNELL_CONFIG_DIR}" ]; then
        if find "${SNELL_CONFIG_DIR}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null | grep -q .; then
            ui_dim "配置目录非空，已保留：${SNELL_CONFIG_DIR}"
        else
            if rmdir "${SNELL_CONFIG_DIR}" 2>/dev/null; then
                ui_ok "空配置目录已删除：${SNELL_CONFIG_DIR}"
            else
                ui_warn "空配置目录删除失败：${SNELL_CONFIG_DIR}"
                append_report_item_once residual_items "rmdir '${SNELL_CONFIG_DIR}'"
            fi
        fi
    fi

    reload_systemd_with_report residual_items

    if [ -n "${residual_items}" ]; then
        ui_warn "全新安装失败清理后仍有残留，请按需手动处理："
        while IFS= read -r item; do
            [ -n "${item}" ] && ui_print "${item}"
        done <<< "${residual_items}"
    else
        ui_ok "全新安装失败残留已清理。"
    fi

    ui_warn "如需重新安装，请再次运行安装菜单。"
}

handle_snell_install_failure() {
    local reason="$1" is_overwrite_install="$2" binary_backup="$3" config_backup="$4" version_backup="$5" service_backup="$6"

    ui_error "${reason}"

    if [ "${is_overwrite_install}" = "true" ]; then
        rollback_snell_installation_change \
            "${binary_backup}" \
            "${config_backup}" \
            "${version_backup}" \
            "${service_backup}" || true
    else
        cleanup_failed_fresh_snell_installation
    fi

    pause_screen
    return 1
}

restore_snell_config_after_failed_change() {
    local config_backup="$1"

    ui_warn "配置修改失败，正在恢复旧 Snell 配置。"

    if ! restore_path_for_rollback "${config_backup}" "${SNELL_CONFIG_FILE}"; then
        ui_error "旧配置恢复失败：${config_backup} -> ${SNELL_CONFIG_FILE}"
        ui_warn "请手动检查："
        ui_print "cp -a '${config_backup}' '${SNELL_CONFIG_FILE}'"
        ui_print "systemctl restart snell"
        return 1
    fi

    if restart_snell_service; then
        ui_ok "旧配置已恢复，snell 服务已重新启动。"
        return 0
    fi

    ui_error "旧配置已恢复，但 snell 服务重启失败。"
    ui_warn "请手动检查："
    ui_print "journalctl -u snell -n 80 --no-pager"
    ui_print "systemctl status snell --no-pager"
    return 1
}

atomic_replace_file() {
    local target="$1" mode="$2" owner_group="${3:-}" tmp_file target_dir
    target_dir="$(dirname "${target}")"
    mkdir -p "${target_dir}" || return 1
    tmp_file="$(mktemp "${target_dir}/.$(basename "${target}").XXXXXX")" || return 1
    chmod "${mode}" "${tmp_file}" || { rm -f "${tmp_file}"; return 1; }
    if [ -n "${owner_group}" ]; then
        chown "${owner_group}" "${tmp_file}" || { rm -f "${tmp_file}"; return 1; }
    fi
    cat > "${tmp_file}" || { rm -f "${tmp_file}"; return 1; }
    mv -f "${tmp_file}" "${target}" || { rm -f "${tmp_file}"; return 1; }
}

has_legacy_layout() {
    [ -f "${OLD_SNELL_CONFIG_FILE}" ] || [ -f "${OLD_SNELL_SERVICE_FILE}" ]
}

legacy_service_state() {
    if systemctl is-active --quiet snell-server 2>/dev/null; then
        echo "active"
    else
        echo "inactive"
    fi
}

read_legacy_config() {
    local legacy_version_file="${OLD_SNELL_VERSION_FILE}"
    if [ ! -f "${OLD_SNELL_CONFIG_FILE}" ]; then
        ui_error "未找到旧配置：${OLD_SNELL_CONFIG_FILE}"
        return 1
    fi

    LEGACY_LISTEN="$(read_ini_value "listen" "${OLD_SNELL_CONFIG_FILE}" || true)"
    LEGACY_PSK="$(read_ini_value "psk" "${OLD_SNELL_CONFIG_FILE}" || true)"
    [ -n "${LEGACY_LISTEN}" ] || { ui_error "旧配置缺少 listen 字段。"; return 1; }
    [ -n "${LEGACY_PSK}" ] || { ui_error "旧配置缺少 psk 字段。"; return 1; }

    parse_listen_value "${LEGACY_LISTEN}" LEGACY_PORT LEGACY_IPV6 \
        || { ui_error "旧配置中的监听地址无效或使用了不同端口：${LEGACY_LISTEN}"; return 1; }

    LEGACY_DNS="$(read_ini_value "dns" "${OLD_SNELL_CONFIG_FILE}" || echo "${SNELL_DNS_DEFAULT}")"
    LEGACY_OBFS="$(read_ini_value "obfs" "${OLD_SNELL_CONFIG_FILE}" || echo "off")"
    LEGACY_OBFS_HOST="$(read_ini_value "obfs-host" "${OLD_SNELL_CONFIG_FILE}" || true)"
    LEGACY_TFO="$(read_ini_value "tfo" "${OLD_SNELL_CONFIG_FILE}" || echo "false")"
    if [ ! -f "${legacy_version_file}" ] && [ -f "${SNELL_VERSION_FILE}" ]; then
        legacy_version_file="${SNELL_VERSION_FILE}"
    fi
    if ! LEGACY_PROTOCOL_VERSION="$(resolve_protocol_version \
        "${OLD_SNELL_CONFIG_FILE}" \
        "${legacy_version_file}" \
        "${SNELL_BINARY_PATH}")"; then
        ui_error "无法确定旧配置使用的 Snell 协议版本，或版本来源互相冲突，已停止接管。"
        return 1
    fi
    if ! validate_psk "${LEGACY_PSK}" "${LEGACY_PROTOCOL_VERSION}"; then
        ui_error "旧配置中的 PSK 不符合 Snell v${LEGACY_PROTOCOL_VERSION} 要求，已停止接管。"
        return 1
    fi

    if [ "${LEGACY_PROTOCOL_VERSION}" = "6" ]; then
        LEGACY_OBFS="off"
        LEGACY_OBFS_HOST=""
        LEGACY_MODE="$(read_ini_value "mode" "${OLD_SNELL_CONFIG_FILE}" || echo "${SNELL_MODE_DEFAULT}")"
        LEGACY_DNS_IP_PREFERENCE="$(read_ini_value "dns-ip-preference" "${OLD_SNELL_CONFIG_FILE}" || echo "${SNELL_DNS_IP_PREFERENCE_DEFAULT}")"
    else
        LEGACY_MODE=""
        LEGACY_DNS_IP_PREFERENCE=""
        if [ "${LEGACY_OBFS}" != "off" ] && [ -z "${LEGACY_OBFS_HOST}" ]; then
            LEGACY_OBFS_HOST="${SNELL_OBFS_HOST_DEFAULT}"
        fi
    fi

    if [ -f "${OLD_SNELL_VERSION_FILE}" ]; then
        LEGACY_BINARY_VERSION="$(sed 's/^v//' "${OLD_SNELL_VERSION_FILE}" | head -n 1)"
    elif [ -f "${SNELL_VERSION_FILE}" ] || [ -x "${SNELL_BINARY_PATH}" ]; then
        LEGACY_BINARY_VERSION="$(get_installed_binary_version)"
    else
        LEGACY_BINARY_VERSION="unknown"
    fi

    LEGACY_SERVICE_STATE="$(legacy_service_state)"
    if systemctl is-active --quiet snell-server 2>/dev/null; then
        LEGACY_WAS_ACTIVE=true
    else
        LEGACY_WAS_ACTIVE=false
    fi
}

show_legacy_takeover_plan() {
    ui_section "接管计划"
    ui_warn "此操作将接管以下对象："
    ui_kv "旧服务状态" "${LEGACY_SERVICE_STATE}"
    ui_kv "旧监听端口" "${LEGACY_PORT}"
    ui_kv "协议版本" "${LEGACY_PROTOCOL_VERSION}"
    ui_kv "二进制版本" "${LEGACY_BINARY_VERSION}"
    ui_kv "IPv6" "${LEGACY_IPV6}"
    ui_kv "TFO" "${LEGACY_TFO}"
    ui_kv "obfs" "${LEGACY_OBFS}"
    if [ "${LEGACY_PROTOCOL_VERSION}" = "6" ]; then
        ui_kv "mode" "${LEGACY_MODE}"
        ui_kv "dns-ip-preference" "${LEGACY_DNS_IP_PREFERENCE}"
    fi
    ui_kv "新配置" "${SNELL_CONFIG_FILE}"
    ui_kv "新服务" "${SNELL_SERVICE_FILE}"
    ui_blank
    ui_print "旧配置和旧服务会在新服务验证成功后改名备份。"
    if [ "${LEGACY_WAS_ACTIVE}" = true ]; then
        ui_warn "接管会短暂停止旧 snell-server，再启动新 snell 服务。"
    fi
}

write_config_from_legacy() {
    ui_section "生成新配置与服务"
    write_snell_config \
        "${LEGACY_LISTEN}" \
        "${LEGACY_PSK}" \
        "${LEGACY_DNS:-${SNELL_DNS_DEFAULT}}" \
        "${LEGACY_OBFS:-off}" \
        "${LEGACY_OBFS_HOST:-}" \
        "${LEGACY_TFO:-false}" \
        "${LEGACY_PROTOCOL_VERSION:-5}" \
        "${LEGACY_MODE:-${SNELL_MODE_DEFAULT}}" \
        "${LEGACY_DNS_IP_PREFERENCE:-${SNELL_DNS_IP_PREFERENCE_DEFAULT}}" || return 1
    if [ -n "${LEGACY_BINARY_VERSION}" ] && [ "${LEGACY_BINARY_VERSION}" != "unknown" ]; then
        printf '%s\n' "${LEGACY_BINARY_VERSION}" | atomic_replace_file "${SNELL_VERSION_FILE}" 644 || return 1
    fi
    write_systemd_service || return 1
}

start_new_service_for_takeover() {
    ui_section "切换到新服务"
    systemctl stop snell >/dev/null 2>&1 || true
    if [ "${LEGACY_WAS_ACTIVE}" = true ]; then
        systemctl stop snell-server >/dev/null 2>&1 || true
    fi
    systemctl enable snell >/dev/null || return 1
    systemctl restart snell || return 1
}

verify_takeover() {
    local failed=0
    ui_section "验证新服务"

    ensure_snell_validation_dependencies

    if wait_for_snell_runtime_core "${LEGACY_PORT}"; then
        if has_runtime_port_probe_tool; then
            ui_ok "新 snell 服务 active，且 TCP ${LEGACY_PORT} 正在监听。"
        else
            ui_ok "新 snell 服务 active。"
        fi
    else
        ui_error "新 snell 服务未能通过 active + TCP ${LEGACY_PORT} 监听验证。"
        show_snell_runtime_failure_diagnostics "${LEGACY_PORT}"
        failed=1
    fi

    if [ -f "${SNELL_CONFIG_FILE}" ] && [ -f "${SNELL_SERVICE_FILE}" ]; then
        ui_ok "新配置与新服务文件存在。"
    else
        ui_error "新配置或新服务文件缺失。"
        failed=1
    fi

    [ "${failed}" -eq 0 ]
}

finalize_legacy_takeover() {
    local backup_suffix failed_items backup_path
    backup_suffix="$(date +%Y%m%d_%H%M%S)"
    failed_items=""
    ui_section "收敛旧服务"

    if systemctl disable snell-server >/dev/null 2>&1; then
        ui_ok "旧 snell-server 已设为 disabled。"
    else
        ui_warn "旧 snell-server disable 失败或服务不存在，请后续人工确认。"
        append_report_item failed_items "systemctl disable snell-server"
    fi

    if [ -f "${OLD_SNELL_SERVICE_FILE}" ]; then
        backup_path="${OLD_SNELL_SERVICE_FILE}.bak.${backup_suffix}"
        if mv "${OLD_SNELL_SERVICE_FILE}" "${backup_path}"; then
            ui_ok "旧服务文件已备份：${backup_path}"
        else
            ui_warn "旧服务文件备份失败：${OLD_SNELL_SERVICE_FILE}"
            append_report_item failed_items "mv '${OLD_SNELL_SERVICE_FILE}' '${backup_path}'"
        fi
    else
        ui_dim "未发现旧服务文件：${OLD_SNELL_SERVICE_FILE}"
    fi

    if [ -f "${OLD_SNELL_CONFIG_FILE}" ]; then
        backup_path="${OLD_SNELL_CONFIG_FILE}.bak.${backup_suffix}"
        if mv "${OLD_SNELL_CONFIG_FILE}" "${backup_path}"; then
            ui_ok "旧配置文件已备份：${backup_path}"
        else
            ui_warn "旧配置文件备份失败：${OLD_SNELL_CONFIG_FILE}"
            append_report_item failed_items "mv '${OLD_SNELL_CONFIG_FILE}' '${backup_path}'"
        fi
    else
        ui_dim "未发现旧配置文件：${OLD_SNELL_CONFIG_FILE}"
    fi

    if [ -f "${OLD_SNELL_VERSION_FILE}" ]; then
        backup_path="${OLD_SNELL_VERSION_FILE}.bak.${backup_suffix}"
        if mv "${OLD_SNELL_VERSION_FILE}" "${backup_path}"; then
            ui_ok "旧版本文件已备份：${backup_path}"
        else
            ui_warn "旧版本文件备份失败：${OLD_SNELL_VERSION_FILE}"
            append_report_item failed_items "mv '${OLD_SNELL_VERSION_FILE}' '${backup_path}'"
        fi
    else
        ui_dim "未发现旧版本文件：${OLD_SNELL_VERSION_FILE}"
    fi

    if systemctl daemon-reload >/dev/null 2>&1; then
        ui_ok "systemd daemon-reload 已完成。"
    else
        ui_warn "systemd daemon-reload 失败，请手动执行。"
        append_report_item failed_items "systemctl daemon-reload"
    fi

    ui_blank
    if [ -n "${failed_items}" ]; then
        ui_warn "新 snell 服务已接管并通过验证，但旧对象收敛存在残留。"
        ui_warn "请按需手动处理以下命令："
        while IFS= read -r item; do
            [ -n "${item}" ] && ui_print "${item}"
        done <<< "${failed_items}"
    else
        ui_ok "旧服务和旧配置已完成备份收敛，新 snell 服务已接管。"
    fi

    return 0
}

validate_legacy_service_recovery() {
    local failed=0

    if systemctl is-active --quiet snell-server 2>/dev/null; then
        ui_ok "旧 snell-server 服务 active。"
    else
        ui_error "旧 snell-server 服务不是 active。"
        failed=1
    fi

    if [ -n "${LEGACY_PORT:-}" ]; then
        if validate_port "${LEGACY_PORT}"; then
            if ! check_command_exists ss && ! check_command_exists netstat; then
                ui_warn "缺少 ss/netstat，跳过旧端口监听验证：${LEGACY_PORT}"
            elif is_tcp_port_listening "${LEGACY_PORT}"; then
                ui_ok "旧服务端口 TCP ${LEGACY_PORT} 已恢复监听。"
            else
                ui_error "旧 snell-server active 状态异常或 TCP ${LEGACY_PORT} 未监听。"
                failed=1
            fi
        else
            ui_warn "旧服务端口无效，跳过旧端口监听验证：${LEGACY_PORT}"
        fi
    else
        ui_warn "未获取到旧服务端口，跳过旧端口监听验证。"
    fi

    [ "${failed}" -eq 0 ]
}

cleanup_failed_new_snell_takeover() {
    local cleanup_failed=0

    ui_warn "正在清理失败的新 snell 接管残留。"
    ui_dim "Prepare 阶段失败，旧 snell-server 服务尚未被切换。"

    if systemctl disable --now snell >/dev/null 2>&1; then
        ui_ok "新 snell 服务已停止并取消启用。"
    else
        ui_warn "新 snell 服务停止 / disable 失败或不存在，请后续人工确认。"
        cleanup_failed=1
    fi

    if [ -f "${SNELL_SERVICE_FILE}" ]; then
        if rm -f "${SNELL_SERVICE_FILE}"; then
            ui_ok "新 snell service 文件已移除：${SNELL_SERVICE_FILE}"
        else
            ui_error "新 snell service 文件移除失败：${SNELL_SERVICE_FILE}"
            cleanup_failed=1
        fi
    else
        ui_dim "未发现新 snell service 文件：${SNELL_SERVICE_FILE}"
    fi

    if systemctl daemon-reload >/dev/null 2>&1; then
        ui_ok "systemd daemon-reload 已完成。"
    else
        ui_warn "systemd daemon-reload 失败，请手动执行。"
        cleanup_failed=1
    fi

    if [ "${cleanup_failed}" -ne 0 ]; then
        ui_warn "接管失败清理存在残留，请按需检查："
        ui_print "systemctl status snell --no-pager"
        ui_print "systemctl disable --now snell"
        ui_print "rm -f '${SNELL_SERVICE_FILE}'"
        ui_print "systemctl daemon-reload"
    else
        ui_ok "失败的新 snell 接管残留已清理。"
    fi

    return 0
}

rollback_legacy_takeover() {
    ui_section "接管失败，执行回滚"
    systemctl disable --now snell >/dev/null 2>&1 || true
    if [ "${LEGACY_WAS_ACTIVE}" = true ] && [ -f "${OLD_SNELL_SERVICE_FILE}" ]; then
        if systemctl daemon-reload >/dev/null 2>&1; then
            ui_ok "systemd daemon-reload 已完成。"
        else
            ui_warn "systemd daemon-reload 失败，请手动执行后再检查旧服务。"
        fi
        if systemctl start snell-server >/dev/null 2>&1; then
            ui_ok "已尝试启动旧 snell-server 服务。"
        else
            ui_warn "旧 snell-server 启动命令返回失败，继续检查恢复状态。"
        fi
        if validate_legacy_service_recovery; then
            ui_ok "旧 snell-server 服务已恢复运行。"
        else
            ui_error "旧 snell-server 服务未能完整恢复，请立即手动检查。"
            ui_warn "建议执行："
            ui_print "journalctl -u snell-server -n 80 --no-pager"
            ui_print "systemctl status snell-server --no-pager"
            ui_print "systemctl restart snell-server"
        fi
    elif [ "${LEGACY_WAS_ACTIVE}" = true ]; then
        ui_error "旧 snell-server 服务文件缺失，无法自动恢复。"
        ui_warn "建议执行："
        ui_print "journalctl -u snell-server -n 80 --no-pager"
        ui_print "systemctl status snell-server --no-pager"
    else
        ui_warn "旧服务原本不是 active，已停止新 snell 服务。"
    fi

    ui_warn "新 snell 服务日志摘要："
    journalctl -u snell -n 40 --no-pager 2>/dev/null || true
    ui_warn "旧 snell-server 服务日志摘要："
    journalctl -u snell-server -n 40 --no-pager 2>/dev/null || true
}

run_legacy_takeover() {
    ui_render_title
    ui_section "检测 / 接管旧 Snell 服务与配置"
    if ! has_legacy_layout; then
        ui_ok "未发现旧配置路径或旧服务文件。"
        pause_screen
        return
    fi

    read_legacy_config || { pause_screen; return 1; }
    show_legacy_takeover_plan
    ui_blank
    ui_confirm_token "确认接管旧 Snell？" "TAKEOVER" || { ui_warn "已取消接管。"; pause_screen; return 0; }

    ensure_snell_install_dependencies || {
        ui_error "依赖安装失败，未执行接管。"
        pause_screen
        return 1
    }
    ensure_snell_listen_unchanged "${OLD_SNELL_CONFIG_FILE}" "${LEGACY_LISTEN}" || return 1
    write_config_from_legacy || {
        ui_error "新配置或服务文件生成失败，未切换旧服务。"
        cleanup_failed_new_snell_takeover
        pause_screen
        return 1
    }
    if ! start_new_service_for_takeover; then
        rollback_legacy_takeover
        pause_screen
        return 1
    fi
    if ! verify_takeover; then
        rollback_legacy_takeover
        pause_screen
        return 1
    fi

    finalize_legacy_takeover
    ui_ok "旧 Snell 主服务已安全接管到 snell.service。"
    show_client_config false
    pause_screen
}

choose_snell_version() {
    local var_name="$1" choice selected_version default_choice=2
    if ! architecture_supports_snell_v6; then
        default_choice=1
    fi
    ui_print "请选择 Snell Server 版本："
    ui_blank
    ui_menu_item 1 "v${SNELL_V5_VERSION}（v5）"
    ui_menu_item 2 "v${SNELL_V6_VERSION}（v6）"
    ui_menu_item 3 "v${SNELL_V4_VERSION}（v4）"
    ui_menu_item 4 "手动输入版本号"
    ui_menu_item 0 "返回上一级"
    while true; do
        ui_blank
        read_menu_choice choice "请输入选项编号（默认 ${default_choice}，回车使用默认值，0 返回，q 取消）： " || return "$?"
        choice="${choice:-${default_choice}}"
        case "${choice}" in
            1) printf -v "${var_name}" '%s' "${SNELL_V5_VERSION}"; return 0 ;;
            2)
                if ! architecture_supports_snell_v6; then
                    ui_error "Snell v6 不支持 ${ARCH} 架构（仅 amd64/i386/aarch64）。"
                    continue
                fi
                printf -v "${var_name}" '%s' "${SNELL_V6_VERSION}"; return 0 ;;
            3) printf -v "${var_name}" '%s' "${SNELL_V4_VERSION}"; return 0 ;;
            4)
                ui_blank
                read_prompt_or_cancel selected_version "请输入版本号（例如 5.0.1，q 取消）： " || return "$?"
                selected_version="$(normalize_version "${selected_version}")"
                validate_version "${selected_version}" || { ui_error "版本号格式无效。"; continue; }
                printf -v "${var_name}" '%s' "${selected_version}"
                return 0
                ;;
            *) ui_error "无效选项，请输入 1、2、3 或 4。" ;;
        esac
    done
}

choose_update_version() {
    local var_name="$1" current_version choice target_input current_major
    current_version="$(get_installed_binary_version)"
    current_major="$(get_config_protocol_version)"

    ui_print "请选择更新目标："
    ui_blank
    ui_menu_item 1 "更新到默认稳定版本 v${SNELL_V5_VERSION}（v5）"
    ui_menu_item 2 "更新到 v6 版本 v${SNELL_V6_VERSION}"
    ui_menu_item 3 "指定版本更新"
    if [ "${current_major}" = "4" ]; then
        ui_menu_item 4 "从 v4 升级到 v5 默认稳定版本"
    fi
    ui_menu_item 0 "返回上一级"
    ui_blank
    ui_dim "当前二进制版本：${current_version}；配置协议版本：${current_major:-未知}"

    while true; do
        ui_blank
        read_menu_choice choice "请输入选项编号（默认 1，回车使用默认值，0 返回，q 取消）： " || return "$?"
        choice="${choice:-1}"
        case "${choice}" in
            1) printf -v "${var_name}" '%s' "${SNELL_V5_VERSION}"; return 0 ;;
            2)
                if ! architecture_supports_snell_v6; then
                    ui_error "Snell v6 不支持 ${ARCH} 架构（仅 amd64/i386/aarch64）。"
                    continue
                fi
                printf -v "${var_name}" '%s' "${SNELL_V6_VERSION}"; return 0 ;;
            3)
                ui_blank
                read_prompt_or_cancel target_input "请输入目标版本号（例如 5.0.1，q 取消）： " || return "$?"
                target_input="$(normalize_version "${target_input}")"
                validate_version "${target_input}" || { ui_error "版本号格式无效。"; continue; }
                printf -v "${var_name}" '%s' "${target_input}"
                return 0
                ;;
            4)
                if [ "${current_major}" = "4" ]; then
                    printf -v "${var_name}" '%s' "${SNELL_V5_VERSION}"
                    return 0
                fi
                ui_error "当前配置不是 v4，不能使用该选项。"
                ;;
            *) ui_error "无效选项，请重新输入。" ;;
        esac
    done
}

prompt_port() {
    local var_name="$1" default_port="$2" value
    while true; do
        ui_blank
        read_prompt_or_cancel value "请输入 Snell 监听端口（默认 ${default_port}，回车使用默认值，q 取消）： " || return "$?"
        value="${value:-${default_port}}"
        validate_port "${value}" || { ui_error "端口格式无效，请输入 1-65535 之间的数字。"; continue; }
        if is_port_in_use "${value}" && [ "${value}" != "$(get_config_port 2>/dev/null || true)" ]; then
            ui_error "端口 ${value} 已被占用，请更换。"
            continue
        fi
        printf -v "${var_name}" '%s' "${value}"
        return 0
    done
}

prompt_psk() {
    local var_name="$1" current_value="${2:-}" protocol_version="${3:-}" psk_value confirm_rc
    if [ -n "${current_value}" ]; then
        if validate_psk "${current_value}" "${protocol_version}"; then
            ui_blank
            confirm_yes_no "是否修改 PSK？" "n"
            confirm_rc=$?
            case "${confirm_rc}" in
                0) ;;
                1) printf -v "${var_name}" '%s' "${current_value}"; return 0 ;;
                "${RETURN_TO_MENU}") return "${RETURN_TO_MENU}" ;;
                *) return "${confirm_rc}" ;;
            esac
        else
            ui_warn "当前 PSK 不符合 Snell v${protocol_version} 要求，必须重新生成或输入。"
        fi
    fi

    ui_blank
    confirm_yes_no "是否自动生成 PSK？" "y"
    confirm_rc=$?
    case "${confirm_rc}" in
        0)
            psk_value="$(openssl rand -base64 18)"
            ui_ok "已自动生成随机 PSK。"
            ;;
        1)
        while true; do
            ui_blank
            read_secret_or_cancel psk_value "请输入 Snell PSK（q 取消）： " || return "$?"
            validate_psk "${psk_value}" "${protocol_version}" && break
            if [ "${protocol_version}" = "6" ]; then
                ui_error "Snell v6 PSK 必须为 12–255 字节，且不能包含换行。"
            else
                ui_error "PSK 不能为空、不能包含换行，且长度不能超过 256 个字符。"
            fi
        done
            ;;
        "${RETURN_TO_MENU}") return "${RETURN_TO_MENU}" ;;
        *) return "${confirm_rc}" ;;
    esac
    printf -v "${var_name}" '%s' "${psk_value}"
}

prompt_boolean() {
    local var_name="$1" prompt_text="$2" default_value="${3:-false}" confirm_rc
    ui_blank
    if confirm_yes_no "${prompt_text}" "$( [ "${default_value}" = "true" ] && echo y || echo n )"; then
        printf -v "${var_name}" '%s' "true"
    else
        confirm_rc=$?
        if [ "${confirm_rc}" -eq "${RETURN_TO_MENU}" ]; then
            return "${RETURN_TO_MENU}"
        fi
        printf -v "${var_name}" '%s' "false"
    fi
}

prompt_dns() {
    local var_name="$1" default_dns="$2" value
    ui_blank
    read_prompt_or_cancel value "请输入 DNS（默认 ${default_dns}，回车使用默认值，q 取消）： " || return "$?"
    value="${value:-${default_dns}}"
    validate_dns "${value}" || { ui_error "DNS 只能包含 IP、逗号、空格、点、冒号、下划线和短横线。"; return 1; }
    printf -v "${var_name}" '%s' "${value}"
}

prompt_obfs() {
    local obfs_var="$1" host_var="$2" current_obfs="${3:-off}" current_host="${4:-}" choice obfs_host_value
    ui_print "请选择 obfs 设置："
    ui_blank
    ui_menu_item 1 "off"
    ui_menu_item 2 "http"
    ui_menu_item 3 "tls"
    ui_menu_item 0 "返回上一级"
    while true; do
        ui_blank
        read_menu_choice choice "请输入选项编号（当前 ${current_obfs:-off}，回车保持当前值，0 返回，q 取消）： " || return "$?"
        if [ -z "${choice}" ]; then
            printf -v "${obfs_var}" '%s' "${current_obfs:-off}"
            printf -v "${host_var}" '%s' "${current_host:-}"
            return 0
        fi
        case "${choice}" in
            1) printf -v "${obfs_var}" '%s' "off"; printf -v "${host_var}" '%s' ""; return 0 ;;
            2) printf -v "${obfs_var}" '%s' "http"; break ;;
            3) printf -v "${obfs_var}" '%s' "tls"; break ;;
            *) ui_error "无效选项，请输入 1、2 或 3。" ;;
        esac
    done
    validate_obfs_mode "${!obfs_var}" || { ui_error "obfs 只能是 off、http 或 tls。"; return 1; }
    ui_blank
    read_prompt_or_cancel obfs_host_value "请输入 obfs-host（默认 ${current_host:-${SNELL_OBFS_HOST_DEFAULT}}，回车使用默认值，q 取消）： " || return "$?"
    obfs_host_value="${obfs_host_value:-${current_host:-${SNELL_OBFS_HOST_DEFAULT}}}"
    validate_obfs_host "${obfs_host_value}" || { ui_error "obfs-host 只能包含字母、数字、点、下划线和短横线，长度不能超过 253。"; return 1; }
    printf -v "${host_var}" '%s' "${obfs_host_value}"
}

prompt_mode() {
    local var_name="$1" current_value="${2:-${SNELL_MODE_DEFAULT}}" choice
    ui_print "请选择 Snell v6 mode 设置："
    ui_blank
    ui_menu_item 1 "default（默认：混淆 + AES 加密）"
    ui_menu_item 2 "unshaped（禁用混淆仅 AES，吞吐 +10%，等效 v3）"
    ui_menu_item 3 "unsafe-raw（禁用加密和混淆，仅限安全网络环境）"
    ui_menu_item 0 "返回上一级"
    while true; do
        ui_blank
        read_menu_choice choice "请输入选项编号（当前 ${current_value}，回车保持当前值，0 返回，q 取消）： " || return "$?"
        if [ -z "${choice}" ]; then
            printf -v "${var_name}" '%s' "${current_value}"
            return 0
        fi
        case "${choice}" in
            1) printf -v "${var_name}" '%s' "default"; return 0 ;;
            2) printf -v "${var_name}" '%s' "unshaped"; return 0 ;;
            3) printf -v "${var_name}" '%s' "unsafe-raw"; return 0 ;;
            *) ui_error "无效选项，请输入 1、2 或 3。" ;;
        esac
    done
}

prompt_dns_ip_preference() {
    local var_name="$1" current_value="${2:-${SNELL_DNS_IP_PREFERENCE_DEFAULT}}" choice
    ui_print "请选择 dns-ip-preference 设置："
    ui_blank
    ui_menu_item 1 "default（默认）"
    ui_menu_item 2 "prefer-ipv4（优先 IPv4）"
    ui_menu_item 3 "prefer-ipv6（优先 IPv6）"
    ui_menu_item 4 "ipv4-only（仅 IPv4）"
    ui_menu_item 5 "ipv6-only（仅 IPv6）"
    ui_menu_item 0 "返回上一级"
    while true; do
        ui_blank
        read_menu_choice choice "请输入选项编号（当前 ${current_value}，回车保持当前值，0 返回，q 取消）： " || return "$?"
        if [ -z "${choice}" ]; then
            printf -v "${var_name}" '%s' "${current_value}"
            return 0
        fi
        case "${choice}" in
            1) printf -v "${var_name}" '%s' "default"; return 0 ;;
            2) printf -v "${var_name}" '%s' "prefer-ipv4"; return 0 ;;
            3) printf -v "${var_name}" '%s' "prefer-ipv6"; return 0 ;;
            4) printf -v "${var_name}" '%s' "ipv4-only"; return 0 ;;
            5) printf -v "${var_name}" '%s' "ipv6-only"; return 0 ;;
            *) ui_error "无效选项，请输入 1 到 5。" ;;
        esac
    done
}

show_config_change_summary() {
    local title="$1" version_label="$2" port="$3" ipv6="$4" dns="$5" tfo="$6" obfs="$7" obfs_host="$8"
    local protocol_version="${9:-}" mode="${10:-}" dns_ip_preference="${11:-}"
    ui_section "${title}"
    if [ -n "${version_label}" ]; then
        ui_kv "版本" "${version_label}"
    fi
    ui_kv "监听端口" "${port}"
    ui_kv "IPv6" "${ipv6}"
    ui_kv "DNS" "${dns}"
    ui_kv "TFO" "${tfo}"
    ui_kv "obfs" "${obfs}"
    if [ "${obfs}" != "off" ]; then
        ui_kv "obfs-host" "${obfs_host}"
    fi
    if [ "${protocol_version}" = "6" ]; then
        ui_kv "mode" "${mode}"
        ui_kv "dns-ip-preference" "${dns_ip_preference}"
    fi
    ui_blank
    ui_warn "确认后将写入配置并重启 snell 服务；PSK 不会在摘要中显示。"
}

build_listen_value() {
    local port="$1" ipv6="$2" protocol_version="${3:-}"
    if [ "${protocol_version}" = "6" ] && [ "${ipv6}" = "true" ]; then
        echo "0.0.0.0:${port},[::]:${port}"
    elif [ "${ipv6}" = "true" ]; then
        echo "::0:${port}"
    else
        echo "0.0.0.0:${port}"
    fi
}

file_sha256() {
    local file="$1"
    if check_command_exists sha256sum; then
        sha256sum "${file}" | awk '{print $1}'
    elif check_command_exists shasum; then
        shasum -a 256 "${file}" | awk '{print $1}'
    elif check_command_exists openssl; then
        openssl dgst -sha256 "${file}" | awk '{print $NF}'
    else
        return 1
    fi
}

verify_archive_checksum() {
    local archive="$1" version="$2" arch="$3" expected actual
    expected="${SNELL_EXPECTED_SHA256:-}"
    if [ -z "${expected}" ]; then
        ui_warn "未配置 SNELL_EXPECTED_SHA256，仅完成 HTTPS 下载校验：v${version} (${arch})。"
        return 0
    fi
    actual="$(file_sha256 "${archive}")" || {
        ui_error "无法计算下载文件 SHA256。"
        return 1
    }
    if [ "${actual}" != "${expected}" ]; then
        ui_error "SHA256 校验失败。"
        ui_error "期望：${expected}"
        ui_error "实际：${actual}"
        return 1
    fi
}

stage_snell_binary() {
    local download_version="$1" temp_dir="$2" download_url archive_path
    download_version="$(normalize_version "${download_version}")"

    local major_version
    major_version="$(snell_major_version "${download_version}")"
    if [ "${major_version}" = "6" ] && ! architecture_supports_snell_v6; then
        ui_error "Snell v6 不支持 ${ARCH} 架构（仅 amd64/i386/aarch64）。"
        return 1
    fi

    download_url="https://dl.nssurge.com/snell/snell-server-v${download_version}-linux-${ARCH}.zip"
    archive_path="${temp_dir}/snell-server.zip"

    ui_info "正在下载 Snell Server v${download_version} (${ARCH})..."
    if ! curl --proto '=https' --tlsv1.2 -fL --show-error --retry 3 --connect-timeout 10 --max-time 120 "${download_url}" -o "${archive_path}"; then
        ui_error "下载失败：${download_url}"
        return 1
    fi
    verify_archive_checksum "${archive_path}" "${download_version}" "${ARCH}" || return 1

    if ! unzip -q "${archive_path}" -d "${temp_dir}"; then
        ui_error "解压失败：${archive_path}"
        return 1
    fi
    if [ ! -f "${temp_dir}/snell-server" ]; then
        ui_error "压缩包中未找到 snell-server 二进制。"
        return 1
    fi
}

install_snell_binary() {
    local install_version="$1" staged_binary="$2"
    install_version="$(normalize_version "${install_version}")"
    install -m 0755 "${staged_binary}" "${SNELL_BINARY_PATH}.new" || return 1
    mv -f "${SNELL_BINARY_PATH}.new" "${SNELL_BINARY_PATH}" || return 1
    printf '%s\n' "${install_version}" | atomic_replace_file "${SNELL_VERSION_FILE}" 644 || return 1
    ui_ok "Snell Server v${install_version} 已安装到 ${SNELL_BINARY_PATH}。"
}

download_and_install_snell_binary() (
    local requested_version="$1" temp_dir
    temp_dir="$(mktemp -d)" || return 1
    trap 'rm -rf "${temp_dir}"' EXIT
    stage_snell_binary "${requested_version}" "${temp_dir}" || return 1
    install_snell_binary "${requested_version}" "${temp_dir}/snell-server"
)

write_snell_config() {
    local listen="$1" psk="$2" dns="$3" obfs="$4" obfs_host="$5" tfo="$6" protocol_version="$7"
    local mode="${8:-${SNELL_MODE_DEFAULT}}" dns_ip_preference="${9:-${SNELL_DNS_IP_PREFERENCE_DEFAULT}}"
    local ipv6
    if ! validate_single_line "${listen}" || ! parse_listen_value "${listen}" "" ipv6; then
        ui_error "配置写入失败：监听地址无效或使用了不同端口。"
        return 1
    fi
    validate_protocol_version "${protocol_version}" || { ui_error "配置写入失败：协议版本无效。"; return 1; }
    validate_psk "${psk}" "${protocol_version}" || { ui_error "配置写入失败：PSK 无效。"; return 1; }
    validate_dns "${dns}" || { ui_error "配置写入失败：DNS 无效。"; return 1; }
    if [ "${protocol_version}" = "6" ]; then
        obfs="off"
        obfs_host=""
    fi
    validate_obfs_mode "${obfs}" || { ui_error "配置写入失败：obfs 无效。"; return 1; }
    validate_boolean_value "${tfo}" || { ui_error "配置写入失败：TFO 设置无效。"; return 1; }
    if [ "${protocol_version}" = "6" ]; then
        validate_snell_mode "${mode}" || { ui_error "配置写入失败：mode 无效。"; return 1; }
        validate_dns_ip_preference "${dns_ip_preference}" || { ui_error "配置写入失败：dns-ip-preference 无效。"; return 1; }
    fi
    if [ "${obfs}" != "off" ]; then
        validate_obfs_host "${obfs_host}" || { ui_error "配置写入失败：obfs-host 无效。"; return 1; }
    fi

    mkdir -p "${SNELL_CONFIG_DIR}"
    [ -f "${SNELL_CONFIG_FILE}" ] && backup_file "${SNELL_CONFIG_FILE}"

    {
        printf '%s\n' "[snell-server]"
        printf 'listen = %s\n' "${listen}"
        printf 'psk = %s\n' "${psk}"
        printf 'ipv6 = %s\n' "${ipv6}"
        printf 'dns = %s\n' "${dns}"
        printf 'obfs = %s\n' "${obfs}"
        if [ "${obfs}" != "off" ]; then
            printf 'obfs-host = %s\n' "${obfs_host}"
        fi
        printf 'tfo = %s\n' "${tfo}"
        printf 'version = %s\n' "${protocol_version}"
        if [ "${protocol_version}" = "6" ]; then
            printf 'mode = %s\n' "${mode}"
            printf 'dns-ip-preference = %s\n' "${dns_ip_preference}"
        fi
    } | atomic_replace_file "${SNELL_CONFIG_FILE}" 600 || return 1
    ui_ok "Snell 配置已写入 ${SNELL_CONFIG_FILE}。"
}

write_systemd_service() {
    cat <<EOF | atomic_replace_file "${SNELL_SERVICE_FILE}" 644 || return 1
[Unit]
Description=Snell Proxy Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=${SNELL_CONFIG_DIR}
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
LimitNOFILE=32768
ExecStart=${SNELL_BINARY_PATH} -c ${SNELL_CONFIG_FILE}
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload || return 1
    ui_ok "systemd 服务已写入 ${SNELL_SERVICE_FILE}。"
}

start_snell_service() {
    systemctl start snell
}

stop_snell_service() {
    systemctl stop snell
}

restart_snell_service() {
    systemctl restart snell
}

wait_for_snell_runtime_core() {
    local port="${1:-}"
    local max_attempts="${2:-10}"
    local sleep_seconds="${3:-1}"
    local attempt=1

    while [ "${attempt}" -le "${max_attempts}" ]; do
        if systemctl is-active --quiet snell 2>/dev/null; then
            if [ -z "${port}" ]; then
                return 0
            fi

            if ! has_runtime_port_probe_tool; then
                ui_warn "缺少 ss/netstat，无法验证端口监听，仅确认 snell 服务 active。"
                return 0
            fi

            if is_tcp_port_listening "${port}"; then
                return 0
            fi
        fi

        sleep "${sleep_seconds}"
        attempt=$((attempt + 1))
    done

    return 1
}

show_snell_runtime_failure_diagnostics() {
    local port="${1:-}"

    ui_warn "建议检查以下命令："
    ui_print "systemctl status snell --no-pager"
    ui_print "journalctl -u snell -n 120 --no-pager"
    if [ -n "${port}" ]; then
        ui_print "ss -ltnp | grep ':${port}' || true"
    else
        ui_print "ss -ltnp | grep snell || true"
    fi

    if has_legacy_layout && systemctl is-active --quiet snell-server 2>/dev/null; then
        ui_warn '检测到旧 snell-server 仍处于 active。若这是旧 VPS，优先使用“检测 / 接管旧 Snell 服务与配置”。'
        ui_print "systemctl status snell-server --no-pager"
        ui_print "journalctl -u snell-server -n 80 --no-pager"
    fi
}

enable_and_restart_service() {
    systemctl enable snell >/dev/null || return 1
    restart_snell_service
}

install_or_reinstall_snell() {
    ui_render_title
    ui_section "安装 / 覆盖安装 Snell Server"
    local confirm_rc is_overwrite_install=false
    local binary_backup="" config_backup="" version_backup="" service_backup=""
    if has_legacy_layout; then
        ui_warn '检测到旧 Snell 布局。已有旧 VPS 建议优先使用菜单中的 "检测 / 接管旧 Snell 服务与配置"。'
        ui_blank
        confirm_yes_no "是否仍然继续执行全新安装 / 覆盖安装？" "n"
        confirm_rc=$?
        if [ "${confirm_rc}" -eq "${RETURN_TO_MENU}" ]; then
            return "${RETURN_TO_MENU}"
        fi
        if [ "${confirm_rc}" -ne 0 ]; then
            ui_warn "已取消安装。"
            pause_screen
            return
        fi
        if systemctl is-active --quiet snell-server 2>/dev/null; then
            ui_warn "旧 snell-server 当前仍处于 active。直接安装新 snell.service 可能与旧服务并存。"
            ui_warn '如需沿用旧配置，建议返回主菜单使用“检测 / 接管旧 Snell 服务与配置”。'
        fi
    fi
    ensure_snell_install_dependencies || return 1

    if has_current_snell_installation; then
        ui_blank
        confirm_yes_no "检测到已有 Snell 安装对象，是否覆盖安装？" "n"
        confirm_rc=$?
        if [ "${confirm_rc}" -eq "${RETURN_TO_MENU}" ]; then
            return "${RETURN_TO_MENU}"
        fi
        if [ "${confirm_rc}" -ne 0 ]; then
            ui_warn "已取消。"
            pause_screen
            return
        fi
    fi

    local version protocol_version port psk ipv6 dns obfs obfs_host tfo mode dns_ip_preference
    choose_snell_version version || return "$?"
    protocol_version="$(snell_major_version "${version}")"
    prompt_port port "${SNELL_PORT_DEFAULT}" || return "$?"
    prompt_psk psk "" "${protocol_version}" || return "$?"
    prompt_boolean ipv6 "是否启用 IPv6 监听？" "n" || return "$?"
    prompt_dns dns "${SNELL_DNS_DEFAULT}" || return "$?"
    prompt_boolean tfo "是否启用 TFO？" "n" || return "$?"
    mode="${SNELL_MODE_DEFAULT}"
    dns_ip_preference="${SNELL_DNS_IP_PREFERENCE_DEFAULT}"
    if [ "${protocol_version}" = "6" ]; then
        obfs="off"
        obfs_host=""
        prompt_mode mode || return "$?"
        prompt_dns_ip_preference dns_ip_preference || return "$?"
    else
        prompt_obfs obfs obfs_host "off" "" || return "$?"
    fi

    show_config_change_summary "确认安装参数" "v${version}" "${port}" "${ipv6}" "${dns}" "${tfo}" "${obfs}" "${obfs_host}" "${protocol_version}" "${mode}" "${dns_ip_preference}"
    ui_blank
    confirm_yes_no "确认写入配置并启动服务？" "y"
    confirm_rc=$?
    if [ "${confirm_rc}" -eq "${RETURN_TO_MENU}" ]; then
        return "${RETURN_TO_MENU}"
    fi
    if [ "${confirm_rc}" -ne 0 ]; then
        ui_warn "已取消安装。"
        pause_screen
        return
    fi

    if has_current_snell_installation; then
        is_overwrite_install=true
        backup_snell_installation_for_rollback binary_backup config_backup version_backup service_backup || {
            ui_error "旧 Snell 状态备份失败，已停止安装。"
            pause_screen
            return 1
        }
    fi

    download_and_install_snell_binary "${version}" || {
        handle_snell_install_failure \
            "Snell 二进制下载或安装失败。" \
            "${is_overwrite_install}" \
            "${binary_backup}" \
            "${config_backup}" \
            "${version_backup}" \
            "${service_backup}"
        return 1
    }
    write_snell_config "$(build_listen_value "${port}" "${ipv6}" "${protocol_version}")" \
        "${psk}" "${dns}" "${obfs}" "${obfs_host}" "${tfo}" "${protocol_version}" "${mode}" "${dns_ip_preference}" || {
        handle_snell_install_failure \
            "Snell 配置写入失败。" \
            "${is_overwrite_install}" \
            "${binary_backup}" \
            "${config_backup}" \
            "${version_backup}" \
            "${service_backup}"
        return 1
    }
    write_systemd_service || {
        handle_snell_install_failure \
            "systemd 服务写入失败。" \
            "${is_overwrite_install}" \
            "${binary_backup}" \
            "${config_backup}" \
            "${version_backup}" \
            "${service_backup}"
        return 1
    }
    if [ "${tfo}" = "true" ]; then
        if write_network_tuning; then
            ui_ok "已同步应用 TFO 与基础网络优化参数。"
        else
            ui_warn "Snell 将继续安装，但 TFO / 网络优化未确认生效，请稍后通过菜单 8 单独修复。"
        fi
    fi
    enable_and_restart_service || {
        handle_snell_install_failure \
            "Snell 服务启用或重启失败。" \
            "${is_overwrite_install}" \
            "${binary_backup}" \
            "${config_backup}" \
            "${version_backup}" \
            "${service_backup}"
        return 1
    }
    ensure_snell_validation_dependencies
    wait_for_snell_runtime_core "${port}" || {
        show_snell_runtime_failure_diagnostics "${port}"
        handle_snell_install_failure \
            "Snell 安装后核心验证失败。" \
            "${is_overwrite_install}" \
            "${binary_backup}" \
            "${config_backup}" \
            "${version_backup}" \
            "${service_backup}"
        return 1
    }

    ui_ok "Snell Server 已安装并启动。"
    show_client_config false
    pause_screen
}

get_server_ip() {
    curl -fsS -4 -m 5 https://api.ipify.org 2>/dev/null \
        || curl -fsS -6 -m 5 https://api64.ipify.org 2>/dev/null \
        || echo "SERVER_IP"
}

show_client_config() {
    local pause_after="${1:-false}" port psk ipv6 dns obfs obfs_host tfo protocol_version binary_version server_ip host client_line psk_display mode dns_ip_preference
    local protocol_resolved=true port_resolved=true
    ui_section "当前配置"
    if [ ! -f "${SNELL_CONFIG_FILE}" ]; then
        ui_warn "尚未安装或尚未生成 Snell 配置。"
        if [ "${pause_after}" = true ]; then
            pause_screen
        fi
        return
    fi

    if ! port="$(get_config_port)"; then
        port="unknown"
        port_resolved=false
    fi
    psk="$(get_config_psk)"
    psk_display="${psk}"
    if [ ! -t 1 ] && [ -n "${psk}" ]; then
        psk_display="***"
    fi
    ipv6="$(get_config_ipv6)"
    dns="$(get_config_dns)"
    obfs="$(get_config_obfs)"
    obfs_host="$(get_config_obfs_host)"
    tfo="$(get_config_tfo)"
    if ! protocol_version="$(get_config_protocol_version)"; then
        protocol_version=""
        protocol_resolved=false
    fi
    mode="$(get_config_mode)"
    dns_ip_preference="$(get_config_dns_ip_preference)"
    binary_version="$(get_installed_binary_version)"

    ui_kv "服务状态" "$(service_state)"
    ui_kv "监听端口" "${port}"
    ui_kv "协议版本" "${protocol_version:-未知}"
    ui_kv "二进制版本" "${binary_version}"
    ui_kv "IPv6" "${ipv6:-false}"
    ui_kv "TFO" "${tfo:-false}"
    ui_kv "obfs" "${obfs:-off}"
    ui_kv "DNS" "${dns:-未设置}"
    if [ "${protocol_version:-5}" = "6" ]; then
        ui_kv "mode" "${mode}"
        ui_kv "dns-ip-preference" "${dns_ip_preference}"
    fi
    if [ "${port_resolved}" != "true" ]; then
        ui_blank
        ui_error "当前 listen 配置无效或多地址使用了不同端口。"
        ui_warn "已停止生成客户端配置；请先修复 listen。"
        if [ "${pause_after}" = true ]; then
            pause_screen
        fi
        return 1
    fi
    if [ "${protocol_resolved}" != "true" ]; then
        ui_blank
        ui_error "无法确定 Snell 协议版本，或配置、版本文件与二进制报告互相冲突。"
        ui_warn "已停止生成客户端配置；请先修复版本状态。"
        if [ "${pause_after}" = true ]; then
            pause_screen
        fi
        return 1
    fi

    server_ip="$(get_server_ip)"
    host="$(hostname 2>/dev/null || echo snell)"
    ui_blank
    ui_warn "下面会显示包含敏感凭据的客户端配置，请避免在共享屏幕、日志或工单中泄露。"
    if [ "${protocol_version}" = "6" ]; then
        ui_warn "Snell v6 客户端要求 Surge iOS 5.20.0+ 或 Surge Mac 6.7.0+，且测试期内需保持客户端与服务端版本兼容。"
    fi
    ui_blank
    ui_info "Surge 配置片段："
    if [ "${protocol_version}" = "6" ]; then
        client_line="${host} = snell, ${server_ip}, ${port}, psk=${psk_display}, version=6, tfo=${tfo:-false}, ecn=true"
    else
        client_line="${host} = snell, ${server_ip}, ${port}, psk=${psk_display}, version=${protocol_version}, tfo=${tfo:-false}, reuse=true, ecn=true"
        if [ "${obfs:-off}" != "off" ]; then
            client_line="${client_line}, obfs=${obfs}, obfs-host=${obfs_host}"
        fi
    fi
    ui_print "${client_line}"

    if [ "${pause_after}" = true ]; then
        pause_screen
    fi
    return 0
}

modify_snell_config() {
    ui_render_title
    ui_section "修改 Snell 配置"
    if [ ! -f "${SNELL_CONFIG_FILE}" ]; then
        ui_error "尚未安装或尚未生成 Snell 配置。"
        pause_screen
        return
    fi

    local current_port current_psk current_ipv6 current_dns current_obfs current_obfs_host current_tfo current_protocol current_mode current_dns_ip_preference
    local port psk ipv6 dns obfs obfs_host tfo protocol_version mode dns_ip_preference
    local confirm_rc config_backup new_port_for_validation current_listen listen listen_without_comma_spaces
    if ! current_protocol="$(get_config_protocol_version)"; then
        ui_error "无法确定 Snell 协议版本，或版本来源互相冲突，已停止修改。"
        pause_screen
        return 1
    fi
    current_listen="$(read_ini_value listen "${SNELL_CONFIG_FILE}" || true)"
    if ! parse_listen_value "${current_listen}" current_port current_ipv6; then
        ui_error "当前 listen 配置无效或多地址使用了不同端口，已停止修改。"
        pause_screen
        return 1
    fi
    current_psk="$(get_config_psk)"
    current_dns="$(get_config_dns)"
    current_obfs="$(get_config_obfs)"
    current_obfs_host="$(get_config_obfs_host)"
    current_tfo="$(get_config_tfo)"
    current_mode="$(get_config_mode)"
    current_dns_ip_preference="$(get_config_dns_ip_preference)"
    protocol_version="${current_protocol}"

    prompt_port port "${current_port}" || return "$?"
    prompt_psk psk "${current_psk}" "${protocol_version}" || return "$?"
    prompt_boolean ipv6 "是否启用 IPv6 监听？" "${current_ipv6:-false}" || return "$?"
    listen_without_comma_spaces="$(printf '%s\n' "${current_listen}" | sed -E 's/[[:space:]]*,[[:space:]]*/,/g')" || return 1
    if [ "${ipv6}" = "${current_ipv6}" ]; then
        listen="$(printf '%s\n' "${current_listen}" | sed -E "s/:[0-9]+([[:space:]]*,|$)/:${port}\\1/g")" || return 1
    elif [ "${listen_without_comma_spaces}" = "$(build_listen_value "${current_port}" "${current_ipv6}" "${protocol_version}")" ]; then
        listen="$(build_listen_value "${port}" "${ipv6}" "${protocol_version}")"
    else
        ui_error "当前使用自定义监听地址。请直接修改配置文件中的 listen 以调整 IPv6 监听范围。"
        [ "${UI_PAUSE_ENABLED}" != true ] || ui_pause
        return 1
    fi
    prompt_dns dns "${current_dns:-${SNELL_DNS_DEFAULT}}" || return "$?"
    prompt_boolean tfo "是否启用 TFO？" "${current_tfo:-false}" || return "$?"
    mode="${current_mode:-${SNELL_MODE_DEFAULT}}"
    dns_ip_preference="${current_dns_ip_preference:-${SNELL_DNS_IP_PREFERENCE_DEFAULT}}"
    if [ "${protocol_version}" = "6" ]; then
        obfs="off"
        obfs_host=""
        prompt_mode mode "${current_mode}" || return "$?"
        prompt_dns_ip_preference dns_ip_preference "${current_dns_ip_preference}" || return "$?"
    else
        prompt_obfs obfs obfs_host "${current_obfs:-off}" "${current_obfs_host:-}" || return "$?"
    fi

    show_config_change_summary "确认修改参数" "" "${port}" "${ipv6}" "${dns}" "${tfo}" "${obfs}" "${obfs_host}" "${protocol_version}" "${mode}" "${dns_ip_preference}"
    ui_blank
    confirm_yes_no "确认写入配置并重启服务？" "y"
    confirm_rc=$?
    if [ "${confirm_rc}" -eq "${RETURN_TO_MENU}" ]; then
        return "${RETURN_TO_MENU}"
    fi
    if [ "${confirm_rc}" -ne 0 ]; then
        ui_warn "已取消修改。"
        pause_screen
        return
    fi

    ensure_snell_listen_unchanged "${SNELL_CONFIG_FILE}" "${current_listen}" || return 1
    config_backup="$(backup_path_for_rollback "${SNELL_CONFIG_FILE}")" || {
        ui_error "旧配置备份失败，已停止修改。"
        pause_screen
        return 1
    }
    if [ -z "${config_backup}" ]; then
        ui_error "旧配置备份失败，未生成回滚文件。"
        pause_screen
        return 1
    fi

    if ! write_snell_config "${listen}" "${psk}" "${dns}" "${obfs}" "${obfs_host}" "${tfo}" \
        "${protocol_version}" "${mode}" "${dns_ip_preference}"; then
        ui_error "新配置写入失败，原配置未完成替换。"
        pause_screen
        return 1
    fi

    if ! restart_snell_service; then
        ui_error "新配置写入后服务重启失败。"
        restore_snell_config_after_failed_change "${config_backup}" || true
        pause_screen
        return 1
    fi

    new_port_for_validation="${port}"
    ensure_snell_validation_dependencies
    if ! wait_for_snell_runtime_core "${new_port_for_validation}"; then
        ui_error "新配置重启后核心验证失败。"
        show_snell_runtime_failure_diagnostics "${new_port_for_validation}"
        restore_snell_config_after_failed_change "${config_backup}" || true
        pause_screen
        return 1
    fi

    ui_ok "配置已更新、服务已重启并通过核心验证。"
    show_client_config false
    pause_screen
}

update_config_protocol_version() {
    local protocol_version="$1" listen="$2"
    local psk dns obfs obfs_host tfo mode dns_ip_preference
    psk="$(get_config_psk)"
    dns="$(get_config_dns)"
    obfs="$(get_config_obfs)"
    obfs_host="$(get_config_obfs_host)"
    tfo="$(get_config_tfo)"
    mode="$(get_config_mode)"
    dns_ip_preference="$(get_config_dns_ip_preference)"
    write_snell_config "${listen}" "${psk}" "${dns:-${SNELL_DNS_DEFAULT}}" "${obfs:-off}" "${obfs_host:-}" \
        "${tfo:-false}" "${protocol_version}" "${mode}" "${dns_ip_preference}"
}

update_snell_server() (
    ui_render_title
    ui_section "更新 Snell Server"
    if [ ! -f "${SNELL_BINARY_PATH}" ]; then
        ui_error "未检测到 Snell Server 二进制，请先安装。"
        pause_screen
        return
    fi

    ensure_snell_install_dependencies || return 1
    local target_version target_protocol current_psk current_listen current_port temp_dir
    local binary_backup config_backup version_backup service_backup
    choose_update_version target_version || return "$?"
    target_protocol="$(snell_major_version "${target_version}")"
    current_listen="$(read_ini_value listen "${SNELL_CONFIG_FILE}" || true)"
    if ! parse_listen_value "${current_listen}" current_port; then
        ui_error "当前 listen 配置无效或多地址使用了不同端口，已在备份前停止更新。"
        pause_screen
        return 1
    fi
    if [ "${target_protocol}" = "6" ]; then
        current_psk="$(get_config_psk)"
        if ! validate_psk "${current_psk}" "${target_protocol}"; then
            ui_error "当前 PSK 不符合 Snell v6 的 12–255 字节要求，已在下载前停止更新。"
            ui_warn "请先通过配置菜单更新 PSK，再重试升级。"
            pause_screen
            return 1
        fi
    elif [[ "${current_listen}" == *,* ]]; then
        ui_error "目标版本不支持多地址监听，已停止更新以保留现有监听范围。"
        [ "${UI_PAUSE_ENABLED}" != true ] || ui_pause
        return 1
    fi
    temp_dir="$(mktemp -d)" || return 1
    trap 'rm -rf "${temp_dir}"' EXIT
    if ! stage_snell_binary "${target_version}" "${temp_dir}"; then
        [ "${UI_PAUSE_ENABLED}" != true ] || ui_pause
        return 1
    fi
    ensure_snell_listen_unchanged "${SNELL_CONFIG_FILE}" "${current_listen}" || return 1
    backup_snell_installation_for_rollback binary_backup config_backup version_backup service_backup || return 1
    if ! install_snell_binary "${target_version}" "${temp_dir}/snell-server" \
        || ! update_config_protocol_version "${target_protocol}" "${current_listen}" \
        || ! write_systemd_service \
        || ! restart_snell_service; then
        rollback_snell_installation_change "${binary_backup}" "${config_backup}" "${version_backup}" "${service_backup}"
        pause_screen
        return 1
    fi
    ensure_snell_validation_dependencies
    if ! wait_for_snell_runtime_core "${current_port}"; then
        show_snell_runtime_failure_diagnostics "${current_port}"
        rollback_snell_installation_change "${binary_backup}" "${config_backup}" "${version_backup}" "${service_backup}"
        pause_screen
        return 1
    fi
    ui_ok "Snell Server 已更新并重启。"
    show_client_config false
    pause_screen
)

write_network_tuning_file() {
    cat <<'EOF' | atomic_replace_file "${SNELL_SYSCTL_FILE}" 644 || return 1
net.core.rmem_default = 262144
net.core.rmem_max = 6291456
net.core.wmem_default = 262144
net.core.wmem_max = 4194304
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_ecn = 1
net.ipv4.tcp_fastopen = 3
EOF
}

apply_network_tuning_runtime() {
    if check_command_exists modprobe; then
        modprobe tcp_bbr >/dev/null 2>&1 || true
    fi
    if ! sysctl --system >/dev/null 2>&1; then
        ui_error "sysctl --system 加载失败，网络调优文件已写入但未确认生效。"
        return 1
    fi
    return 0
}

write_network_tuning() {
    write_network_tuning_file || return 1
    apply_network_tuning_runtime || return 1
}

manage_service() {
    ui_render_title
    ui_section "服务控制"
    ui_dim "$(build_status_line)"
    ui_blank
    ui_print "请选择操作："
    ui_blank
    ui_menu_item 1 "启动 Snell"
    ui_menu_item 2 "停止 Snell"
    ui_menu_item 3 "重启 Snell"
    ui_menu_item 0 "返回上一级"
    ui_blank
    ui_dim "输入 0 返回上一级。"
    ui_dim "普通输入：输入 q 取消当前操作。"
    ui_blank
    local choice action_done=true
    ui_read_submenu_choice choice || return "$?"
    case "${choice}" in
        1) start_snell_service || action_done=false ;;
        2) stop_snell_service || action_done=false ;;
        3) restart_snell_service || action_done=false ;;
        *) ui_error "无效选项。"; action_done=false ;;
    esac
    [ "${action_done}" = true ] && ui_ok "服务操作已执行。"
    pause_screen
}

validate_snell_service() {
    ui_render_title
    ui_section "运行服务验证"
    local pause_after="${1:-false}" failed=0 port
    port="$(get_config_port 2>/dev/null || true)"

    if [ -f "${SNELL_BINARY_PATH}" ]; then
        ui_ok "二进制存在：${SNELL_BINARY_PATH}"
    else
        ui_warn "未找到二进制：${SNELL_BINARY_PATH}"
        failed=1
    fi

    if [ -f "${SNELL_CONFIG_FILE}" ]; then
        ui_ok "配置存在：${SNELL_CONFIG_FILE}"
    else
        ui_warn "未找到配置：${SNELL_CONFIG_FILE}"
        failed=1
    fi

    if [ -f "${SNELL_SERVICE_FILE}" ]; then
        ui_ok "服务文件存在：${SNELL_SERVICE_FILE}"
    else
        ui_warn "未找到服务文件：${SNELL_SERVICE_FILE}"
        failed=1
    fi

    if systemctl is-enabled --quiet snell 2>/dev/null; then
        ui_ok "systemd 服务已启用。"
    else
        ui_warn "systemd 服务未启用。"
        failed=1
    fi

    if systemctl is-active --quiet snell 2>/dev/null; then
        ui_ok "systemd 服务 active。"
    else
        ui_warn "systemd 服务不是 active。"
        journalctl -u snell -n 30 --no-pager 2>/dev/null || true
        failed=1
    fi

    if [ -n "${port}" ]; then
        if ! warn_missing_runtime_probe_tool_for_readonly; then
            :
        elif is_tcp_port_listening "${port}"; then
            ui_ok "检测到 TCP ${port} 正在监听。"
            ss -tlnp 2>/dev/null | grep -E ":${port}([[:space:]]|$)" || true
        else
            ui_warn "未检测到 TCP ${port} 监听。"
            failed=1
        fi
    fi

    ui_blank
    if [ "${failed}" -eq 0 ]; then
        ui_ok "核心验证通过。"
    else
        ui_warn "存在需要人工确认的项目，请检查 systemd、端口监听和 Snell 配置。"
    fi
    if [ "${pause_after}" = true ]; then
        pause_screen
    fi
    [ "${failed}" -eq 0 ]
}

show_status_and_logs() {
    ui_render_title
    ui_section "服务状态"
    local pause_after="${1:-false}"
    ui_kv "包管理器" "${PKG_MANAGER}"
    ui_kv "系统架构" "${ARCH}"
    ui_kv "Snell" "$(service_state)"
    ui_kv "二进制版本" "$(get_installed_binary_version)"
    ui_kv "协议版本" "$(get_config_protocol_version || echo "未知")"
    ui_blank
    ui_info "日志查看命令："
    ui_print "journalctl -u snell -n 80 --no-pager"
    ui_print "systemctl status snell --no-pager"
    ui_blank
    systemctl status snell --no-pager 2>/dev/null || ui_warn "未检测到 snell systemd 服务。"
    if [ "${pause_after}" = true ]; then
        pause_screen
    fi
    return 0
}

apply_network_tuning() {
    ui_render_title
    ui_section "应用 / 更新网络优化"
    local pause_after="${1:-false}"
    write_network_tuning || {
        ui_error "网络优化参数写入或加载失败。"
        if [ "${pause_after}" = true ]; then
            pause_screen
        fi
        return 1
    }
    ui_ok "网络优化参数已写入并完成加载：${SNELL_SYSCTL_FILE}。"
    if [ "${pause_after}" = true ]; then
        pause_screen
    fi
    return 0
}

choose_uninstall_mode() {
    local __result_var="$1"
    local choice="" read_rc=0

    while true; do
        ui_section "选择卸载模式"
        ui_menu_item 1 "标准卸载：删除服务和二进制，保留配置目录"
        ui_menu_item 2 "完全清理：删除服务、二进制、配置目录、备份、rollback 和网络优化"
        ui_menu_item 0 "返回上一级"
        ui_blank
        ui_dim "子菜单：输入 0 返回上一级。"
        ui_dim "普通输入：输入 q 取消当前操作。"
        ui_blank

        ui_read_submenu_choice choice
        read_rc=$?
        if [ "${read_rc}" -ne 0 ]; then
            return "${read_rc}"
        fi

        case "${choice}" in
            1)
                printf -v "${__result_var}" '%s' "${UNINSTALL_MODE_STANDARD}"
                return 0
                ;;
            2)
                printf -v "${__result_var}" '%s' "${UNINSTALL_MODE_PURGE}"
                return 0
                ;;
            0)
                return "${RETURN_TO_MENU}"
                ;;
            *)
                ui_error "无效选项，请输入 0 到 2。"
                ;;
        esac
    done
}

show_uninstall_plan() {
    local mode="$1"
    local mode_label="标准卸载"

    if [ "${mode}" = "${UNINSTALL_MODE_PURGE}" ]; then
        mode_label="完全清理"
    fi

    ui_section "卸载计划"
    ui_kv "卸载模式" "${mode_label}"
    ui_blank
    ui_print "将停止 / 禁用："
    ui_print "- snell"
    ui_print "- snell-server"
    ui_blank
    ui_print "将删除："
    ui_print "- ${SNELL_SERVICE_FILE}"
    ui_print "- ${OLD_SNELL_SERVICE_FILE}"
    ui_print "- ${SNELL_BINARY_PATH}"

    if [ "${mode}" = "${UNINSTALL_MODE_PURGE}" ]; then
        ui_print "- ${SNELL_CONFIG_DIR}"
        ui_print "- ${SNELL_SYSCTL_FILE}"
        ui_blank
        ui_warn "完全清理会删除配置、备份、rollback 文件和网络优化文件。"
        ui_warn "执行后无法依赖本脚本恢复原配置。"
    else
        ui_blank
        ui_print "将保留："
        ui_print "- ${SNELL_CONFIG_DIR}"
        ui_print "- ${SNELL_CONFIG_FILE}"
        ui_print "- ${SNELL_VERSION_FILE}"
        ui_print "- ${SNELL_SYSCTL_FILE}"
        ui_print "- *.bak.* / *.rollback.* 恢复材料"
    fi
}

disable_service_with_report() {
    local service_name="$1" __residual_var="$2"

    if systemctl disable --now "${service_name}" >/dev/null 2>&1; then
        ui_ok "服务已停止并取消启用：${service_name}"
    elif systemctl is-active --quiet "${service_name}" 2>/dev/null \
        || systemctl is-enabled --quiet "${service_name}" 2>/dev/null; then
        ui_warn "服务停止 / disable 失败：${service_name}"
        append_report_item_once "${__residual_var}" "systemctl disable --now ${service_name}"
    else
        ui_dim "未发现或已停用：${service_name}"
    fi
}

remove_file_with_report() {
    local file_path="$1" __residual_var="$2"

    if [ ! -e "${file_path}" ]; then
        ui_dim "未发现：${file_path}"
        return 0
    fi

    if rm -f "${file_path}"; then
        ui_ok "已删除：${file_path}"
    else
        ui_warn "删除失败：${file_path}"
        append_report_item_once "${__residual_var}" "rm -f '${file_path}'"
    fi
}

remove_dir_with_report() {
    local dir_path="$1" __residual_var="$2"

    if [ ! -e "${dir_path}" ]; then
        ui_dim "未发现：${dir_path}"
        return 0
    fi

    if rm -rf "${dir_path}"; then
        ui_ok "已删除目录：${dir_path}"
    else
        ui_warn "目录删除失败：${dir_path}"
        append_report_item_once "${__residual_var}" "rm -rf '${dir_path}'"
    fi
}

reload_systemd_with_report() {
    local __residual_var="${1:?missing residual variable name}"
    local -a systemctl_cmd=("daemon-reload")

    if [ "$(type -t systemctl 2>/dev/null || true)" = "function" ]; then
        systemctl_cmd+=("" "")
    fi

    if systemctl "${systemctl_cmd[@]}" >/dev/null 2>&1; then
        ui_ok "systemd daemon-reload 已完成。"
    else
        ui_warn "systemd daemon-reload 失败。"
        append_report_item_once "${__residual_var}" "systemctl daemon-reload"
    fi
}

reload_sysctl_with_report() {
    local __residual_var="$1"

    if sysctl --system >/dev/null 2>&1; then
        ui_ok "sysctl --system 已完成。"
    else
        ui_warn "sysctl --system 执行失败。"
        append_report_item_once "${__residual_var}" "sysctl --system"
    fi
}

check_snell_uninstall_residuals() {
    local mode="$1" __residual_var="$2"

    if systemctl is-active --quiet snell 2>/dev/null; then
        append_report_item_once "${__residual_var}" "systemctl disable --now snell"
    fi

    if systemctl is-enabled --quiet snell 2>/dev/null; then
        append_report_item_once "${__residual_var}" "systemctl disable --now snell"
    fi

    if systemctl is-active --quiet snell-server 2>/dev/null; then
        append_report_item_once "${__residual_var}" "systemctl disable --now snell-server"
    fi

    if systemctl is-enabled --quiet snell-server 2>/dev/null; then
        append_report_item_once "${__residual_var}" "systemctl disable --now snell-server"
    fi

    [ -e "${SNELL_SERVICE_FILE}" ] && append_report_item_once "${__residual_var}" "rm -f '${SNELL_SERVICE_FILE}'"
    [ -e "${OLD_SNELL_SERVICE_FILE}" ] && append_report_item_once "${__residual_var}" "rm -f '${OLD_SNELL_SERVICE_FILE}'"
    [ -e "${SNELL_BINARY_PATH}" ] && append_report_item_once "${__residual_var}" "rm -f '${SNELL_BINARY_PATH}'"

    if [ "${mode}" = "${UNINSTALL_MODE_PURGE}" ]; then
        [ -e "${SNELL_CONFIG_DIR}" ] && append_report_item_once "${__residual_var}" "rm -rf '${SNELL_CONFIG_DIR}'"
        [ -e "${SNELL_SYSCTL_FILE}" ] && append_report_item_once "${__residual_var}" "rm -f '${SNELL_SYSCTL_FILE}'"
    fi
}

show_uninstall_result() {
    local residual_items="$1"

    ui_blank
    if [ -n "${residual_items}" ]; then
        ui_warn "卸载流程已执行，但存在残留或需要人工确认的项目："
        ui_warn "请按需手动处理以下命令："
        while IFS= read -r item; do
            [ -n "${item}" ] && ui_print "${item}"
        done <<< "${residual_items}"
    else
        ui_ok "卸载目标已完成，未发现目标残留。"
    fi
}

uninstall_snell() {
    ui_render_title
    ui_section "卸载 Snell Server"
    ui_kv "snell 状态" "$(service_state)"
    ui_kv "snell-server 状态" "$(legacy_service_state)"
    ui_kv "Snell 二进制" "${SNELL_BINARY_PATH}"
    ui_kv "配置目录" "${SNELL_CONFIG_DIR}"
    ui_blank

    local mode="" mode_rc=0 residual_items="" reload_sysctl=false

    mode=""
    choose_uninstall_mode mode
    mode_rc=$?
    if [ "${mode_rc}" -ne 0 ]; then
        return "${mode_rc}"
    fi

    show_uninstall_plan "${mode}"
    ui_blank
    ui_confirm_token "确认卸载 Snell Server？" "DELETE" || {
        ui_warn "已取消卸载。"
        pause_screen
        return 0
    }

    if [ "${mode}" = "${UNINSTALL_MODE_PURGE}" ] && [ -e "${SNELL_SYSCTL_FILE}" ]; then
        reload_sysctl=true
    fi

    disable_service_with_report "snell" residual_items
    disable_service_with_report "snell-server" residual_items

    remove_file_with_report "${SNELL_SERVICE_FILE}" residual_items
    remove_file_with_report "${OLD_SNELL_SERVICE_FILE}" residual_items
    remove_file_with_report "${SNELL_BINARY_PATH}" residual_items

    if [ "${mode}" = "${UNINSTALL_MODE_PURGE}" ]; then
        remove_dir_with_report "${SNELL_CONFIG_DIR}" residual_items
        remove_file_with_report "${SNELL_SYSCTL_FILE}" residual_items
    else
        ui_ok "标准卸载已保留配置目录：${SNELL_CONFIG_DIR}"
        ui_ok "标准卸载已保留网络优化文件：${SNELL_SYSCTL_FILE}"
    fi

    reload_systemd_with_report residual_items

    if [ "${reload_sysctl}" = true ] && [ ! -e "${SNELL_SYSCTL_FILE}" ]; then
        reload_sysctl_with_report residual_items
    fi

    check_snell_uninstall_residuals "${mode}" residual_items
    show_uninstall_result "${residual_items}"
    pause_screen
}

show_main_menu() {
    UI_MENU_CONTEXT=true
    while true; do
        ui_render_title
        ui_dim "$(build_status_line)"
        ui_blank
        ui_print "请选择操作："
        ui_blank
        ui_menu_item 1 "安装 / 覆盖安装 Snell Server"
        ui_menu_item 2 "查看当前配置与客户端连接信息"
        ui_menu_item 3 "修改 Snell 配置"
        ui_menu_item 4 "更新 Snell Server（支持指定版本更新）"
        ui_menu_item 5 "启动 / 停止 / 重启服务"
        ui_menu_item 6 "运行服务验证"
        ui_menu_item 7 "查看服务状态与日志提示"
        ui_menu_item 8 "应用 / 更新网络优化"
        ui_menu_item 9 "检测 / 接管旧 Snell 服务与配置"
        ui_menu_item 10 "卸载 Snell Server"
        ui_menu_item 0 "退出"
        ui_blank
        ui_menu_footer
        ui_blank
        local choice
        ui_read_main_menu_choice choice
        case "${choice}" in
            1) run_menu_action "安装 / 覆盖安装" install_or_reinstall_snell ;;
            2) run_menu_action "查看当前配置" show_client_config true ;;
            3) run_menu_action "修改 Snell 配置" modify_snell_config ;;
            4) run_menu_action "更新 Snell Server" update_snell_server ;;
            5) run_menu_action "服务控制" manage_service ;;
            6) run_menu_action "运行服务验证" validate_snell_service true ;;
            7) run_menu_action "查看服务状态" show_status_and_logs true ;;
            8) run_menu_action "应用 / 更新网络优化" apply_network_tuning true ;;
            9) run_menu_action "检测 / 接管旧 Snell" run_legacy_takeover ;;
            10) run_menu_action "卸载 Snell Server" uninstall_snell ;;
            0) ui_blank; ui_info "已退出。"; exit 0 ;;
            q|Q) ui_warn "主菜单请使用 0 退出脚本。"; sleep 1 ;;
            *) ui_error "无效选项，请重新输入。"; sleep 1 ;;
        esac
    done
}

parse_arguments() {
    COMMAND="menu"
    if [ $# -eq 0 ] && [ -z "${BASH_SOURCE[0]:-}" ]; then
        case "${0:-}" in
            -h|--help|install|view|config|update|service|validate|status|tune|takeover|migrate|uninstall|menu)
                set -- "${0}"
                ;;
        esac
    fi
    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                show_help
                exit 0
                ;;
            install|view|config|update|service|validate|status|tune|takeover|migrate|uninstall|menu)
                COMMAND="$1"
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
    freeze_snell_paths
    ui_init_colors
    init_prompt_input
    parse_arguments "$@"
    require_root
    detect_system_info

    case "${COMMAND}" in
        install) install_or_reinstall_snell ;;
        view) show_client_config false ;;
        config) modify_snell_config ;;
        update) update_snell_server ;;
        service) manage_service ;;
        validate) validate_snell_service false ;;
        status) show_status_and_logs false ;;
        tune) apply_network_tuning false ;;
        takeover|migrate) run_legacy_takeover ;;
        uninstall) uninstall_snell ;;
        menu) show_main_menu ;;
    esac
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]:-}" == "$0" ]]; then
    main "$@"
fi
