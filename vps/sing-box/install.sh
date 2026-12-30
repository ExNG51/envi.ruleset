#!/bin/bash

is_sh_owner=ExNG51
# github=https://github.com/ExNG51/envi.ruleset

: "${UI_TITLE_WIDTH:=60}"

ui_init_colors() {
    if [[ ${FORCE_COLOR:-} == 1 ]]; then
        UI_COLOR_ENABLED=1
    elif [[ -n ${NO_COLOR:-} || ${TERM:-} == "dumb" || ! -t 1 ]]; then
        UI_COLOR_ENABLED=
    else
        UI_COLOR_ENABLED=1
    fi

    if [[ ${UI_COLOR_ENABLED:-} ]]; then
        UI_STYLE_BOLD='\033[1m'
        UI_STYLE_DIM='\033[2m'
        UI_COLOR_RED='\033[31m'
        UI_COLOR_YELLOW='\033[33m'
        UI_COLOR_GREEN='\033[92m'
        UI_COLOR_BLUE='\033[94m'
        UI_COLOR_MAGENTA='\033[95m'
        UI_COLOR_CYAN='\033[96m'
        UI_COLOR_RED_BG='\033[41m'
        UI_COLOR_RESET='\033[0m'
    else
        UI_STYLE_BOLD=
        UI_STYLE_DIM=
        UI_COLOR_RED=
        UI_COLOR_YELLOW=
        UI_COLOR_GREEN=
        UI_COLOR_BLUE=
        UI_COLOR_MAGENTA=
        UI_COLOR_CYAN=
        UI_COLOR_RED_BG=
        UI_COLOR_RESET=
    fi

    red=$UI_COLOR_RED
    yellow=$UI_COLOR_YELLOW
    green=$UI_COLOR_GREEN
    blue=$UI_COLOR_BLUE
    magenta=$UI_COLOR_MAGENTA
    cyan=$UI_COLOR_CYAN
    none=$UI_COLOR_RESET
}

ui_print() { printf '%b\n' "$*"; }
ui_print_inline() { printf '%b' "$*"; }
ui_blank() { printf '\n'; }
ui_info() { printf '%b\n' "${UI_STYLE_BOLD}${UI_COLOR_CYAN}[i]${UI_COLOR_RESET} $*"; }
ui_ok() { printf '%b\n' "${UI_STYLE_BOLD}${UI_COLOR_GREEN}[OK]${UI_COLOR_RESET} $*"; }
ui_warn() { printf '%b\n' "${UI_STYLE_BOLD}${UI_COLOR_YELLOW}[WARN]${UI_COLOR_RESET} $*" >&2; }
ui_error() { printf '%b\n' "${UI_STYLE_BOLD}${UI_COLOR_RED}[ERROR]${UI_COLOR_RESET} $*" >&2; }
ui_dim() { printf '%b\n' "${UI_STYLE_DIM}$*${UI_COLOR_RESET}"; }

ui_text_width() {
    local text=$1 width=0 byte code i
    local LC_ALL=C

    for ((i = 0; i < ${#text}; i++)); do
        byte=${text:i:1}
        printf -v code '%d' "'$byte"
        if ((code < 128)); then
            ((width++))
        elif ((code >= 192)); then
            ((width += 2))
        fi
    done

    printf '%s\n' "$width"
}

ui_rule() {
    local rule=
    printf -v rule '%*s' "$UI_TITLE_WIDTH" ''
    rule=${rule// /=}
    printf '%b\n' "${UI_STYLE_BOLD}${UI_COLOR_CYAN}${rule}${UI_COLOR_RESET}"
}

ui_center_text() {
    local plain_text=$1
    local styled_text=${2:-$plain_text}
    local width=${3:-$UI_TITLE_WIDTH}
    local text_width padding=0

    text_width=$(ui_text_width "$plain_text")
    if ((text_width < width)); then
        padding=$(((width - text_width) / 2))
    fi

    printf '%*s%b\n' "$padding" '' "$styled_text"
}

ui_title() {
    local title=$1
    local version=${2:-}

    ui_rule
    ui_center_text "$title" "${UI_STYLE_BOLD}${UI_COLOR_CYAN}${title}${UI_COLOR_RESET}"
    [[ $version ]] && ui_center_text "Version: $version" "${UI_STYLE_BOLD}${UI_COLOR_CYAN}Version: ${version}${UI_COLOR_RESET}"
    ui_rule
}

ui_green_text() { printf '%b' "${UI_COLOR_GREEN}$*${UI_COLOR_RESET}"; }
ui_yellow_text() { printf '%b' "${UI_COLOR_YELLOW}$*${UI_COLOR_RESET}"; }
ui_red_text() { printf '%b' "${UI_COLOR_RED}$*${UI_COLOR_RESET}"; }
ui_blue_text() { printf '%b' "${UI_COLOR_BLUE}$*${UI_COLOR_RESET}"; }
ui_cyan_text() { printf '%b' "${UI_COLOR_CYAN}$*${UI_COLOR_RESET}"; }
ui_magenta_text() { printf '%b' "${UI_COLOR_MAGENTA}$*${UI_COLOR_RESET}"; }
ui_red_bg_text() { printf '%b' "${UI_COLOR_RED_BG}$*${UI_COLOR_RESET}"; }

ui_init_colors

# Used by sourced scripts.
_red() { ui_red_text "$@"; }
_blue() { ui_blue_text "$@"; }
_cyan() { ui_cyan_text "$@"; }
_green() { ui_green_text "$@"; }
_yellow() { ui_yellow_text "$@"; }
_magenta() { ui_magenta_text "$@"; }
_red_bg() { ui_red_bg_text "$@"; }

is_err=$(_red_bg 错误!)
is_warn=$(_red_bg 警告!)

err() {
    ui_error "$*"
    exit 1
}

warn() {
    ui_warn "$*"
}

IS_DRY_RUN=false
IS_UPDATE_SCRIPT=false
IS_USE_LATEST_VERSION=${IS_USE_LATEST_VERSION:-false}
IS_USER_CORE_VERSION_SPECIFIED=${IS_USER_CORE_VERSION_SPECIFIED:-false}
IS_ASSUME_YES=false
PLAN_ITEMS=()

is_core=sing-box
is_core_name=sing-box
is_core_dir=/etc/$is_core
is_core_bin=$is_core_dir/bin/$is_core
is_core_repo=SagerNet/$is_core
is_conf_dir=$is_core_dir/conf
is_log_dir=/var/log/$is_core
is_sh_bin=/usr/local/bin/$is_core
is_shell_profile=/root/.bashrc
is_sh_dir=$is_core_dir/sh
is_backup_dir=$is_core_dir/backups
is_sh_repo=${is_sh_owner}/envi.ruleset
is_sh_tag_prefix="sing-box-"
is_pkg="wget tar bash ca-certificates coreutils"
is_config_json=$is_core_dir/config.json
tmp_var_lists=(
    tmpcore
    tmpsh
    tmpjq
    is_core_ok
    is_sh_ok
    is_jq_ok
    is_pkg_ok
)
tmpdir=
tmpcore=
tmpsh=
tmpjq=
is_core_ok=
is_sh_ok=
is_jq_ok=
is_pkg_ok=
is_install_script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || pwd)

prepare_tmpdir() {
    [[ $tmpdir ]] && return
    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/sing-box-install.XXXXXX") || err "创建临时目录失败."
    trap 'command rm -rf -- "$tmpdir"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for i in "${tmp_var_lists[@]}"; do
        export "$i=$tmpdir/$i"
    done
}

detect_os_name() {
    local os_release=${OS_RELEASE_FILE:-/etc/os-release}
    if [[ -r $os_release ]]; then
        # shellcheck disable=SC1090
        . "$os_release"
        is_os_name=${PRETTY_NAME:-${NAME:-Unknown}}
    else
        is_os_name=$(uname -s)
    fi
}

detect_install_environment() {
    detect_os_name

    cmd=$(type -P apt-get || type -P yum || type -P zypper || type -P apk)
    [[ ! $cmd ]] && err "此脚本仅支持 ${yellow}(Ubuntu or Debian or CentOS or SUSE or Alpine)${none}."
    is_package_manager=$(basename "$cmd")

    is_systemd=$(type -P systemctl)
    is_openrc=$(type -P rc-service)
    [[ ! $is_systemd && ! $is_openrc ]] && {
        err "此系统缺少 ${yellow}(systemctl 或 rc-service)${none}, 请安装 systemd 或确认 OpenRC 已启用."
    }
    if [[ $is_systemd ]]; then
        is_init_system=systemd
    else
        is_init_system=openrc
    fi

    is_wget=$(type -P wget)

    case $(uname -m) in
    amd64 | x86_64)
        is_arch=amd64
        ;;
    *aarch64* | *armv8*)
        is_arch=arm64
        ;;
    *)
        err "此脚本仅支持 64 位系统..."
        ;;
    esac

    is_pkg="wget tar bash ca-certificates coreutils"
    # Alpine: gcompat provides glibc compatibility for prebuilt binaries
    [[ $cmd =~ apk ]] && is_pkg="$is_pkg gcompat jq"
}

