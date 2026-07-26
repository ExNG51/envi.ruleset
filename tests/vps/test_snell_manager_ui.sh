#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT_PATH="${REPO_ROOT}/vps/snell-manager.sh"

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_contains() {
    local haystack="$1" needle="$2"
    [[ "${haystack}" == *"${needle}"* ]] || fail "expected output to contain: ${needle}"
}

assert_not_contains() {
    local haystack="$1" needle="$2"
    [[ "${haystack}" != *"${needle}"* ]] || fail "expected output not to contain: ${needle}"
}

assert_equals() {
    local actual="$1" expected="$2"
    [[ "${actual}" == "${expected}" ]] || fail "expected '${expected}', got '${actual}'"
}

test_ui_title_centers_text_without_fixed_padding() {
    local output title_line version_line
    output="$(
        NO_COLOR=1 TERM=dumb bash -c \
            'source "$1"; ui_init_colors; ui_title "Unit Title" "v1"' \
            _ "${SCRIPT_PATH}"
    )"

    title_line="$(printf '%s\n' "${output}" | sed -n '2p')"
    version_line="$(printf '%s\n' "${output}" | sed -n '3p')"

    assert_equals "${title_line}" "                         Unit Title"
    assert_equals "${version_line}" "                        Version: v1"
}

test_prompt_port_includes_default_and_cancel_hint() {
    local function_source
    function_source="$(awk '/^prompt_port\(\)/,/^}/ { print }' "${SCRIPT_PATH}")"

    assert_contains "${function_source}" 'ui_blank'
    assert_contains "${function_source}" 'read_prompt_or_cancel value "请输入 Snell 监听端口（默认 ${default_port}，回车使用默认值，q 取消）： "'
}

test_choose_snell_version_q_cancels_without_invalid_option() {
    local output
    output="$(
        NO_COLOR=1 TERM=dumb bash -c '
            source "$1"
            ui_init_colors
            PROMPT_FD=0
            choose_snell_version selected_version <<< $'"'"'q\n0\n'"'"'
            printf "\nrc=%s\n" "$?"
        ' _ "${SCRIPT_PATH}" 2>&1
    )"

    assert_contains "${output}" "rc=130"
    assert_not_contains "${output}" "无效选项"
}

test_manage_service_q_returns_to_menu() {
    local output
    output="$(
        NO_COLOR=1 TERM=dumb bash -c '
            source "$1"
            ui_init_colors
            PROMPT_FD=0
            ui_render_title() { :; }
            build_status_line() { printf "%s\n" "Snell: active | Port: 16386 | Version: 5.0.1 | Protocol: v5 | Legacy: no"; }
            start_snell_service() { return 0; }
            stop_snell_service() { return 0; }
            restart_snell_service() { return 0; }
            manage_service <<< "q"
            printf "\nrc=%s\n" "$?"
        ' _ "${SCRIPT_PATH}" 2>&1
    )"

    assert_contains "${output}" "rc=130"
    assert_not_contains "${output}" "子菜单请使用 0 返回上一级。"
}

test_client_config_warns_before_sensitive_output_with_blank_line() {
    local tmpdir output
    tmpdir="$(mktemp -d)"
    mkdir -p "${tmpdir}/etc/snell"
    cat >"${tmpdir}/etc/snell/snell-server.conf" <<'EOF'
[snell-server]
listen = 0.0.0.0:16386
psk = secret-psk
ipv6 = false
dns = 1.1.1.1, 9.9.9.9
obfs = off
tfo = false
version = 5
EOF
    printf '5.0.1\n' > "${tmpdir}/etc/snell/version.txt"

    output="$(
        NO_COLOR=1 TERM=dumb bash -c '
            source "$1"
            ui_init_colors
            SNELL_CONFIG_DIR="$2/etc/snell"
            SNELL_CONFIG_FILE="$SNELL_CONFIG_DIR/snell-server.conf"
            SNELL_VERSION_FILE="$SNELL_CONFIG_DIR/version.txt"
            get_server_ip() { printf "%s\n" "203.0.113.10"; }
            hostname() { printf "%s\n" "edge-sn"; }
            show_client_config false
        ' _ "${SCRIPT_PATH}" "${tmpdir}" 2>&1
    )"
    rm -rf "${tmpdir}"

    assert_contains "${output}" $'[WARN] 下面会显示包含敏感凭据的客户端配置，请避免在共享屏幕、日志或工单中泄露。\n\n[i] Surge 配置片段：'
    assert_contains "${output}" "psk=***"
    assert_not_contains "${output}" "psk=secret-psk"
}

test_service_state_uses_standardized_inactive_value() {
    local output
    output="$(
        NO_COLOR=1 TERM=dumb bash -c '
            source "$1"
            systemctl() {
                if [[ "$1" == "is-active" ]]; then
                    return 1
                fi
                if [[ "$1" == "is-enabled" ]]; then
                    return 0
                fi
                return 1
            }
            service_state
        ' _ "${SCRIPT_PATH}"
    )"

    assert_equals "${output}" "inactive"
}

test_ui_title_centers_text_without_fixed_padding
test_prompt_port_includes_default_and_cancel_hint
test_choose_snell_version_q_cancels_without_invalid_option
test_manage_service_q_returns_to_menu
test_client_config_warns_before_sensitive_output_with_blank_line
test_service_state_uses_standardized_inactive_value

printf 'ok - snell-manager UI interaction tests\n'
