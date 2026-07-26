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

    def test_choose_snell_version_keeps_v5_as_default(self) -> None:
        result = run_bash(
            """
            PROMPT_FD=0
            ARCH=amd64
            selected=""
            choose_snell_version selected <<< ""
            printf "selected=%s" "${selected}"
            """
        )
        self.assert_success(result)
        self.assertTrue(result.stdout.endswith("selected=5.0.1"))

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
            if write_snell_config 16386 $'bad\\nversion = 9' false "1.1.1.1" off "" false 5; then
                printf "unexpected-success"
            else
                printf "rejected"
            fi
            rm -rf "${SNELL_CONFIG_DIR}"
            """
        )
        self.assert_success(result)
        self.assertEqual(result.stdout.splitlines()[-1], "rejected")

    def test_write_config_rejects_multiline_obfs_host(self) -> None:
        result = run_bash(
            """
            SNELL_CONFIG_DIR="$(mktemp -d)"
            SNELL_CONFIG_FILE="${SNELL_CONFIG_DIR}/snell-server.conf"
            if write_snell_config 16386 "psk" false "1.1.1.1" tls $'a.com\\ntfo = true' false 5; then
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
            write_snell_config 16386 "safe-psk" false "1.1.1.1, 9.9.9.9" off "" false 5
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
            write_snell_config 16386 safe-psk false 1.1.1.1 http gateway.icloud.com false 5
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
            write_snell_config 16386 safe-psk false 1.1.1.1 http gateway.icloud.com false 6 default default
            """
        )
        self.assert_success(result)
        self.assertIn("obfs = off", result.stdout)
        self.assertNotIn("obfs-host =", result.stdout)
        self.assertIn("version = 6", result.stdout)
        self.assertIn("mode = default", result.stdout)
        self.assertIn("dns-ip-preference = default", result.stdout)

    def test_legacy_v6_takeover_forces_obfs_off(self) -> None:
        result = run_bash(
            """
            mkdir() { :; }
            atomic_replace_file() { cat; }
            write_systemd_service() { :; }
            LEGACY_PORT=16386
            LEGACY_PSK=safe-psk
            LEGACY_IPV6=false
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


if __name__ == "__main__":
    unittest.main()