ensure_root_for_execution() {
    [[ $EUID != 0 ]] && err "当前非 ${yellow}ROOT用户.${none}"
}

check_install_state() {
    local sb_bin=${is_sh_bin/$is_core/sb} path
    local existing=()
    for path in "$is_sh_bin" "$sb_bin" "$is_sh_dir" "$is_core_bin" "$is_conf_dir" "$is_config_json"; do
        [[ -e $path || -L $path ]] && existing+=("$path")
    done
    if [[ -f $is_sh_bin && -f $sb_bin && -f $is_sh_dir/sing-box.sh && -f $is_core_bin && -d $is_conf_dir ]]; then
        [[ $IS_UPDATE_SCRIPT == true ]] || err "已安装，请用 --update-script 无损更新。仅在清空配置重装时使用 sing-box reinstall."
    elif (( ${#existing[@]} == 0 )); then
        [[ $IS_UPDATE_SCRIPT != true ]] || err "尚未安装，请去掉 --update-script 执行全新安装."
    elif [[ $IS_UPDATE_SCRIPT != true || ! -d $is_sh_dir ||
            ( ! -f $is_sh_dir/sing-box.sh && ! -f $is_core_bin && ! -d $is_conf_dir ) ]]; then
        err "安装不完整，请检查已有路径: ${existing[*]}"
    fi
}

# load bash script.
load() {
    # shellcheck disable=SC1090
    . "$is_sh_dir/src/$1"
}

load_install_support_script() {
    local script=$1
    local member
    local support_dir
    if [[ -f $PWD/src/$script ]]; then
        # shellcheck disable=SC1090
        . "$PWD/src/$script"
        return
    fi
    if [[ -n ${is_sh_ok:-} && -f $is_sh_ok ]]; then
        support_dir=$tmpdir/install-support
        mkdir -p "$support_dir"
        for member in "src/$script" "./src/$script"; do
            tar zxf "$is_sh_ok" -C "$support_dir" "$member" 2>/dev/null || true
            if [[ -f $support_dir/src/$script ]]; then
                # shellcheck disable=SC1090
                . "$support_dir/src/$script"
                return
            fi
        done
    fi
    err "无法加载安装支持脚本: src/$script"
}

ensure_backup_functions_loaded() {
    type safe_write_file >/dev/null 2>&1 && return
    load_install_support_script backup.sh
}

load_install_version_policy() {
    if [[ -f $is_install_script_dir/src/version.sh ]]; then
        # shellcheck disable=SC1090
        . "$is_install_script_dir/src/version.sh"
    elif [[ -f $PWD/src/version.sh ]]; then
        # shellcheck disable=SC1090
        . "$PWD/src/version.sh"
    else
        DEFAULT_SING_BOX_STABLE_VERSION=${DEFAULT_SING_BOX_STABLE_VERSION:-v1.13.8}
    fi
}

install_normalize_core_version() {
    if type normalize_core_version >/dev/null 2>&1; then
        normalize_core_version "$1"
    else
        printf 'v%s' "${1#v}"
    fi
}

apply_install_core_version_policy() {
    [[ $is_core_file ]] && return
    if [[ $IS_USER_CORE_VERSION_SPECIFIED == true ]]; then
        is_core_ver=$(install_normalize_core_version "$is_core_ver")
        INSTALL_VERSION_POLICY_MESSAGE="Using user-specified sing-box version: $is_core_ver"
    elif [[ $IS_USE_LATEST_VERSION == true ]]; then
        INSTALL_VERSION_POLICY_MESSAGE="Using latest sing-box release. This may introduce breaking changes."
    else
        is_core_ver=$DEFAULT_SING_BOX_STABLE_VERSION
        INSTALL_VERSION_POLICY_MESSAGE="Using pinned stable sing-box version: $is_core_ver"
    fi
}

# wget wrapper. TLS certificate verification is enabled by default.
_wget() {
    local wget_opts=()
    [[ $proxy ]] && export https_proxy=$proxy
    [[ $insecure_download ]] && wget_opts+=("--no-check-certificate")
    wget "${wget_opts[@]}" "$@"
}

verify_https_url() {
    case $1 in
    https://*) ;;
    *) err "拒绝非 HTTPS 下载地址: $1" ;;
    esac
}

download_to_file() {
    local url=$1
    local output=$2
    verify_https_url "$url"
    _wget -t 3 -q -O "$output" "$url"
}

verify_sha256() {
    local file=$1
    local expected=${2#sha256:}
    local actual
    [[ -f $file ]] || err "无法校验不存在的文件: $file"
    [[ $expected ]] || err "缺少 SHA256 校验值: $file"
    if type -P sha256sum >/dev/null; then
        actual=$(sha256sum "$file" | awk '{print $1}')
    elif type -P shasum >/dev/null; then
        actual=$(shasum -a 256 "$file" | awk '{print $1}')
    else
        err "缺少 sha256sum 或 shasum, 无法校验下载文件."
    fi
    [[ $actual == "$expected" ]] || err "SHA256 校验失败: $file"
}

# install.sh 必须能独立运行，两个入口由 release-tag-namespace.sh 共同验证。
sh_release_tag() {
    local num=${1#"$is_sh_tag_prefix"}
    num=${num#v}
    [[ $num =~ ^[0-9]+(\.[0-9]+)+$ ]] || return 1
    printf '%sv%s\n' "$is_sh_tag_prefix" "$num"
}

sh_display_version() {
    local tag
    tag=$(sh_release_tag "$1") || return 1
    printf '%s\n' "${tag#"$is_sh_tag_prefix"}"
}

version_compare() {
    awk -v x="${1#v}" -v y="${2#v}" 'BEGIN {
        n=split(x,a,"[.]"); m=split(y,b,"[.]")
        for (i=1; i<=n || i<=m; i++) {
            if (a[i]+0 != b[i]+0) { print (a[i]+0 > b[i]+0 ? 1 : -1); exit }
        }
        print 0
    }'
}

# 初装时 jq 可能尚未就绪。只取顶层发布项或 assets 数组的直接字段。
github_json() {
    local asset=${1:-}
    if type -P jq >/dev/null; then
        jq -sr --arg asset "$asset" '
            if length != 1 then error("invalid response") else .[0] end |
            if $asset != "" then
                .assets[] | select(.name == $asset) | .digest | strings | select(test("\\Asha256:[0-9a-f]{64}\\z"))
            elif type == "array" then length, (.[] |
                select(.draft == false and .prerelease == false) |
                .tag_name | strings | select(test("^sing-box-v[0-9]+(\\.[0-9]+)+\\z")))
            else error("expected array") end'
        return
    fi
    LC_ALL=C awk -v asset="$asset" '
        function token(    t) {
            while (sub(/^[[:space:]]+/, "", line) || !length(line))
                if (!length(line) && (getline line) <= 0) return ""
            if (!match(line, /^("([^"\\[:cntrl:]]|\\(["\\\/bfnrt]|u[0-9a-fA-F]{4}))*"|true|false|null|-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?|[][{}:,])/)) exit 1
            t=substr(line,1,RLENGTH); line=substr(line,RLENGTH+1); return t
        }
        function value(t,mode,    end,k,v,f) {
            if (t!="{" && t!="[") {
                if (t=="" || t ~ /^[]}:,]$/) exit 1
                return
            }
            end=(t=="{" ? "}" : "]")
            v=token()
            if (v==end) return
            do {
                if (t=="{") {
                    if (v !~ /^"/ || token()!=":") exit 1
                    k=substr(v,2,length(v)-2); v=token(); f[k]=v
                }
                if (mode=="list") {
                    if (v!="{") exit 1
                    count++; value(v,"item")
                } else if (mode=="root" && k=="assets" && v=="[") value(v,"list")
                else value(v,"")
                v=token()
                if (v==end) break
                if (v!=",") exit 1
                v=token()
            } while (1)
            if (mode!="item") return
            if (asset!="" && f["name"]=="\"" asset "\"" && f["digest"] ~ /^"sha256:[0-9a-f]+"$/)
                print substr(f["digest"],2,length(f["digest"])-2)
            if (asset=="" && f["draft"]=="false" && f["prerelease"]=="false" && f["tag_name"] ~ /^"sing-box-v[0-9]+(\.[0-9]+)+"$/)
                tags=tags "\n" substr(f["tag_name"],2,length(f["tag_name"])-2)
        }
        BEGIN {
            first=token()
            if (first!=(asset=="" ? "[" : "{")) exit 1
            value(first,asset=="" ? "list" : "root")
            if (token()!="") exit 1
            if (asset=="") print (count+0) tags
        }'
}

latest_sh_tag() {
    local MAX_RELEASE_PAGES=10 page json rows count tag best=
    for ((page=1; page<=MAX_RELEASE_PAGES; page++)); do
        json=$(_wget -qO- "https://api.github.com/repos/${is_sh_repo}/releases?per_page=30&page=${page}&v=$RANDOM") || return 1
        rows=$(github_json <<<"$json") || return 1
        {
            read -r count || return 1
            while IFS= read -r tag; do
                [[ $tag ]] || continue
                if [[ ! $best || $(version_compare "${tag#"$is_sh_tag_prefix"}" "${best#"$is_sh_tag_prefix"}") == 1 ]]; then
                    best=$tag
                fi
            done
        } <<<"$rows"
        ((count < 30)) && break
    done
    [[ $best ]] || return 1
    printf '%s\n' "$best"
}

get_github_asset_digest() {
    local repo=$1
    local tag=$2
    local asset=$3
    local api json_file digest
    if [[ $tag == "latest" ]]; then
        api="https://api.github.com/repos/${repo}/releases/latest?v=$RANDOM"
    else
        api="https://api.github.com/repos/${repo}/releases/tags/${tag}?v=$RANDOM"
    fi
    json_file="$tmpdir/github-${repo//\//-}-${tag}.json"
    download_to_file "$api" "$json_file" || return 1
    digest=$(github_json "$asset" <"$json_file") || return 1
    [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    echo "$digest"
}

get_release_checksum_sha256() {
    local checksum_url=$1
    local asset=$2
    local checksum_file=$3
    local digest
    download_to_file "$checksum_url" "$checksum_file" || return 1
    digest=$(awk -v asset="$asset" '($2 == asset || $2 == "*" asset) { print $1; exit }' "$checksum_file")
    [[ $digest ]] || err "无法在 checksum 文件中找到: $asset"
    echo "$digest"
}

# print a message
msg() {
    case $1 in
    warn)
        ui_warn "$2"
        return
        ;;
    err)
        ui_error "$2"
        return
        ;;
    ok)
        ui_ok "$2"
        return
        ;;
    esac

    ui_print "${2:-$*}"
}

add_plan_item() {
    local section=$1
    shift
    PLAN_ITEMS+=("${section}|$*")
}

print_plan_section() {
    local section=$1
    local item item_section item_text
    ui_print "$section:"
    for item in "${PLAN_ITEMS[@]}"; do
        item_section=${item%%|*}
        item_text=${item#*|}
        [[ $item_section == "$section" ]] && ui_print "- $item_text"
    done
    ui_blank
}

build_install_plan() {
    PLAN_ITEMS=()
    if [[ $IS_UPDATE_SCRIPT == true ]]; then
        local source="https://github.com/${is_sh_repo}/releases (sing-box-v*)"
        [[ $local_install ]] && source=$PWD
        add_plan_item "Downloads" "management script from $source"
        add_plan_item "Files to write" "$is_sh_dir/"
        add_plan_item "Files to write" "$is_sh_bin"
        add_plan_item "Files to write" "${is_sh_bin/$is_core/sb}"
        return 0
    fi

    add_plan_item "System" "OS: ${is_os_name:-Unknown}"
    add_plan_item "System" "Arch: ${is_arch:-unknown}"
    add_plan_item "System" "Init: ${is_init_system:-unknown}"
    add_plan_item "System" "Package manager: ${is_package_manager:-unknown}"

    if [[ $is_core_file ]]; then
        add_plan_item "Downloads" "sing-box core package from local file: $is_core_file"
    elif [[ ${IS_USE_LATEST_VERSION:-false} == true ]]; then
        add_plan_item "Downloads" "sing-box core package from GitHub latest release: https://github.com/${is_core_repo}/releases"
        add_plan_item "Downloads" "release version will be resolved during execution because --latest was specified"
    elif [[ $is_core_ver ]]; then
        add_plan_item "Downloads" "sing-box core package from GitHub release $is_core_ver: https://github.com/${is_core_repo}/releases"
    else
        add_plan_item "Downloads" "sing-box core package from pinned stable release $DEFAULT_SING_BOX_STABLE_VERSION: https://github.com/${is_core_repo}/releases"
    fi
    if [[ $local_install ]]; then
        add_plan_item "Downloads" "management script from local directory: $PWD"
    else
        add_plan_item "Downloads" "management script package from GitHub release: https://github.com/${is_sh_repo}/releases"
    fi
    add_plan_item "Downloads" "jq binary from GitHub release if jq is still unavailable after dependency installation"
    add_plan_item "Downloads" "checksum / digest source: GitHub release asset digest and jq sha256sum.txt"
    add_plan_item "Downloads" "download source: HTTPS-only GitHub release URLs"
    add_plan_item "Downloads" "temp directory: ${tmpdir:-${TMPDIR:-/tmp}/sing-box-install.xxxxxx}"

    add_plan_item "Files to write" "$is_core_dir/"
    add_plan_item "Files to write" "$is_core_dir/bin/$is_core"
    add_plan_item "Files to write" "$is_sh_dir/"
    add_plan_item "Files to write" "$is_conf_dir/"
    add_plan_item "Files to write" "$is_config_json"
    add_plan_item "Files to write" "$is_log_dir/"
    add_plan_item "Files to write" "$is_sh_bin"
    add_plan_item "Files to write" "${is_sh_bin/$is_core/sb}"
    add_plan_item "Files to write" "$is_shell_profile"
    add_plan_item "Files to write" "/usr/bin/jq when jq is not already installed"
    if [[ $is_init_system == systemd ]]; then
        add_plan_item "Files to write" "/etc/systemd/system/$is_core.service"
        add_plan_item "Files to write" "/lib/systemd/system/$is_core.service"
        add_plan_item "Services" "create: $is_core.service"
        add_plan_item "Services" "enable: $is_core.service"
        add_plan_item "Services" "start: $is_core.service"
    else
        add_plan_item "Files to write" "/etc/init.d/$is_core"
        add_plan_item "Services" "create: /etc/init.d/$is_core"
        add_plan_item "Services" "add to default runlevel"
        add_plan_item "Services" "start: $is_core"
    fi

    add_plan_item "Ports" "none by default"
    add_plan_item "Ports" "protocol ports will be opened only after user explicitly adds an inbound from the menu"
}

print_install_plan() {
    if [[ $IS_UPDATE_SCRIPT == true ]]; then
        ui_print "Update Script Plan"
        print_plan_section "Downloads"
        print_plan_section "Files to write"
        ui_print "Configs: untouched"
        ui_print "Services: untouched"
        return 0
    fi
    ui_print "Install Plan"
    ui_blank
    print_plan_section "System"
    print_plan_section "Downloads"
    print_plan_section "Files to write"
    print_plan_section "Services"
    print_plan_section "Ports"
}

confirm_install_plan() {
    local reply
    [[ $IS_ASSUME_YES == true ]] && return 0
    ui_print_inline "是否继续安装？ [y/N，q 取消]: "
    read -r reply || reply=
    case $reply in
    y | Y)
        return 0
        ;;
    q | Q)
        ui_warn "已取消安装。"
        exit_and_del_tmpdir ok
        ;;
    *)
        ui_warn "已取消安装。"
        exit_and_del_tmpdir ok
        ;;
    esac
}

