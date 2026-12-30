#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=tests/lib/repo_paths.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/repo_paths.sh" || exit 1
cd "$SING_BOX_ROOT" || exit 1

REPO_ROOT=$SING_BOX_ROOT
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sing-box-ask-style.XXXXXX")"
ASK_SNIPPET="$TMP_DIR/ask-snippet.sh"
trap 'rm -rf "$TMP_DIR"' EXIT

# shellcheck source=tests/lib/version.sh
. "$REPO_ROOT/tests/lib/version.sh"

fail() {
    printf '[FAIL] %s\n' "$1" >&2
    exit 1
}

assert_match() {
    local pattern=$1
    local file=$2
    local description=$3

    if command -v rg >/dev/null 2>&1; then
        rg -n "$pattern" "$file" >/dev/null || fail "$description"
    else
        grep -En "$pattern" "$file" >/dev/null || fail "$description"
    fi
}

assert_no_match() {
    local pattern=$1
    local file=$2
    local description=$3

    if command -v rg >/dev/null 2>&1; then
        if rg -n "$pattern" "$file" >/dev/null; then
            fail "$description"
        fi
    else
        if grep -En "$pattern" "$file" >/dev/null; then
            fail "$description"
        fi
    fi
}

assert_contains() {
    local text=$1
    local file=$2
    local description=$3

    grep -Fq -- "$text" "$file" || fail "$description"
}

assert_not_contains() {
    local text=$1
    local file=$2
    local description=$3

    if grep -Fq -- "$text" "$file"; then
        fail "$description"
    fi
}

run_with_timeout() {
    local seconds=$1
    shift

    perl -e '
        my $seconds = shift @ARGV;
        my $pid;
        $SIG{ALRM} = sub {
            if ($pid) {
                kill "TERM", $pid;
                sleep 1;
                kill "KILL", $pid;
            }
            exit 124;
        };
        $pid = fork();
        die "fork failed: $!" unless defined $pid;
        if ($pid == 0) {
            exec @ARGV or exit 127;
        }
        alarm $seconds;
        waitpid($pid, 0);
        exit($? >> 8);
    ' "$seconds" "$@"
}

sed -n '/^ask()/,/^}/p' "$REPO_ROOT/src/core.sh" >"$ASK_SNIPPET"

