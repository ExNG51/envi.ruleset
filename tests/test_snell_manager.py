import os
import subprocess
import textwrap
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPT = REPO_ROOT / "vps" / "snell-manager.sh"


def run_bash(body: str, stdin: str = "") -> subprocess.CompletedProcess[str]:
    body = textwrap.dedent(body)
    script = textwrap.dedent(
        f"""
        set -Eeuo pipefail
        source "{SCRIPT}"
        {body}
        """
    )
    return subprocess.run(
        ["bash", "-c", script],
        input=stdin,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=REPO_ROOT,
        check=False,
    )


def run_script(*args: str, env=None) -> subprocess.CompletedProcess[str]:
    run_env = os.environ.copy()
    if env:
        run_env.update(env)
    return subprocess.run(
        ["bash", str(SCRIPT), *args],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=REPO_ROOT,
        env=run_env,
        check=False,
    )


def run_script_via_bash_c(*args: str, env=None) -> subprocess.CompletedProcess[str]:
    run_env = os.environ.copy()
    if env:
        run_env.update(env)
    return subprocess.run(
        ["bash", "-c", SCRIPT.read_text(), "--", *args],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=REPO_ROOT,
        env=run_env,
        check=False,
    )


class SnellManagerTests(unittest.TestCase):
    def assert_success(self, result: subprocess.CompletedProcess[str]) -> None:
        self.assertEqual(
            result.returncode,
            0,
            msg=f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )

    def test_read_prompt_can_write_to_caller_variable_named_value(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            probe() {
                local value=""
                read_prompt value "value: " <<< "custom-port"
                printf "%s" "$value"
            }
            probe
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "custom-port")

    def test_read_secret_can_write_to_caller_variable_named_value(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            probe() {
                local value=""
                read_secret value "secret: " <<< "custom-psk"
                printf "%s" "$value"
            }
            probe
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.strip(), "custom-psk")

    def test_read_secret_treats_q_as_literal_secret(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            secret=""
            read_secret secret "secret: " <<< "q"
            printf "secret=%s" "$secret"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.strip(), "secret=q")

    def test_read_secret_or_cancel_returns_cancel_code(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            secret=""
            if read_secret_or_cancel secret "secret: " <<< "q"; then
                printf "unexpected-success"
            else
                printf "rc=%s secret=%s" "$?" "$secret"
            fi
            """
        )
        self.assert_success(result)
        self.assertTrue(result.stdout.endswith("rc=130 secret="))

    def test_source_mode_paths_remain_overrideable(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            SNELL_CONFIG_DIR="${tmp_dir}/snell"
            SNELL_CONFIG_FILE="${SNELL_CONFIG_DIR}/server.conf"
            SNELL_VERSION_FILE="${SNELL_CONFIG_DIR}/version.txt"
            printf "%s\n%s\n%s" \
                "${SNELL_CONFIG_DIR}" \
                "${SNELL_CONFIG_FILE}" \
                "${SNELL_VERSION_FILE}"
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stderr, "")
        self.assertTrue(result.stdout.splitlines()[0].endswith("/snell"))
        self.assertTrue(result.stdout.splitlines()[1].endswith("/snell/server.conf"))
        self.assertTrue(result.stdout.splitlines()[2].endswith("/snell/version.txt"))

    def test_freeze_snell_paths_makes_paths_readonly(self) -> None:
        result = run_bash(
            """
            if [[ "$(type -t freeze_snell_paths)" != "function" ]]; then
                printf "missing freeze_snell_paths" >&2
                exit 97
            fi
            SNELL_CONFIG_DIR="$(mktemp -d)"
            freeze_snell_paths
            if (SNELL_CONFIG_DIR="/tmp/other") 2>/dev/null; then
                printf "unexpected-mutable"
            else
                printf "readonly"
            fi
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stderr, "")
        self.assertEqual(result.stdout, "readonly")

    def test_prompt_port_uses_q_not_zero_for_cancel(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            is_port_in_use() { return 1; }
            get_config_port() { return 1; }
            port=""
            if prompt_port port 16386 <<< $'0\\nq'; then
                printf "unexpected-success"
            else
                printf "rc=%s port=%s" "$?" "$port"
            fi
            """
        )
        self.assert_success(result)
        self.assertIn("端口格式无效", result.stderr)
        self.assertTrue(result.stdout.endswith("rc=130 port="))

    def test_choose_version_uses_zero_for_back(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            version=""
            if choose_snell_version version <<< "0"; then
                printf "unexpected-success"
            else
                printf "rc=%s version=%s" "$?" "$version"
            fi
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.splitlines()[-1], "rc=130 version=")

    def test_default_value_prompt_mentions_enter_default_and_q_cancel(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            is_port_in_use() { return 1; }
            get_config_port() { return 1; }
            read_prompt_or_cancel() {
                local __target="$1" __prompt="$2"
                printf "%s" "${__prompt}"
                printf -v "${__target}" "%s" ""
            }
            port=""
            prompt_port port 16386
            """
        )
        self.assert_success(result)
        self.assertIn("回车使用默认值，q 取消", result.stdout)

    def test_run_menu_action_converts_failures_to_menu_continuation(self) -> None:
        result = run_bash(
            """
            failing_action() { return 42; }
            run_menu_action "失败动作" failing_action
            printf "rc=%s" "$?"
            """
        )
        self.assert_success(result)
        self.assertIn("rc=0", result.stdout)
        self.assertIn("[ERROR] 失败动作 执行失败", result.stderr)

    def test_run_menu_action_converts_cancel_to_menu_continuation(self) -> None:
        result = run_bash(
            """
            cancelled_action() { return "${RETURN_TO_MENU}"; }
            run_menu_action "取消动作" cancelled_action
            printf "rc=%s" "$?"
            """
        )
        self.assert_success(result)
        self.assertIn("rc=0", result.stdout)
        self.assertIn("[WARN] 取消动作 已取消", result.stderr)

    def test_ui_labels_are_english_and_warn_error_use_stderr(self) -> None:
        result = run_bash(
            """
            ui_init_colors
            ui_info "info message"
            ui_ok "success message"
            ui_warn "warning message"
            ui_error "error message"
            """
        )
        self.assert_success(result)
        self.assertIn("[i] info message", result.stdout)
        self.assertIn("[OK] success message", result.stdout)
        self.assertIn("[WARN] warning message", result.stderr)
        self.assertIn("[ERROR] error message", result.stderr)

    def test_no_color_disables_ansi_output(self) -> None:
        result = run_bash(
            """
            NO_COLOR=1
            FORCE_COLOR=
            ui_init_colors
            ui_ok "plain"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.strip(), "[OK] plain")
        self.assertNotIn("\\x1b", result.stdout)

    def test_force_color_can_enable_ansi_output(self) -> None:
        result = run_bash(
            """
            NO_COLOR=
            FORCE_COLOR=1
            ui_init_colors
            ui_ok "colored"
            """
        )
        self.assert_success(result)
        self.assertIn("\x1b[32m[OK]\x1b[0m colored", result.stdout)

    def test_help_is_stdout_only_without_tty_noise(self) -> None:
        result = run_script("--help", env={"NO_COLOR": "1"})
        self.assert_success(result)
        self.assertIn("Snell Server 统一管理脚本", result.stdout)
        self.assertEqual(result.stderr, "")

    def test_bash_c_invocation_executes_main_and_shows_help(self) -> None:
        result = run_script_via_bash_c("--help", env={"NO_COLOR": "1"})
        self.assert_success(result)
        self.assertIn("Snell Server 统一管理脚本", result.stdout)
        self.assertEqual(result.stderr, "")

    def test_title_has_no_extra_blank_lines_without_color(self) -> None:
        result = run_bash(
            """
            NO_COLOR=1
            ui_init_colors
            ui_title "Title" "v1"
            """
        )
        self.assert_success(result)
        lines = result.stdout.splitlines()
        self.assertEqual(lines[0], "=" * 60)
        self.assertEqual(lines[1].strip(), "Title")
        self.assertEqual(lines[2].strip(), "Version: v1")
        self.assertEqual(lines[3], "=" * 60)
        self.assertEqual(len(lines[1]) - len("Title"), (60 - len("Title")) // 2)
        self.assertEqual(len(lines[2]) - len("Version: v1"), (60 - len("Version: v1")) // 2)

    def test_menu_item_uses_dot_numbering(self) -> None:
        result = run_bash(
            """
            ui_menu_item 1 "安装"
            ui_menu_item 10 "卸载"
            ui_menu_item 0 "退出"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.splitlines(), ["  1. 安装", " 10. 卸载", "  0. 退出"])

    def test_ui_text_width_counts_cjk_as_double_width(self) -> None:
        result = run_bash(
            """
            printf "%s\\n" "$(ui_text_width "服务状态")"
            printf "%s\\n" "$(ui_text_width "IPv6")"
            printf "%s\\n" "$(ui_text_width "obfs-host")"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.splitlines(), ["8", "4", "9"])

    def test_ui_kv_aligns_mixed_cjk_and_ascii_labels(self) -> None:
        result = run_bash(
            """
            ui_kv "服务状态" "inactive"
            ui_kv "二进制版本" "5.0.1"
            ui_kv "IPv6" "false"
            ui_kv "obfs-host" "example.com"
            """
        )
        self.assert_success(result)
        self.assertEqual(
            result.stdout.splitlines(),
            [
                "服务状态          inactive",
                "二进制版本        5.0.1",
                "IPv6              false",
                "obfs-host         example.com",
            ],
        )

    def test_status_line_includes_port_version_protocol_and_legacy_state(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
            SNELL_VERSION_FILE="${tmp_dir}/version.txt"
            OLD_SNELL_CONFIG_FILE="${tmp_dir}/legacy.conf"
            OLD_SNELL_SERVICE_FILE="${tmp_dir}/legacy.service"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:16386
            psk = secret
            version = 5
            EOF
            printf '5.0.1\\n' > "${SNELL_VERSION_FILE}"
            build_status_line
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        self.assertIn("Snell: inactive", result.stdout)
        self.assertIn("Port: 16386", result.stdout)
        self.assertIn("Version: 5.0.1", result.stdout)
        self.assertIn("Protocol: v5", result.stdout)
        self.assertIn("Legacy: no", result.stdout)

    def test_show_client_config_does_not_pause_by_default(self) -> None:
        result = run_bash(
            """
            SNELL_CONFIG_FILE="$(mktemp)"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:16386
            psk = secret
            version = 5
            EOF
            SNELL_VERSION_FILE="$(mktemp)"
            printf '5.0.1\\n' > "${SNELL_VERSION_FILE}"
            get_server_ip() { printf 'SERVER_IP'; }
            show_client_config
            rm -f "${SNELL_CONFIG_FILE}" "${SNELL_VERSION_FILE}"
            """
        )
        self.assert_success(result)
        self.assertIn("[WARN] 下面会显示包含敏感凭据", result.stderr)
        self.assertIn("psk=***", result.stdout)
        self.assertNotIn("psk=secret", result.stdout)
        self.assertNotIn("按回车键继续", result.stdout + result.stderr)

    def test_ui_confirm_token_accepts_only_exact_token(self) -> None:
        rejected = run_bash(
            """
            PROMPT_FD=0
            if ui_confirm_token "确认删除？" "DELETE" <<< "delete"; then
                printf "unexpected-success"
            else
                printf "rejected"
            fi
            """
        )
        self.assert_success(rejected)
        self.assertEqual(rejected.stdout, "rejected")

        accepted = run_bash(
            """
            PROMPT_FD=0
            if ui_confirm_token "确认删除？" "DELETE" <<< "DELETE"; then
                printf "accepted"
            else
                printf "unexpected-reject"
            fi
            """
        )
        self.assert_success(accepted)
        self.assertEqual(accepted.stdout, "accepted")

    def test_ui_confirm_or_default_and_yes_return_only_status(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            ui_confirm_or_default "默认 no？" "n" true || printf "default_no=%s\\n" "$?"
            ui_confirm_or_default "默认 yes？" "y" true && printf "default_yes=0\\n"
            ui_confirm_or_yes "assume yes？" "n" true && printf "assume_yes=0\\n"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.splitlines(), ["default_no=1", "default_yes=0", "assume_yes=0"])

    def test_main_initializes_prompt_input_before_argument_parsing(self) -> None:
        result = run_bash(
            """
            UI_PROMPT_FD=99
            PROMPT_FD=99
            parse_arguments() {
                printf "fd=%s prompt=%s" "${UI_PROMPT_FD}" "${PROMPT_FD}"
                exit 0
            }
            main
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "fd=0 prompt=0")

    def test_prompt_obfs_allows_q_cancel_when_hint_says_q_cancel(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            obfs=""
            host=""
            if prompt_obfs obfs host "off" "" <<< "q"; then
                printf "unexpected-success"
            else
                printf "rc=%s obfs=%s host=%s" "$?" "$obfs" "$host"
            fi
            """
        )
        self.assert_success(result)
        self.assertTrue(result.stdout.endswith("rc=130 obfs= host="))

    def test_protocol_and_v6_option_validators_match_documented_values(self) -> None:
        result = run_bash(
            """
            for value in 4 5 6; do
                validate_protocol_version "${value}" && printf "protocol=%s ok\n" "${value}"
            done
            for value in 3 7; do
                validate_protocol_version "${value}" || printf "protocol=%s rejected\n" "${value}"
            done
            for value in default unshaped unsafe-raw; do
                validate_snell_mode "${value}" && printf "mode=%s ok\n" "${value}"
            done
            for value in default prefer-ipv4 prefer-ipv6 ipv4-only ipv6-only; do
                validate_dns_ip_preference "${value}" && printf "dns=%s ok\n" "${value}"
            done
            """
        )
        self.assert_success(result)
        self.assertEqual(
            result.stdout.splitlines(),
            [
                "protocol=4 ok",
                "protocol=5 ok",
                "protocol=6 ok",
                "protocol=3 rejected",
                "protocol=7 rejected",
                "mode=default ok",
                "mode=unshaped ok",
                "mode=unsafe-raw ok",
                "dns=default ok",
                "dns=prefer-ipv4 ok",
                "dns=prefer-ipv6 ok",
                "dns=ipv4-only ok",
                "dns=ipv6-only ok",
            ],
        )

    def test_build_listen_value_preserves_v5_and_supports_v6_dual_stack(self) -> None:
        result = run_bash(
            """
            printf "v5-ipv4=%s\n" "$(build_listen_value 16386 false 5)"
            printf "v5-ipv6=%s\n" "$(build_listen_value 16386 true 5)"
            printf "v6-ipv4=%s\n" "$(build_listen_value 16386 false 6)"
            printf "v6-dual=%s\n" "$(build_listen_value 16386 true 6)"
            """
        )
        self.assert_success(result)
        self.assertEqual(
            result.stdout.splitlines(),
            [
                "v5-ipv4=0.0.0.0:16386",
                "v5-ipv6=::0:16386",
                "v6-ipv4=0.0.0.0:16386",
                "v6-dual=0.0.0.0:16386,[::]:16386",
            ],
        )

    def test_show_client_config_detects_official_v6_config(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
            SNELL_VERSION_FILE="${tmp_dir}/missing-version.txt"
            SNELL_BINARY_PATH="${tmp_dir}/snell-server"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:7177,[::]:7177
            psk = abcdefghijkl
            mode = default
            dns = 1.1.1.1
            dns-ip-preference = default
            EOF
            cat > "${SNELL_BINARY_PATH}" <<'EOF'
            #!/usr/bin/env bash
            printf 'snell-server v6.0.0 (test)\\n'
            EOF
            chmod +x "${SNELL_BINARY_PATH}"
            get_server_ip() { printf '203.0.113.10'; }
            hostname() { printf 'edge'; }
            service_state() { printf 'active'; }
            show_client_config false
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        self.assertIn("协议版本          6", result.stdout)
        self.assertIn("IPv6              true", result.stdout)
        self.assertIn("version=6", result.stdout)

    def test_v6_client_fragment_omits_server_and_v4_only_options(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
            SNELL_VERSION_FILE="${tmp_dir}/version.txt"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:7177,[::]:7177
            psk = abcdefghijkl
            ipv6 = true
            dns = 1.1.1.1
            obfs = off
            tfo = true
            version = 6
            mode = unsafe-raw
            dns-ip-preference = prefer-ipv4
            EOF
            printf '6.0.0rc\\n' > "${SNELL_VERSION_FILE}"
            get_server_ip() { printf '203.0.113.10'; }
            hostname() { printf 'edge'; }
            service_state() { printf 'active'; }
            show_client_config false
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        client_line = result.stdout.splitlines()[-1]
        self.assertIn("psk=***", client_line)
        self.assertIn("version=6", client_line)
        self.assertIn("tfo=true", client_line)
        self.assertIn("ecn=true", client_line)
        self.assertNotIn("mode=", client_line)
        self.assertNotIn("reuse=", client_line)
        self.assertNotIn("obfs=", client_line)
        self.assertNotIn("dns-ip-preference=", client_line)

    def test_v4_and_v5_client_fragments_preserve_existing_option_order(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
            SNELL_VERSION_FILE="${tmp_dir}/version.txt"
            get_server_ip() { printf '203.0.113.10'; }
            hostname() { printf 'edge'; }
            service_state() { printf 'active'; }
            for protocol_version in 4 5; do
                cat > "${SNELL_CONFIG_FILE}" <<EOF
            [snell-server]
            listen = 0.0.0.0:7177
            psk = legacy-secret
            ipv6 = false
            dns = 1.1.1.1
            obfs = http
            obfs-host = gateway.icloud.com
            tfo = true
            version = ${protocol_version}
            EOF
                printf '%s.0.0\\n' "${protocol_version}" > "${SNELL_VERSION_FILE}"
                show_client_config false
            done
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        client_lines = [
            line for line in result.stdout.splitlines() if " = snell, " in line
        ]
        self.assertEqual(
            client_lines,
            [
                "edge = snell, 203.0.113.10, 7177, psk=***, version=4, "
                "tfo=true, reuse=true, ecn=true, obfs=http, "
                "obfs-host=gateway.icloud.com",
                "edge = snell, 203.0.113.10, 7177, psk=***, version=5, "
                "tfo=true, reuse=true, ecn=true, obfs=http, "
                "obfs-host=gateway.icloud.com",
            ],
        )

    def test_legacy_reader_detects_official_v6_config(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            OLD_SNELL_CONFIG_FILE="${tmp_dir}/config.conf"
            OLD_SNELL_VERSION_FILE="${tmp_dir}/missing-ver.txt"
            SNELL_VERSION_FILE="${tmp_dir}/missing-version.txt"
            SNELL_BINARY_PATH="${tmp_dir}/snell-server"
            cat > "${OLD_SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:7177,[::]:7177
            psk = abcdefghijkl
            mode = default
            dns = 1.1.1.1
            dns-ip-preference = default
            EOF
            cat > "${SNELL_BINARY_PATH}" <<'EOF'
            #!/usr/bin/env bash
            printf 'snell-server v6.0.0 (test)\\n'
            EOF
            chmod +x "${SNELL_BINARY_PATH}"
            systemctl() { return 1; }
            read_legacy_config
            printf 'protocol=%s ipv6=%s port=%s' \
                "${LEGACY_PROTOCOL_VERSION}" "${LEGACY_IPV6}" "${LEGACY_PORT}"
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "protocol=6 ipv6=true port=7177")

    def test_legacy_reader_uses_current_version_file_as_fallback(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            OLD_SNELL_CONFIG_FILE="${tmp_dir}/config.conf"
            OLD_SNELL_VERSION_FILE="${tmp_dir}/missing-ver.txt"
            SNELL_VERSION_FILE="${tmp_dir}/version.txt"
            SNELL_BINARY_PATH="${tmp_dir}/missing-snell-server"
            cat > "${OLD_SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:7177
            psk = legacy-psk
            EOF
            printf '5.0.1\\n' > "${SNELL_VERSION_FILE}"
            systemctl() { return 1; }
            read_legacy_config
            printf 'protocol=%s version=%s' \
                "${LEGACY_PROTOCOL_VERSION}" "${LEGACY_BINARY_VERSION}"
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "protocol=5 version=5.0.1")

    def test_protocol_detection_rejects_conflicting_sources(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
            SNELL_VERSION_FILE="${tmp_dir}/missing-version.txt"
            SNELL_BINARY_PATH="${tmp_dir}/snell-server"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:7177
            psk = abcdefghijkl
            version = 5
            EOF
            cat > "${SNELL_BINARY_PATH}" <<'EOF'
            #!/usr/bin/env bash
            printf 'snell-server v6.0.0 (test)\\n'
            EOF
            chmod +x "${SNELL_BINARY_PATH}"
            if get_config_protocol_version >/dev/null; then
                printf 'unexpected-success'
            else
                printf 'conflict'
            fi
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "conflict")

    def test_protocol_detection_rejects_unsupported_reported_version(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
            SNELL_VERSION_FILE="${tmp_dir}/version.txt"
            SNELL_BINARY_PATH="${tmp_dir}/missing-snell-server"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:7177
            psk = abcdefghijkl
            version = 7
            EOF
            printf '5.0.1\\n' > "${SNELL_VERSION_FILE}"
            if get_config_protocol_version >/dev/null; then
                printf 'unexpected-success'
            else
                printf 'unsupported'
            fi
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "unsupported")

    def test_show_client_config_refuses_protocol_conflict(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
            SNELL_VERSION_FILE="${tmp_dir}/missing-version.txt"
            SNELL_BINARY_PATH="${tmp_dir}/snell-server"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:7177
            psk = abcdefghijkl
            version = 5
            EOF
            cat > "${SNELL_BINARY_PATH}" <<'EOF'
            #!/usr/bin/env bash
            printf 'snell-server v6.0.0 (test)\\n'
            EOF
            chmod +x "${SNELL_BINARY_PATH}"
            get_server_ip() { printf '203.0.113.10'; }
            hostname() { printf 'edge'; }
            service_state() { printf 'active'; }
            if show_client_config false; then
                printf 'rc=0'
            else
                printf 'rc=%s' "$?"
            fi
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        self.assertIn("rc=1", result.stdout)
        self.assertNotIn("Surge 配置片段", result.stdout)
        self.assertNotIn("version=5", result.stdout)
        self.assertIn("协议版本", result.stderr)

    def test_show_client_config_refuses_mixed_listen_ports(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
            SNELL_VERSION_FILE="${tmp_dir}/version.txt"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:7177,[::]:8181
            psk = abcdefghijkl
            version = 6
            mode = default
            dns-ip-preference = default
            EOF
            printf '6.0.0rc\\n' > "${SNELL_VERSION_FILE}"
            service_state() { printf 'active'; }
            if show_client_config false; then
                printf 'rc=0'
            else
                printf 'rc=%s' "$?"
            fi
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        self.assertIn("rc=1", result.stdout)
        self.assertNotIn("Surge 配置片段", result.stdout)
        self.assertNotIn("port=unknown", result.stdout)
        self.assertIn("listen", result.stderr)

    def test_modify_refuses_protocol_conflict_before_prompting(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
            SNELL_VERSION_FILE="${tmp_dir}/missing-version.txt"
            SNELL_BINARY_PATH="${tmp_dir}/snell-server"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:7177
            psk = abcdefghijkl
            version = 5
            EOF
            cat > "${SNELL_BINARY_PATH}" <<'EOF'
            #!/usr/bin/env bash
            printf 'snell-server v6.0.0 (test)\\n'
            EOF
            chmod +x "${SNELL_BINARY_PATH}"
            ui_render_title() { :; }
            ui_section() { :; }
            pause_screen() { :; }
            prompt_port() { printf 'prompt-called'; return 99; }
            if modify_snell_config; then
                printf 'rc=0'
            else
                printf 'rc=%s' "$?"
            fi
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        self.assertIn("rc=1", result.stdout)
        self.assertNotIn("prompt-called", result.stdout)
        self.assertIn("协议版本", result.stderr)

    def test_modify_v6_config_changes_port_without_widening_dual_stack_listen(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)"
            SNELL_CONFIG_DIR="${tmp_dir}"
            SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
            SNELL_VERSION_FILE="${tmp_dir}/version.txt"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 127.0.0.1:7177, [fd00::42]:7177
            psk = abcdefghijkl
            mode = default
            dns = 1.1.1.1
            dns-ip-preference = prefer-ipv4
            EOF
            printf '6.0.0rc\\n' > "${SNELL_VERSION_FILE}"
            ui_render_title() { :; }
            ui_section() { :; }
            show_config_change_summary() { :; }
            pause_screen() { :; }
            prompt_port() { printf -v "$1" '%s' '8181'; }
            prompt_psk() { printf -v "$1" '%s' "$2"; }
            prompt_boolean() { printf -v "$1" '%s' "$3"; }
            prompt_dns() { printf -v "$1" '%s' "$2"; }
            prompt_obfs() { printf 'prompt-obfs-called'; return 99; }
            prompt_mode() { printf -v "$1" '%s' "${2:-default}"; }
            prompt_dns_ip_preference() { printf -v "$1" '%s' "${2:-default}"; }
            confirm_yes_no() { return 0; }
            restart_snell_service() { return 0; }
            ensure_snell_validation_dependencies() { return 0; }
            wait_for_snell_runtime_core() { return 0; }
            show_client_config() { :; }
            modify_snell_config
            printf 'listen=%s version=%s mode=%s dns-pref=%s' \
                "$(read_ini_value listen "${SNELL_CONFIG_FILE}")" \
                "$(read_ini_value version "${SNELL_CONFIG_FILE}")" \
                "$(read_ini_value mode "${SNELL_CONFIG_FILE}")" \
                "$(read_ini_value dns-ip-preference "${SNELL_CONFIG_FILE}")"
            rm -rf "${tmp_dir}"
            """
        )
        self.assert_success(result)
        self.assertNotIn("prompt-obfs-called", result.stdout)
        self.assertTrue(
            result.stdout.endswith(
                "listen=127.0.0.1:8181, [fd00::42]:8181 version=6 mode=default dns-pref=prefer-ipv4"
            )
        )

    def test_modify_ipv6_allows_default_spacing_but_rejects_custom_scope_change(self) -> None:
        result = run_bash(
            """
            tmp_dir="$(mktemp -d)" || exit 1
            trap 'rm -rf "${tmp_dir}"' EXIT
            SNELL_CONFIG_DIR="${tmp_dir}"
            SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
            SNELL_VERSION_FILE="${tmp_dir}/version.txt"
            SNELL_BINARY_PATH="${tmp_dir}/snell-server"
            is_port_in_use() { return 1; }
            restart_snell_service() { touch "${tmp_dir}/restarted"; }
            ensure_snell_validation_dependencies() { :; }
            wait_for_snell_runtime_core() { :; }
            show_client_config() { :; }
            answers=$'\\n\\nn\\n\\n\\n\\n\\n\\n'
            for ipv6_address in '[::]' '[fd00::42]'; do
                cat > "${SNELL_CONFIG_FILE}" <<EOF
            [snell-server]
            listen = 0.0.0.0:7177 , ${ipv6_address}:7177
            psk = abcdefghijkl
            dns = 1.1.1.1
            version = 6
            EOF
                rm -f "${tmp_dir}/restarted"
                if modify_snell_config <<< "${answers}"; then
                    [ "${ipv6_address}" = '[::]' ] || exit 1
                    [ "$(read_ini_value listen "${SNELL_CONFIG_FILE}")" = '0.0.0.0:7177' ] || exit 1
                    [ -f "${tmp_dir}/restarted" ] || exit 1
                else
                    [ "${ipv6_address}" = '[fd00::42]' ] || exit 1
                    [ "$(read_ini_value listen "${SNELL_CONFIG_FILE}")" = '0.0.0.0:7177 , [fd00::42]:7177' ] || exit 1
                    [ ! -e "${tmp_dir}/restarted" ] || exit 1
                fi
            done
            """
        )
        self.assert_success(result)
        self.assertIn("当前使用自定义监听地址", result.stderr)

    def test_install_defaults_to_v6_where_available_and_v5_on_armv7l(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            ui_read_raw() {
                local input
                printf '%s\\n' "$2"
                IFS= read -r -u "${UI_PROMPT_FD}" input || return 1
                printf -v "$1" '%s' "${input}"
            }
            selected=""
            for ARCH in amd64 i386 aarch64 armv7l; do
                choose_snell_version selected <<< "" || exit 1
                printf '%s=%s\\n' "${ARCH}" "${selected}"
            done
            """
        )
        self.assert_success(result)
        self.assertIn("amd64=6.0.0\n", result.stdout)
        self.assertIn("i386=6.0.0\n", result.stdout)
        self.assertIn("aarch64=6.0.0\n", result.stdout)
        self.assertIn("armv7l=5.0.1\n", result.stdout)
        self.assertEqual(result.stdout.count("默认 2，回车使用默认值"), 3)
        self.assertEqual(result.stdout.count("默认 1，回车使用默认值"), 1)

    def test_v6_presets_use_official_download_url(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            ARCH=amd64
            selected=""
            choose_snell_version selected <<< "2" || exit 1
            printf 'install=%s\\n' "${selected}"
            get_installed_binary_version() { printf '5.0.1'; }
            get_config_protocol_version() { printf '5'; }
            choose_update_version selected <<< "" || exit 1
            printf 'default-update=%s\\n' "${selected}"
            choose_update_version selected <<< "2" || exit 1
            printf 'update=%s\\n' "${selected}"
            curl() {
                printf 'url=%s\\n' "${@: -3:1}"
                return 1
            }
            stage_snell_binary "${selected}" /unused && exit 1
            exit 0
            """
        )
        self.assert_success(result)
        self.assertIn("install=6.0.0\n", result.stdout)
        self.assertIn("default-update=5.0.1\n", result.stdout)
        self.assertIn("update=6.0.0\n", result.stdout)
        self.assertIn(
            "url=https://dl.nssurge.com/snell/snell-server-v6.0.0-linux-amd64.zip",
            result.stdout,
        )

    def test_v6_download_rejects_armv7l_before_curl(self) -> None:
        result = run_bash(
            """
            ARCH=armv7l
            curl() { printf "curl-called"; return 1; }
            if download_and_install_snell_binary 6.0.0rc; then
                printf "unexpected-success"
            else
                printf "rc=%s" "$?"
            fi
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "rc=1")
        self.assertIn("Snell v6 不支持 armv7l", result.stderr)

    def test_v6_install_skips_prompt_obfs(self) -> None:
        result = run_bash(
            """
            ui_render_title() { :; }
            ui_section() { :; }
            has_legacy_layout() { return 1; }
            ensure_snell_install_dependencies() { return 0; }
            has_current_snell_installation() { return 1; }
            choose_snell_version() { printf -v "$1" "%s" "6.0.0rc"; }
            prompt_port() { printf -v "$1" "%s" "16386"; }
            prompt_psk() { printf -v "$1" "%s" "safe-psk"; }
            prompt_boolean() { printf -v "$1" "%s" "false"; }
            prompt_dns() { printf -v "$1" "%s" "1.1.1.1"; }
            prompt_obfs() { printf "prompt-obfs-called"; return 99; }
            prompt_mode() { printf -v "$1" "%s" "default"; }
            prompt_dns_ip_preference() { printf -v "$1" "%s" "default"; }
            show_config_change_summary() { :; }
            confirm_yes_no() { return 1; }
            pause_screen() { :; }
            install_or_reinstall_snell
            printf "completed"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.strip(), "completed")
        self.assertNotIn("prompt-obfs-called", result.stdout)

    def test_v6_modify_skips_prompt_obfs(self) -> None:
        result = run_bash(
            """
            SNELL_CONFIG_FILE="$(mktemp)"
            ui_render_title() { :; }
            ui_section() { :; }
            get_config_port() { printf "16386"; }
            get_config_psk() { printf "safe-psk"; }
            get_config_ipv6() { printf "false"; }
            get_config_dns() { printf "1.1.1.1"; }
            get_config_obfs() { printf "off"; }
            get_config_obfs_host() { :; }
            get_config_tfo() { printf "false"; }
            get_config_protocol_version() { printf "6"; }
            get_config_mode() { printf "default"; }
            get_config_dns_ip_preference() { printf "default"; }
            prompt_port() { printf -v "$1" "%s" "16386"; }
            prompt_psk() { printf -v "$1" "%s" "safe-psk"; }
            prompt_boolean() { printf -v "$1" "%s" "false"; }
            prompt_dns() { printf -v "$1" "%s" "1.1.1.1"; }
            prompt_obfs() { printf "prompt-obfs-called"; return 99; }
            prompt_mode() { printf -v "$1" "%s" "default"; }
            prompt_dns_ip_preference() { printf -v "$1" "%s" "default"; }
            show_config_change_summary() { :; }
            confirm_yes_no() { return 1; }
            pause_screen() { :; }
            modify_snell_config
            rm -f "${SNELL_CONFIG_FILE}"
            printf "completed"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.strip(), "completed")
        self.assertNotIn("prompt-obfs-called", result.stdout)

    def test_write_config_rejects_multiline_psk(self) -> None:
        result = run_bash(
            """
            SNELL_CONFIG_DIR="$(mktemp -d)"
            SNELL_CONFIG_FILE="${SNELL_CONFIG_DIR}/snell-server.conf"
            if write_snell_config 0.0.0.0:16386 $'bad\\nversion = 9' "1.1.1.1" off "" false 5; then
                printf "unexpected-success"
            else
                printf "rejected"
            fi
            rm -rf "${SNELL_CONFIG_DIR}"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.splitlines()[-1], "rejected")

    def test_write_config_enforces_v6_psk_byte_boundaries(self) -> None:
        result = run_bash(
            """
            mkdir() { :; }
            atomic_replace_file() { cat >/dev/null; }
            for length in 1 11 12 255 256; do
                printf -v psk "%${length}s" ""
                psk="${psk// /x}"
                if write_snell_config 0.0.0.0:16386 "${psk}" 1.1.1.1 off "" false 6 default default >/dev/null 2>&1; then
                    printf '%s=accepted\n' "${length}"
                else
                    printf '%s=rejected\n' "${length}"
                fi
            done
            utf8_psk='密钥密钥'
            if write_snell_config 0.0.0.0:16386 "${utf8_psk}" 1.1.1.1 off "" false 6 default default >/dev/null 2>&1; then
                printf 'utf8-12=accepted\n'
            else
                printf 'utf8-12=rejected\n'
            fi
            utf8_psk=''
            for ((i = 0; i < 86; i++)); do utf8_psk+='密'; done
            if write_snell_config 0.0.0.0:16386 "${utf8_psk}" 1.1.1.1 off "" false 6 default default >/dev/null 2>&1; then
                printf 'utf8-258=accepted\n'
            else
                printf 'utf8-258=rejected\n'
            fi
            """
        )
        self.assert_success(result)
        self.assertEqual(
            result.stdout.splitlines(),
            [
                "1=rejected",
                "11=rejected",
                "12=accepted",
                "255=accepted",
                "256=rejected",
                "utf8-12=accepted",
                "utf8-258=rejected",
            ],
        )

    def test_update_to_v6_rejects_invalid_psk_before_backup_or_download(self) -> None:
        result = run_bash(
            """
            SNELL_BINARY_PATH="${SCRIPT_PATH:-/bin/sh}"
            SNELL_CONFIG_FILE="$(mktemp)"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:7177
            psk = short
            version = 5
            EOF
            ui_render_title() { :; }
            ui_section() { :; }
            pause_screen() { :; }
            ensure_snell_install_dependencies() { return 0; }
            choose_update_version() { printf -v "$1" '%s' '6.0.0rc'; }
            backup_path_for_rollback() { printf 'backup-called' >&2; return 99; }
            stage_snell_binary() { printf 'download-called' >&2; return 99; }
            if update_snell_server; then
                printf 'rc=0'
            else
                printf 'rc=%s' "$?"
            fi
            rm -f "${SNELL_CONFIG_FILE}"
            """
        )
        self.assert_success(result)
        self.assertIn("rc=1", result.stdout)
        self.assertNotIn("backup-called", result.stderr)
        self.assertNotIn("download-called", result.stderr)
        self.assertIn("PSK", result.stderr)

    def test_update_rejects_mixed_listen_ports_before_backup(self) -> None:
        result = run_bash(
            """
            SNELL_BINARY_PATH=/bin/sh
            SNELL_CONFIG_FILE="$(mktemp)"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:7177,[::]:8181
            psk = abcdefghijkl
            version = 5
            EOF
            ui_render_title() { :; }
            ui_section() { :; }
            pause_screen() { :; }
            ensure_snell_install_dependencies() { return 0; }
            choose_update_version() { printf -v "$1" '%s' '5.0.1'; }
            backup_path_for_rollback() { printf 'backup-called' >&2; return 99; }
            if update_snell_server; then
                printf 'rc=0'
            else
                printf 'rc=%s' "$?"
            fi
            rm -f "${SNELL_CONFIG_FILE}"
            """
        )
        self.assert_success(result)
        self.assertIn("rc=1", result.stdout)
        self.assertNotIn("backup-called", result.stderr)
        self.assertIn("listen", result.stderr)

    def test_update_stages_artifact_before_mutating_installation(self) -> None:
        scenarios = {
            "download": "下载失败",
            "checksum": "SHA256 校验失败",
            "unzip": "解压失败",
            "missing-binary": "压缩包中未找到 snell-server",
            "downgrade": "目标版本不支持多地址监听",
            "listen-changed": "操作期间监听配置已变更",
            "restart": "旧 Snell 服务已恢复运行",
            "restart-inactive": "旧 Snell 服务未能自动恢复",
            "success": "已更新并重启",
        }
        for scenario, message in scenarios.items():
            with self.subTest(scenario=scenario):
                result = run_bash(
                    f"scenario={scenario}\n"
                    + textwrap.dedent(
                        """
                        tmp_dir="$(mktemp -d)" || exit 1
                        trap 'rm -rf "${tmp_dir}"' EXIT
                        mkdir "${tmp_dir}/stage" "${tmp_dir}/installed" || exit 1
                        export TMPDIR="${tmp_dir}/stage"
                        SNELL_CONFIG_DIR="${tmp_dir}/installed"
                        SNELL_BINARY_PATH="${SNELL_CONFIG_DIR}/snell-server"
                        SNELL_CONFIG_FILE="${SNELL_CONFIG_DIR}/snell-server.conf"
                        SNELL_VERSION_FILE="${SNELL_CONFIG_DIR}/version.txt"
                        SNELL_SERVICE_FILE="${SNELL_CONFIG_DIR}/snell.service"
                        ARCH=amd64
                        printf 'old binary\\n' > "${SNELL_BINARY_PATH}"
                        printf '6.0.0rc\\n' > "${SNELL_VERSION_FILE}"
                        printf '# custom unit\\n' > "${SNELL_SERVICE_FILE}"
                        cat > "${SNELL_CONFIG_FILE}" <<'EOF'
                        [snell-server]
                        listen = 127.0.0.1:7177, [fd00::42]:7177
                        psk = abcdefghijkl
                        version = 6
                        EOF
                        cp -R "${SNELL_CONFIG_DIR}" "${tmp_dir}/original" || exit 1
                        ensure_snell_install_dependencies() { :; }
                        ensure_snell_validation_dependencies() { :; }
                        choose_update_version() {
                            if [ "${scenario}" = downgrade ]; then
                                printf -v "$1" '%s' '5.0.1'
                            else
                                printf -v "$1" '%s' '6.0.0'
                            fi
                        }
                        show_client_config() { :; }
                        wait_for_snell_runtime_core() { [ "$1" = 7177 ]; }
                        SNELL_EXPECTED_SHA256=""
                        if [ "${scenario}" = checksum ]; then
                            SNELL_EXPECTED_SHA256="$(printf '%064d' 0)"
                        fi
                        curl() {
                            touch "${tmp_dir}/download_attempted" || return 1
                            if [ "${scenario}" = listen-changed ]; then
                                sed 's/127[.]0[.]0[.]1/192.0.2.7/' "${SNELL_CONFIG_FILE}" > "${tmp_dir}/original/snell-server.conf" || return 1
                                cp "${tmp_dir}/original/snell-server.conf" "${SNELL_CONFIG_FILE}" || return 1
                            fi
                            printf 'staged archive\\n' > "${@: -1}" || return 1
                            [ "${scenario}" != download ]
                        }
                        unzip() {
                            case "${scenario}" in
                                unzip) return 1 ;;
                                missing-binary) return 0 ;;
                                *) printf 'new binary\\n' > "${@: -1}/snell-server" ;;
                            esac
                        }
                        systemctl() {
                            printf '%s\\n' "$*" >> "${tmp_dir}/calls"
                            if [[ "${scenario}" == restart* ]] && [ "$1" = restart ] \\
                                && [ ! -f "${tmp_dir}/restart_failed" ]; then
                                touch "${tmp_dir}/restart_failed"
                                return 1
                            fi
                            if [ "${scenario}" = restart-inactive ] && [ "$1" = is-active ]; then
                                return 1
                            fi
                        }

                        if update_snell_server; then
                            [ "${scenario}" = success ] || exit 1
                            [ "$(cat "${SNELL_BINARY_PATH}")" = 'new binary' ] || exit 1
                            [ -x "${SNELL_BINARY_PATH}" ] || exit 1
                            [ "$(cat "${SNELL_VERSION_FILE}")" = '6.0.0' ] || exit 1
                            [ "$(read_ini_value listen "${SNELL_CONFIG_FILE}")" = '127.0.0.1:7177, [fd00::42]:7177' ] || exit 1
                            grep -qx 'restart snell' "${tmp_dir}/calls" || exit 1
                        elif [[ "${scenario}" == restart* ]]; then
                            for file in snell-server snell-server.conf version.txt snell.service; do
                                cmp "${SNELL_CONFIG_DIR}/${file}" "${tmp_dir}/original/${file}" || exit 1
                            done
                            [ "$(grep -cx 'restart snell' "${tmp_dir}/calls")" = 2 ] || exit 1
                            grep -qx 'is-active --quiet snell' "${tmp_dir}/calls" || exit 1
                        else
                            [ "${scenario}" != success ] || exit 1
                            diff -r "${tmp_dir}/original" "${SNELL_CONFIG_DIR}" || exit 1
                            [ ! -e "${tmp_dir}/calls" ] || exit 1
                        fi
                        if [ "${scenario}" = downgrade ]; then
                            [ ! -e "${tmp_dir}/download_attempted" ] || exit 1
                        else
                            [ -e "${tmp_dir}/download_attempted" ] || exit 1
                        fi
                        [ -z "$(ls -A "${TMPDIR}")" ] || exit 1
                        """
                    )
                )
                self.assert_success(result)
                self.assertIn(message, result.stdout + result.stderr)
                if scenario == "restart-inactive":
                    self.assertNotIn("旧 Snell 服务已恢复运行", result.stdout)

    def test_config_and_takeover_keep_listen_edited_during_confirmation(self) -> None:
        for action in ("modify_snell_config", "run_legacy_takeover"):
            with self.subTest(action=action):
                result = run_bash(
                    f"action={action}\n"
                    + textwrap.dedent(
                        """
                        tmp_dir="$(mktemp -d)" || exit 1
                        trap 'rm -rf "${tmp_dir}"' EXIT
                        SNELL_CONFIG_DIR="${tmp_dir}"
                        SNELL_CONFIG_FILE="${tmp_dir}/snell-server.conf"
                        SNELL_VERSION_FILE="${tmp_dir}/version.txt"
                        SNELL_BINARY_PATH="${tmp_dir}/snell-server"
                        OLD_SNELL_CONFIG_FILE="${tmp_dir}/config.conf"
                        OLD_SNELL_VERSION_FILE="${tmp_dir}/ver.txt"
                        OLD_SNELL_SERVICE_FILE="${tmp_dir}/snell-server.service"
                        config_file="${SNELL_CONFIG_FILE}"
                        if [ "${action}" = run_legacy_takeover ]; then
                            config_file="${OLD_SNELL_CONFIG_FILE}"
                        fi
                        write_fixture_config() {
                            cat > "${config_file}" <<EOF
                        [snell-server]
                        listen = $1:7177
                        psk = abcdefghijkl
                        dns = 1.1.1.1
                        version = 6
                        EOF
                        }
                        write_fixture_config 0.0.0.0 || exit 1
                        is_port_in_use() { return 1; }
                        ensure_snell_install_dependencies() { :; }
                        show_config_change_summary() { write_fixture_config 127.0.0.1; }
                        ui_confirm_token() { write_fixture_config 127.0.0.1; }
                        systemctl() { return 1; }
                        backup_path_for_rollback() { touch "${tmp_dir}/mutation"; }
                        write_config_from_legacy() { touch "${tmp_dir}/mutation"; }
                        if "${action}" <<< $'\\n\\n\\n\\n\\n\\n\\n\\n'; then
                            exit 1
                        fi
                        [ ! -e "${tmp_dir}/mutation" ] || exit 1
                        [ "$(read_ini_value listen "${config_file}")" = '127.0.0.1:7177' ]
                        """
                    )
                )
                self.assert_success(result)
                self.assertIn("操作期间监听配置已变更", result.stderr)

    def test_write_config_rejects_multiline_obfs_host(self) -> None:
        result = run_bash(
            """
            SNELL_CONFIG_DIR="$(mktemp -d)"
            SNELL_CONFIG_FILE="${SNELL_CONFIG_DIR}/snell-server.conf"
            if write_snell_config 0.0.0.0:16386 "psk" "1.1.1.1" tls $'a.com\\ntfo = true' false 5; then
                printf "unexpected-success"
            else
                printf "rejected"
            fi
            rm -rf "${SNELL_CONFIG_DIR}"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.splitlines()[-1], "rejected")

    def test_write_config_creates_0600_file(self) -> None:
        result = run_bash(
            """
            SNELL_CONFIG_DIR="$(mktemp -d)"
            SNELL_CONFIG_FILE="${SNELL_CONFIG_DIR}/snell-server.conf"
            write_snell_config 0.0.0.0:16386 "safe-psk" "1.1.1.1, 9.9.9.9" off "" false 5
            stat_mode="$(stat -c "%a" "${SNELL_CONFIG_FILE}" 2>/dev/null || stat -f "%Lp" "${SNELL_CONFIG_FILE}")"
            printf "mode=%s" "${stat_mode}"
            rm -rf "${SNELL_CONFIG_DIR}"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.splitlines()[-1], "mode=600")

    def test_write_config_v5_preserves_obfs(self) -> None:
        result = run_bash(
            """
            mkdir() { :; }
            atomic_replace_file() { cat; }
            write_snell_config 0.0.0.0:16386 safe-psk 1.1.1.1 http gateway.icloud.com false 5
            """
        )
        self.assert_success(result)
        self.assertIn("obfs = http", result.stdout)
        self.assertIn("obfs-host = gateway.icloud.com", result.stdout)

    def test_write_config_v6_forces_obfs_off(self) -> None:
        result = run_bash(
            """
            mkdir() { :; }
            atomic_replace_file() { cat; }
            write_snell_config 0.0.0.0:16386 abcdefghijkl 1.1.1.1 http gateway.icloud.com false 6 default default
            """
        )
        self.assert_success(result)
        self.assertIn("obfs = off", result.stdout)
        self.assertNotIn("obfs-host =", result.stdout)
        self.assertIn("version = 6", result.stdout)
        self.assertIn("mode = default", result.stdout)
        self.assertIn("dns-ip-preference = default", result.stdout)

    def test_legacy_v6_takeover_preserves_listen_and_forces_obfs_off(self) -> None:
        result = run_bash(
            """
            mkdir() { :; }
            atomic_replace_file() { cat; }
            write_systemd_service() { :; }
            LEGACY_LISTEN='[::1]:16386'
            LEGACY_PSK=abcdefghijkl
            LEGACY_DNS=1.1.1.1
            LEGACY_OBFS=http
            LEGACY_OBFS_HOST=gateway.icloud.com
            LEGACY_TFO=false
            LEGACY_PROTOCOL_VERSION=6
            LEGACY_MODE=default
            LEGACY_DNS_IP_PREFERENCE=default
            write_config_from_legacy
            """
        )
        self.assert_success(result)
        self.assertIn("listen = [::1]:16386", result.stdout)
        self.assertIn("obfs = off", result.stdout)
        self.assertNotIn("obfs-host =", result.stdout)
        self.assertIn("version = 6", result.stdout)

    def test_read_ini_value_uses_snell_server_section_and_trims(self) -> None:
        result = run_bash(
            """
            f="$(mktemp)"
            cat > "$f" <<'EOF'
            [other]
            psk = wrong

            [snell-server]
              psk = expected-value
            EOF
            read_ini_value psk "$f"
            rm -f "$f"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.strip(), "expected-value")

    def test_get_config_port_rejects_invalid_listen(self) -> None:
        result = run_bash(
            """
            SNELL_CONFIG_FILE="$(mktemp)"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:not-a-port
            EOF
            if get_config_port; then
                printf "unexpected-success"
            else
                printf "rejected"
            fi
            rm -f "${SNELL_CONFIG_FILE}"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "rejected")

    def test_get_config_port_rejects_trailing_listen_separator(self) -> None:
        result = run_bash(
            """
            SNELL_CONFIG_FILE="$(mktemp)"
            cat > "${SNELL_CONFIG_FILE}" <<'EOF'
            [snell-server]
            listen = 0.0.0.0:16386,
            EOF
            if get_config_port >/dev/null; then
                printf "unexpected-success"
            else
                printf "rejected"
            fi
            rm -f "${SNELL_CONFIG_FILE}"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "rejected")


if __name__ == "__main__":
    unittest.main()