run_or_plan() {
    local description=$1
    shift
    if [[ $IS_DRY_RUN == true ]]; then
        add_plan_item "Execution" "$description"
        return 0
    fi
    "$@"
}

write_or_plan_file() {
    local path=$1
    shift
    if [[ $IS_DRY_RUN == true ]]; then
        add_plan_item "Files to write" "$path"
        return 0
    fi
    "$@"
}

download_or_plan_asset() {
    local description=$1
    shift
    if [[ $IS_DRY_RUN == true ]]; then
        add_plan_item "Downloads" "$description"
        return 0
    fi
    download "$@"
}

# show help msg
show_help() {
    cat <<EOF
Usage: $0 [-f xxx | -l | -p xxx | -v xxx | --latest | --update-script | --dry-run | --plan | --yes | -h]
  -f, --core-file <path>          自定义 $is_core_name 文件路径, e.g., -f /root/$is_core-linux-amd64.tar.gz
  -l, --local-install             本地获取安装脚本, 使用当前目录
  -p, --proxy <addr>              使用代理下载, e.g., -p http://127.0.0.1:2333
  -v, --core-version <ver>        自定义 $is_core_name 版本, e.g., -v v1.13.8
      --latest                    显式使用最新 $is_core_name release; 默认使用 pinned stable (${DEFAULT_SING_BOX_STABLE_VERSION:-v1.13.8})
      --update-script             仅更新管理脚本与命令入口，保留配置与服务状态
      --dry-run                   仅输出安装计划, 不修改系统
      --plan                      等同于 --dry-run
      --yes                       跳过安装计划确认, 适用于自动化
      --insecure-download         禁用 TLS 证书校验下载, 仅用于受限网络; 仍会校验 SHA256
  -h, --help                      显示此帮助界面

EOF

    exit 0
}