for file in sing-box.sh src/*.sh tests/*.sh; do
    [[ -e $REPO_ROOT/$file ]] || continue
    bash -n "$REPO_ROOT/$file"
done

assert_not_contains '\e[91m' "$ASK_SNIPPET" \
    'ask() prompt/output fragment must not contain hardcoded red ANSI'
assert_not_contains '\e[92m' "$ASK_SNIPPET" \
    'ask() prompt/output fragment must not contain hardcoded green ANSI'
assert_not_contains '\e[0m' "$ASK_SNIPPET" \
    'ask() prompt/output fragment must not contain hardcoded reset ANSI'

assert_match '^ask_read_reply\(\)' "$REPO_ROOT/src/core.sh" \
    'ask() must route prompt input through ask_read_reply'
assert_contains 'ask_read_reply "$is_opt_input_msg"' "$ASK_SNIPPET" \
    'ask() must call ask_read_reply with the computed prompt'
assert_match '^ui_init_prompt_input\(\)' "$REPO_ROOT/src/init.sh" \
    'src/init.sh must expose prompt input initialization'
assert_match '^ui_read_raw\(\)' "$REPO_ROOT/src/init.sh" \
    'src/init.sh must expose raw prompt reading'

assert_contains 'is_ask_result=${is_tmp_list[$REPLY - 1]}' "$ASK_SNIPPET" \
    'ask() must keep list selection mapping semantics'
assert_contains 'export $is_ask_set="$is_ask_result"' "$ASK_SNIPPET" \
    'ask() must keep exporting selected list values'
assert_contains 'export $is_ask_set=$is_default_arg' "$ASK_SNIPPET" \
    'ask() must keep default value export semantics'
assert_match 'case \$REPLY in' "$REPO_ROOT/src/core.sh" \
    'main menu must still dispatch on REPLY'

assert_contains 'is_menu_exit=1' "$ASK_SNIPPET" \
    'ask() must still set is_menu_exit'
assert_contains 'is_menu_back=1' "$ASK_SNIPPET" \
    'ask() must still set is_menu_back'
assert_contains 'is_emtpy_exit' "$ASK_SNIPPET" \
    'ask() must still keep is_emtpy_exit control flow'
assert_contains 'ask_cleanup' "$ASK_SNIPPET" \
    'ask() must still call ask_cleanup'
assert_contains 'return 1' "$ASK_SNIPPET" \
    'ask() must still return 1 on menu exit/back paths'

assert_contains 'is_test port ' "$ASK_SNIPPET" \
    'ask() must still validate ports'
assert_contains 'is_current_listen_port_used "$REPLY"' "$ASK_SNIPPET" \
    'ask() must validate used listen ports through the protocol-aware helper'
assert_contains 'listen_port_used_message "$REPLY" "$(get_current_listen_network)"' "$ASK_SNIPPET" \
    'ask() must report used listen ports with explicit TCP/UDP network context'
assert_match '^is_current_listen_port_used\(\)' "$REPO_ROOT/src/core.sh" \
    'core.sh must expose the current protocol listen-port helper'
assert_match '^is_listen_port_used_for_protocol\(\)' "$REPO_ROOT/src/core.sh" \
    'core.sh must expose protocol-aware listen-port detection'
assert_match '^get_current_listen_network\(\)' "$REPO_ROOT/src/core.sh" \
    'core.sh must expose current listen network resolution'
assert_match '^listen_port_used_message\(\)' "$REPO_ROOT/src/core.sh" \
    'core.sh must expose protocol-specific used-port message'
assert_contains 'is_test path ' "$ASK_SNIPPET" \
    'ask() must still validate paths'
assert_contains 'is_test uuid ' "$ASK_SNIPPET" \
    'ask() must still validate UUID values'
assert_contains 'is_test domain ' "$ASK_SNIPPET" \
    'ask() must still validate domains'
assert_contains "is_ask_set == 'is_anytls_domain'" "$ASK_SNIPPET" \
    'ask() must still special-case AnyTLS domain validation'

assert_contains 'ui_error ' "$ASK_SNIPPET" \
    'ask() must use ui_error for validation failures'
assert_contains 'ui_info ' "$ASK_SNIPPET" \
    'ask() must use ui_info for selection/use/back prompts'
assert_match 'ui_print_inline "\$__prompt"' "$REPO_ROOT/src/core.sh" \
    'ask_read_reply fallback must keep inline prompt output when ui_read_raw is unavailable'

assert_match 'commit_server_config_with_validation' "$REPO_ROOT/src/core.sh" \
    'AnyTLS transactional config path must remain present'
assert_match '^preflight_anytls_acme\(\)' "$REPO_ROOT/src/core.sh" \
    'preflight_anytls_acme must remain present'
assert_contains 'is_anytls_acme_port=443' "$REPO_ROOT/src/core.sh" \
    'AnyTLS ACME must keep TCP 443'
assert_match '^info\(\)' "$REPO_ROOT/src/core.sh" \
    'info output path must remain present'
assert_match '^url_qr\(\)' "$REPO_ROOT/src/core.sh" \
    'url/qr output path must remain present'

# Read the exact launcher declaration so this test auto-tracks version bumps.
current_ver=$(manager_version_from_launcher "$REPO_ROOT/sing-box.sh") || \
    fail "sing-box.sh must contain exactly one valid is_sh_ver declaration"
grep -Fxq "is_sh_ver=$current_ver" "$REPO_ROOT/sing-box.sh" || \
    fail "sing-box.sh must keep the manager version at $current_ver"

default_output="$TMP_DIR/default.out"
if ! run_with_timeout 3 bash -c '
    set -euo pipefail
    repo_root=$1
    # shellcheck disable=SC1091
    . "$repo_root/src/core.sh"

    ui_print() { printf "%b\n" "$*"; }
    ui_print_inline() { printf "%b" "$*"; }
    ui_blank() { printf "\n"; }
    ui_info() { printf "[i] %s\n" "$*"; }
    ui_error() { printf "[ERROR] %s\n" "$*" >&2; }
    ui_menu_item() { printf " %2s. %s\n" "$1" "$2"; }
    show_list() { :; }
    ask_cleanup() { :; }
    _green() { printf "%s" "$*"; }

    is_main_start=1
    is_emtpy_exit=
    ask set_anytls_cert < <(printf "\n")
    printf "status=%s\n" "$?"
    printf "is_anytls_cert=%s\n" "${is_anytls_cert:-unset}"
' bash "$REPO_ROOT" >"$default_output" 2>&1; then
    cat "$default_output" >&2
    fail 'ask() must keep default-value selection behavior'
fi

assert_contains 'status=0' "$default_output" \
    'empty input must keep successful ask() status when default is available'
assert_contains 'is_anytls_cert=yes' "$default_output" \
    'empty input must still select the default AnyTLS certificate option'
assert_contains '请输入选项编号（默认 yes，回车使用默认值，0 返回，q 取消）： ' "$default_output" \
    'AnyTLS menu default prompt must advertise default, 0 back, and q cancel'

string_cancel_output="$TMP_DIR/string-cancel.out"
if ! run_with_timeout 3 bash -c '
    set -euo pipefail
    repo_root=$1
    # shellcheck disable=SC1091
    . "$repo_root/src/core.sh"

    ui_print() { printf "%b\n" "$*"; }
    ui_print_inline() { printf "%b" "$*"; }
    ui_blank() { printf "\n"; }
    ui_info() { printf "[i] %s\n" "$*"; }
    ui_warn() { printf "[WARN] %s\n" "$*" >&2; }
    ui_error() { printf "[ERROR] %s\n" "$*" >&2; }
    ask_cleanup() { :; }

    is_main_start=1
    set +e
    ask string test_value "请输入新端口:" < <(printf "q\n")
    status=$?
    set -e
    printf "status=%s\n" "$status"
    printf "is_menu_back=%s\n" "${is_menu_back:-unset}"
' bash "$REPO_ROOT" >"$string_cancel_output" 2>&1; then
    cat "$string_cancel_output" >&2
    fail 'ask() string cancel behavior must complete'
fi

assert_contains '请输入新端口（q 取消）： ' "$string_cancel_output" \
    'plain string prompts in menu context must advertise q cancellation'
assert_contains 'status=1' "$string_cancel_output" \
    'q cancellation must preserve ask() return status'
assert_contains 'is_menu_back=1' "$string_cancel_output" \
    'q cancellation must keep menu-back state'

ss_default_output="$TMP_DIR/ss-default.out"
if ! run_with_timeout 3 bash -c '
    set -euo pipefail
    repo_root=$1
    # shellcheck disable=SC1091
    . "$repo_root/src/core.sh"

    ui_print() { printf "%b\n" "$*"; }
    ui_print_inline() { printf "%b" "$*"; }
    ui_blank() { printf "\n"; }
    ui_info() { printf "[i] %s\n" "$*"; }
    ui_error() { printf "[ERROR] %s\n" "$*" >&2; }
    ui_menu_item() { printf " %2s. %s\n" "$1" "$2"; }
    show_list() { :; }
    ask_cleanup() { :; }
    _green() { printf "%s" "$*"; }

    is_main_start=1
    is_emtpy_exit=
    is_random_ss_method=2022-blake3-aes-128-gcm
    ask set_ss_method < <(printf "\n")
    printf "status=%s\n" "$?"
    printf "ss_method=%s\n" "${ss_method:-unset}"
' bash "$REPO_ROOT" >"$ss_default_output" 2>&1; then
    cat "$ss_default_output" >&2
    fail 'ask() must keep SS method default-value selection behavior in menu mode'
fi

assert_contains 'status=0' "$ss_default_output" \
    'empty input must keep successful ask() status for SS method defaults'
assert_contains 'ss_method=2022-blake3-aes-128-gcm' "$ss_default_output" \
    'empty input must still select the default SS method option'
assert_contains '请输入选项编号（默认 2022-blake3-aes-128-gcm，回车使用默认值，0 返回，q 取消）： ' "$ss_default_output" \
    'SS method menu default prompt must advertise default, 0 back, and q cancel'

back_output="$TMP_DIR/back.out"
if ! run_with_timeout 3 bash -c '
    set -uo pipefail
    repo_root=$1
    # shellcheck disable=SC1091
    . "$repo_root/src/core.sh"

    ui_print() { printf "%b\n" "$*"; }
    ui_print_inline() { printf "%b" "$*"; }
    ui_blank() { printf "\n"; }
    ui_info() { printf "[i] %s\n" "$*"; }
    ui_error() { printf "[ERROR] %s\n" "$*" >&2; }
    ui_menu_item() { printf " %2s. %s\n" "$1" "$2"; }
    show_list() { :; }
    ask_cleanup() { :; }

    is_main_start=1
    ask list is_do_manage "启动 停止 重启" "\n请选择管理操作:\n" < <(printf "0\n")
    status=$?
    printf "status=%s\n" "$status"
    printf "is_menu_back=%s\n" "${is_menu_back:-unset}"
    printf "is_do_manage=%s\n" "${is_do_manage:-unset}"
' bash "$REPO_ROOT" >"$back_output" 2>&1; then
    cat "$back_output" >&2
    fail 'ask() submenu lists must still treat 0 as menu-back'
fi

assert_contains 'status=1' "$back_output" \
    'submenu list input 0 must keep the non-zero return status'
assert_contains 'is_menu_back=1' "$back_output" \
    'submenu list input 0 must still mark a menu-back request'
assert_contains 'is_do_manage=unset' "$back_output" \
    'submenu list input 0 must not pick a list action'
assert_contains '[i] 返回上一级。' "$back_output" \
    'submenu list input 0 must still emit the informational back message'

port_output="$TMP_DIR/port.out"
if ! run_with_timeout 3 bash -c '
    set -euo pipefail
    repo_root=$1
    # shellcheck disable=SC1091
    . "$repo_root/src/core.sh"

    ui_print() { printf "%b\n" "$*"; }
    ui_print_inline() { printf "%b" "$*"; }
    ui_blank() { printf "\n"; }
    ui_info() { printf "[i] %s\n" "$*"; }
    ui_error() { printf "[ERROR] %s\n" "$*" >&2; }
    ask_cleanup() { :; }

    is_main_start=
    is_emtpy_exit=
    ask string door_port "请输入目标端口:" < <(printf "70000\n443\n")
    printf "status=%s\n" "$?"
    printf "door_port=%s\n" "${door_port:-unset}"
' bash "$REPO_ROOT" >"$port_output" 2>&1; then
    cat "$port_output" >&2
    fail 'ask() port validation must continue prompting until a valid port is provided'
fi

assert_contains '[ERROR] 请输入正确的端口，可选范围：1-65535。' "$port_output" \
    'invalid ports must still report the unified error style before retrying'
assert_contains 'status=0' "$port_output" \
    'port retry flow must still complete successfully after valid input'
assert_contains 'door_port=443' "$port_output" \
    'port retry flow must still export the accepted port value'

printf '[PASS] ask output style checks\n'