# install dependent pkg
install_pkg() {
    cmd_not_found=
    for i in "$@"; do
        [[ ! $(type -P "$i") ]] && cmd_not_found="$cmd_not_found,$i"
    done
    if [[ $cmd_not_found ]]; then
        pkg=${cmd_not_found//,/ }
        msg warn "安装依赖包 >${pkg}"
        if [[ $cmd =~ apk ]]; then
            apk update &>/dev/null
            # shellcheck disable=SC2086
            apk add $pkg &>/dev/null && : >"$is_pkg_ok"
        else
            # shellcheck disable=SC2086
            if ! $cmd install -y $pkg &>/dev/null; then
                [[ $cmd =~ yum ]] && yum install epel-release -y &>/dev/null
                if [[ $cmd =~ zypper ]]; then
                    $cmd --non-interactive refresh &>/dev/null
                else
                    $cmd update -y &>/dev/null
                fi
                # shellcheck disable=SC2086
                $cmd install -y $pkg &>/dev/null && : >"$is_pkg_ok"
            else
                : >"$is_pkg_ok"
            fi
        fi
    else
        : >"$is_pkg_ok"
    fi
}

# download file
download() {
    case $1 in
    core)
        if [[ ! $is_core_ver ]]; then
            if [[ ${IS_USE_LATEST_VERSION:-false} == true ]]; then
                is_core_ver=$(_wget -qO- "https://api.github.com/repos/${is_core_repo}/releases/latest?v=$RANDOM" | grep tag_name | grep -E -o 'v([0-9.]+)')
            else
                is_core_ver=$DEFAULT_SING_BOX_STABLE_VERSION
            fi
        fi
        asset="${is_core}-${is_core_ver:1}-linux-${is_arch}.tar.gz"
        [[ $is_core_ver ]] && link="https://github.com/${is_core_repo}/releases/download/${is_core_ver}/${asset}"
        digest=$(get_github_asset_digest "$is_core_repo" "$is_core_ver" "$asset") || err "无法获取 $asset 的有效 SHA256 digest."
        name=$is_core_name
        tmpfile=$tmpcore
        is_ok=$is_core_ok
        ;;
    sh)
        asset=code.tar.gz
        is_sh_latest_ver=$(latest_sh_tag) || err "获取 ${is_core_name} 脚本最新版本失败."
        link=https://github.com/${is_sh_repo}/releases/download/${is_sh_latest_ver}/${asset}
        digest=$(get_github_asset_digest "$is_sh_repo" "$is_sh_latest_ver" "$asset") || err "无法获取 $asset 的有效 SHA256 digest."
        name="$is_core_name 脚本"
        tmpfile=$tmpsh
        is_ok=$is_sh_ok
        ;;
    jq)
        asset=jq-linux-$is_arch
        link=https://github.com/jqlang/jq/releases/download/jq-1.7.1/$asset
        digest=$(get_release_checksum_sha256 "https://github.com/jqlang/jq/releases/download/jq-1.7.1/sha256sum.txt" "$asset" "$tmpdir/jq-sha256sum.txt")
        name="jq"
        tmpfile=$tmpjq
        is_ok=$is_jq_ok
        ;;
    esac

    [[ $link ]] && {
        msg warn "下载 ${name} > ${link}"
        if download_to_file "$link" "$tmpfile"; then
            verify_sha256 "$tmpfile" "$digest" || return 1
            mv -f "$tmpfile" "$is_ok"
        else
            return 1
        fi
    }
}

# get server ip
get_ip() {
    export "$(_wget -4 -qO- https://one.one.one.one/cdn-cgi/trace | grep ip=)" &>/dev/null
    [[ -z $ip ]] && export "$(_wget -6 -qO- https://one.one.one.one/cdn-cgi/trace | grep ip=)" &>/dev/null
}

# check background tasks status
check_status() {
    # dependent pkg install fail
    [[ ! -f $is_pkg_ok ]] && {
        msg err "安装依赖包失败"
        if [[ $cmd =~ apk ]]; then
            msg err "请尝试手动安装依赖包: apk update; apk add $is_pkg"
        else
            msg err "请尝试手动安装依赖包: $cmd update -y; $cmd install -y $is_pkg"
        fi
        is_fail=1
    }

    # download file status
    if [[ $is_wget ]]; then
        [[ ! -f $is_core_ok ]] && {
            msg err "下载 ${is_core_name} 失败"
            is_fail=1
        }
        [[ ! -f $is_sh_ok ]] && {
            msg err "下载 ${is_core_name} 脚本失败"
            is_fail=1
        }
        [[ ! -f $is_jq_ok ]] && {
            msg err "下载 jq 失败"
            is_fail=1
        }
    else
        [[ ! $is_fail ]] && {
            is_wget=1
            [[ ! $is_core_file ]] && download core &
            [[ ! $local_install ]] && download sh &
            [[ $jq_not_found ]] && download jq &
            get_ip
            wait
            check_status
        }
    fi

    # found fail status, remove tmp dir and exit.
    [[ $is_fail ]] && {
        exit_and_del_tmpdir
    }
}

# parameters check
pass_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
        -f | --core-file)
            [[ -z $2 ]] && {
                err "($1) 缺少必需参数, 正确使用示例: [$1 /root/$is_core-linux-amd64.tar.gz]"
            } || [[ ! -f $2 ]] && {
                err "($2) 不是一个常规的文件."
            }
            is_core_file=$2
            shift 2
            ;;
        -l | --local-install)
            [[ ! -f ${PWD}/src/core.sh || ! -f ${PWD}/$is_core.sh ]] && {
                err "当前目录 (${PWD}) 非完整的脚本目录."
            }
            local_install=1
            shift 1
            ;;
        -p | --proxy)
            [[ -z $2 ]] && {
                err "($1) 缺少必需参数, 正确使用示例: [$1 http://127.0.0.1:2333 or -p socks5://127.0.0.1:2333]"
            }
            proxy=$2
            shift 2
            ;;
        -v | --core-version)
            [[ -z $2 ]] && {
                err "($1) 缺少必需参数, 正确使用示例: [$1 v1.13.8]"
            }
            is_core_ver=$(install_normalize_core_version "$2")
            IS_USER_CORE_VERSION_SPECIFIED=true
            shift 2
            ;;
        --update-script)
            IS_UPDATE_SCRIPT=true
            shift
            ;;
        --latest)
            IS_USE_LATEST_VERSION=true
            shift 1
            ;;
        --insecure-download)
            insecure_download=1
            warn "已启用不安全下载模式: TLS 证书校验被禁用, 但下载文件仍会执行 SHA256 校验."
            shift 1
            ;;
        --dry-run | --plan)
            IS_DRY_RUN=true
            shift 1
            ;;
        --yes)
            IS_ASSUME_YES=true
            shift 1
            ;;
        -h | --help)
            show_help
            ;;
        *)
            ui_error "($*) 为未知参数..."
            show_help
            ;;
        esac
    done
    if [[ $IS_UPDATE_SCRIPT == true && ( $IS_USE_LATEST_VERSION == true || $IS_USER_CORE_VERSION_SPECIFIED == true || $is_core_file ) ]]; then
        err "--update-script 与 --core-file、--core-version、--latest 互斥."
    fi
    [[ $is_core_ver && $is_core_file ]] && {
        err "无法同时自定义 ${is_core_name} 版本和 ${is_core_name} 文件."
    }
    [[ $IS_USE_LATEST_VERSION == true && $IS_USER_CORE_VERSION_SPECIFIED == true ]] && {
        err "Cannot use --latest and --core-version at the same time."
    }
    [[ $IS_USE_LATEST_VERSION == true && $is_core_file ]] && {
        err "无法同时使用 --latest 和自定义 ${is_core_name} 文件."
    }
}

# exit and remove tmpdir
exit_and_del_tmpdir() {
    [[ ${tmpdir:-} ]] && rm -rf "$tmpdir"
    [[ ! ${1:-} ]] && {
        msg err "哦豁.."
        msg err "安装过程出现错误..."
        ui_print "反馈问题) https://github.com/${is_sh_repo}/issues"
        ui_blank
        exit 1
    }
    exit 0
}

show_install_complete() {
    msg ok "$is_core_name installed successfully."
    msg ok "No inbound protocol has been created by default."
    msg ok "No proxy protocol has been created automatically."
    msg ok "Use the menu to add AnyTLS, Reality, TUIC, Hysteria2, Trojan, Shadowsocks, VMess, or other supported protocols."
    msg ok "$is_core_name 已安装完成。"
    msg ok "当前未自动创建任何代理协议配置。"
    msg ok "请在主菜单中手动选择需要添加的协议，例如 AnyTLS、Reality、TUIC、Hysteria2、Trojan、Shadowsocks、VMess 等。"
}

open_main_menu_if_interactive() {
    if [ -t 0 ] && [ -t 1 ]; then
        "$is_sh_bin" main
    else
        msg ok "Run '$is_core' or 'sb' to open the menu and add a protocol."
    fi
}

install_mode_text() {
    if [[ $IS_DRY_RUN == true && $IS_ASSUME_YES == true ]]; then
        printf '%s\n' "dry-run+assume-yes"
    elif [[ $IS_DRY_RUN == true ]]; then
        printf '%s\n' "dry-run"
    elif [[ $IS_ASSUME_YES == true ]]; then
        printf '%s\n' "assume-yes"
    else
        printf '%s\n' "interactive"
    fi
}

show_install_header() {
    ui_title "sing-box 安装向导"
    ui_dim "Mode: $(install_mode_text) | Init: ${is_init_system:-unknown} | Arch: ${is_arch:-unknown} | Package: ${is_package_manager:-unknown}"
    ui_blank
    [[ ${INSTALL_VERSION_POLICY_MESSAGE:-} ]] && ui_info "$INSTALL_VERSION_POLICY_MESSAGE"
}

copy_local_runtime() {
    cp -a LICENSE README.md install.sh sing-box.sh src "$1/"
}

execute_install() {
    # start installing...
    msg warn "开始安装..."
    [[ $is_core_ver ]] && msg warn "${is_core_name} 版本: ${yellow}$is_core_ver${none}"
    [[ $proxy ]] && msg warn "使用代理: ${yellow}$proxy${none}"
    # create tmpdir
    run_or_plan "create temp directory $tmpdir" mkdir -p "$tmpdir"
    # if is_core_file, copy file
    [[ $is_core_file ]] && {
        write_or_plan_file "$is_core_ok" cp -f "$is_core_file" "$is_core_ok"
        msg warn "${yellow}${is_core_name} 文件使用 > $is_core_file${none}"
    }
    # local dir install sh script
    [[ $local_install ]] && {
        : >"$is_sh_ok"
        msg warn "${yellow}本地获取安装脚本 > $PWD ${none}"
    }

    if [[ $is_systemd ]]; then
        if ! timedatectl set-ntp true &>/dev/null; then
            # Used by src/core.sh after it is sourced.
            # shellcheck disable=SC2034
            is_ntp_on=1
        fi
    fi

    # install dependent pkg
    if [[ $cmd =~ apk ]]; then
        # Alpine: force install full versions to replace BusyBox applets
        apk update &>/dev/null
        # shellcheck disable=SC2086
        apk add $is_pkg &>/dev/null && : >"$is_pkg_ok"
    else
        # shellcheck disable=SC2086
        install_pkg $is_pkg
    fi
    is_wget=$(type -P wget)
    if type -P update-ca-certificates >/dev/null; then
        update-ca-certificates &>/dev/null || true
    fi

    # jq
    if [[ $(type -P jq) ]]; then
        : >"$is_jq_ok"
    else
        jq_not_found=1
    fi
    # if wget installed. download core, sh, jq, get ip
    [[ $is_wget ]] && {
        [[ ! $is_core_file ]] && download_or_plan_asset "sing-box core package" core &
        [[ ! $local_install ]] && download_or_plan_asset "management script package" sh &
        [[ $jq_not_found ]] && download_or_plan_asset "jq binary" jq &
        get_ip
    }

    # waiting for background tasks is done
    wait

    # check background tasks status
    check_status

    # test $is_core_file
    if [[ $is_core_file ]]; then
        mkdir -p "$tmpdir/testzip"
        if ! tar zxf "$is_core_ok" --strip-components 1 -C "$tmpdir/testzip" &>/dev/null; then
            msg err "${is_core_name} 文件无法通过测试."
            exit_and_del_tmpdir
        fi
        [[ ! -f $tmpdir/testzip/$is_core ]] && {
            msg err "${is_core_name} 文件无法通过测试."
            exit_and_del_tmpdir
        }
    fi

    # get server ip.
    [[ ! $ip ]] && {
        msg err "获取服务器 IP 失败."
        exit_and_del_tmpdir
    }

    ensure_backup_functions_loaded
    init_backup_transaction install

    # create sh dir...
    write_or_plan_file "$is_sh_dir/" safe_ensure_dir "$is_sh_dir"

    # copy sh file or unzip sh zip file.
    if [[ $local_install ]]; then
        write_or_plan_file "$is_sh_dir/" copy_local_runtime "$is_sh_dir" || err "本地脚本安装失败."
    else
        write_or_plan_file "$is_sh_dir/" backup_path_before_write "$is_sh_dir"
        write_or_plan_file "$is_sh_dir/" tar zxf "$is_sh_ok" -C "$is_sh_dir"
    fi

    # create core bin dir
    write_or_plan_file "$is_core_dir/bin/" safe_ensure_dir "$is_core_dir/bin"
    # copy core file or unzip core zip file
    if [[ $is_core_file ]]; then
        write_or_plan_file "$is_core_dir/bin/$is_core" safe_copy_contents "$tmpdir/testzip" "$is_core_dir/bin"
    else
        write_or_plan_file "$is_core_dir/bin/$is_core" backup_path_before_write "$is_core_bin"
        write_or_plan_file "$is_core_dir/bin/$is_core" tar zxf "$is_core_ok" --strip-components 1 -C "$is_core_dir/bin"
    fi

    # add aliases
    write_or_plan_file "$is_shell_profile" safe_update_shell_aliases "$is_shell_profile"

    # core command
    write_or_plan_file "$is_sh_bin" safe_link_file "$is_sh_dir/$is_core.sh" "$is_sh_bin"
    write_or_plan_file "${is_sh_bin/$is_core/sb}" safe_link_file "$is_sh_dir/$is_core.sh" "${is_sh_bin/$is_core/sb}"

    # jq
    [[ $jq_not_found ]] && write_or_plan_file "/usr/bin/jq" safe_copy_file "$is_jq_ok" /usr/bin/jq

    # chmod
    safe_chmod_path +x "$is_core_bin" "$is_sh_dir/$is_core.sh"
    [[ -e /usr/bin/jq ]] && chmod +x /usr/bin/jq

    # create log dir
    write_or_plan_file "$is_log_dir/" safe_ensure_dir "$is_log_dir"

    # show a tips msg
    msg ok "生成配置文件..."

    # create service
    load systemd.sh
    # Used by src/core.sh after it is sourced.
    # shellcheck disable=SC2034
    is_new_install=1
    install_service $is_core &>/dev/null

    # create condf dir
    safe_ensure_dir "$is_conf_dir"

    load core.sh
    # create the base config only; protocol configs are added from the menu.
    create config.json
    # wait for background tasks (e.g., OpenRC service start)
    wait
    finalize_backup_transaction
    show_install_complete
    open_main_menu_if_interactive
    # remove tmp dir and exit.
    exit_and_del_tmpdir ok
}

stage_script_update() {
    local f dep
    for dep in tar jq; do
        type -P "$dep" >/dev/null || err "缺少依赖: $dep"
    done
    type -P sha256sum >/dev/null || type -P shasum >/dev/null || err "缺少 SHA256 校验工具."
    [[ $local_install ]] || type -P wget >/dev/null || err "缺少依赖: wget"
    prepare_tmpdir
    local stage=$tmpdir/staged-sh
    mkdir "$stage" || err "无法创建暂存目录."
    if [[ $local_install ]]; then
        copy_local_runtime "$stage" || err "本地脚本暂存失败."
    else
        download sh && [[ -s $is_sh_ok ]] || err "脚本下载失败."
        tar zxf "$is_sh_ok" -C "$stage" || err "脚本解压失败."
    fi
    [[ -d $stage/src && ! -L $stage/src ]] || err "无效的 src 目录."
    for f in LICENSE README.md install.sh sing-box.sh src/{backup,bbr,caddy,cert,core,dns,download,firewall,help,import,init,log,systemd,tuic,tuic_port_hopping,version}.sh; do
        [[ -f $stage/$f && -s $stage/$f && ! -L $stage/$f ]] || err "缺少有效的运行文件: $f"
    done
    for f in "$stage/sing-box.sh" "$stage/install.sh" "$stage"/src/*.sh; do
        bash -n "$f" || err "暂存脚本语法校验失败: $f"
    done
    chmod +x "$stage/sing-box.sh" || err "无法设置脚本执行权限."
    is_sh_ver=$(awk -F= '/^is_sh_ver=/ {print $2}' "$stage/sing-box.sh")
    [[ $is_sh_ver =~ ^v[0-9]+(\.[0-9]+)+$ ]] || err "暂存脚本版本无效."
    local repo
    repo=$(awk -F= '/^is_sh_owner=/ { owner=$2 }
        /^is_sh_repo=/ { sub(/\$\{is_sh_owner\}/,owner,$2); print $2 }' "$stage/src/init.sh")
    [[ $repo == "$is_sh_repo" ]] || err "暂存脚本仓库不匹配: $repo"
    if [[ ! $local_install && $(sh_release_tag "$is_sh_ver") != "$is_sh_latest_ver" ]]; then
        err "脚本版本与发布标签不一致."
    fi
}

abort_script_update() {
    local rc=$1 orig_txn_dir=$2 manifest=$2/manifest.json
    trap - EXIT
    trap '' INT TERM
    IS_UPDATE_SCRIPT_TXN_PENDING=false
    IS_BACKUP_ACTIVE=false
    BACKUP_TRANSACTION_DIR=
    IS_LAST_BACKUP_TXN_DIR=$orig_txn_dir
    ui_error "更新失败，正在恢复 $orig_txn_dir"
    if ! IS_BACKUP_ROLLBACK_SKIP_SERVICES=true rollback_backup_transaction_dir "$orig_txn_dir" --yes; then
        rollback_validate_manifest "$manifest" && rollback_preflight_backup_files "$orig_txn_dir" "$manifest" &&
            rollback_apply_manifest "$orig_txn_dir" "$manifest" || {
            printf '自动恢复失败，请手工救援：\ntxn=%q\n' "$orig_txn_dir" >&2
            cat >&2 <<'RESCUE'
sh_rel="$(jq -r '.files[] | select(.path == "/etc/sing-box/sh") | .backup_path' "$txn/manifest.json")"
IS_BACKUP_ROLLBACK_SKIP_SERVICES=true bash -c '. "$1/$2/src/backup.sh"; rollback_backup_transaction_dir "$1" --yes' _ "$txn" "$sh_rel"
RESCUE
        }
    fi
    command rm -rf -- "$tmpdir"
    case $rc in
    130 | 143) exit "$rc" ;;
    *) exit 1 ;;
    esac
}

execute_script_update() {
    local sb_bin=${is_sh_bin/$is_core/sb} target
    [[ $is_core_dir == /*/sing-box && $is_sh_dir == "$is_core_dir/sh" && -d $is_sh_dir && ! -L $is_sh_dir ]] ||
        err "脚本目录不安全: $is_sh_dir"
    for target in "$is_sh_bin" "$sb_bin"; do
        [[ ! -d $target ]] || err "命令路径不能是目录: $target"
    done
    stage_script_update
    . "$tmpdir/staged-sh/src/backup.sh" || err "无法加载备份模块."
    local IS_BACKUP_RETURN_ERRORS=true
    IS_BACKUP_ACTIVE=false
    init_backup_transaction update-sh || err "无法创建备份事务."
    local -r orig_txn_dir=$IS_BACKUP_TXN_DIR
    for target in "$is_sh_dir" "$is_sh_bin" "$sb_bin"; do
        backup_path_before_write "$target" || err "快照失败: $target"
    done
    write_backup_transaction_manifest "$orig_txn_dir" &&
        rollback_validate_manifest "$orig_txn_dir/manifest.json" &&
        rollback_preflight_backup_files "$orig_txn_dir" "$orig_txn_dir/manifest.json" || err "快照清单写入或校验失败."

    # 从首次写入到提交完成，信号和普通失败都由 EXIT 恢复同一事务。
    local IS_UPDATE_SCRIPT_TXN_PENDING=true
    trap 'rc=$?; if [[ $IS_UPDATE_SCRIPT_TXN_PENDING == true ]]; then abort_script_update "$rc" "$orig_txn_dir"; fi' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    command rm -rf -- "$is_sh_dir"/* "$is_sh_dir"/.[!.]* "$is_sh_dir"/..?* || exit 1
    cp -a "$tmpdir/staged-sh/." "$is_sh_dir/" || exit 1
    safe_link_file "$is_sh_dir/$is_core.sh" "$is_sh_bin" || exit 1
    safe_link_file "$is_sh_dir/$is_core.sh" "$sb_bin" || exit 1
    finalize_backup_transaction || exit 1
    IS_UPDATE_SCRIPT_TXN_PENDING=false
    trap 'command rm -rf -- "$tmpdir"' EXIT
    printf '[OK] update-script completed ver=%s repo=%s tx_id=%s path=%s\n' \
        "$is_sh_ver" "$is_sh_repo" "${orig_txn_dir##*/}" "$orig_txn_dir"
}

# main
main() {
    [[ $# -gt 0 ]] && pass_args "$@"

    if [[ $IS_UPDATE_SCRIPT != true ]]; then
        load_install_version_policy
        apply_install_core_version_policy
        detect_install_environment
        show_install_header
    fi
    build_install_plan
    print_install_plan

    [[ $IS_DRY_RUN == true ]] && exit_and_del_tmpdir ok

    confirm_install_plan
    ensure_root_for_execution
    check_install_state
    if [[ $IS_UPDATE_SCRIPT == true ]]; then
        execute_script_update
        return
    fi
    prepare_tmpdir
    execute_install
}

if [[ ${IS_INSTALL_LIB_ONLY:-false} != true ]]; then
    main "$@"
fi
