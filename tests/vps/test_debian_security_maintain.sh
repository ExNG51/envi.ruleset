#!/usr/bin/env bash
# 可在开发机运行。安装了 Bookworm python3-apt 时额外验证真实的 APT 来源解析。
set -Eeuo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=../../vps/debian-security-maintain.sh
source "$root/vps/debian-security-maintain.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
log="$tmp/diagnostics"
apt_opts=(-q)
export NO_COLOR=1

fail() { echo "FAIL: $*" >&2; exit 1; }
contains() { [[ $1 == *"$2"* ]] || fail "缺少输出：$2"; }

test_cloud_kernel() (
    uname() {
        case $1 in
            -r) echo 6.1.0-42-cloud-amd64 ;;
            -v) echo '#1 SMP Debian 6.1.160-1 (date)' ;;
        esac
    }
    needrestart() { echo "NEEDRESTART-KSTA: 1"; }
    dpkg-query() {
        case $2 in
            *Depends*) echo linux-image-6.1.0-42-cloud-amd64 ;;
            *) echo "installed 6.1.160-2" ;;
        esac
    }
    work="$tmp"
    apt-get() { return 0; }
    apt-cache() { echo " Candidate: 6.1.160-2"; }
    dpkg() { [[ $1 == --compare-versions && $2 == "$4" ]]; }
    boot_files_present() { [[ $1 == 6.1.0-42-cloud-amd64 ]]; }
    restart_report > "$tmp/restart-result" 2>&1
    output=$(cat "$tmp/restart-result")
    contains "$output" "待重启"
    [[ $reboot_target == 6.1.0-42-cloud-amd64 ]] || fail "未将同 ABI 内核更新交给末尾确认"
    boot_files_present() { return 1; }
    restart_report > "$tmp/restart-result" 2>&1
    output=$(cat "$tmp/restart-result")
    [[ -z $reboot_target ]] || fail "引导文件异常时仍允许重启"
    contains "$output" "先检查目标内核包"
    [[ $output != *请安排维护窗口* ]] || fail "引导文件异常时误报可重启"
)

test_timer_state() (
    local redirect=no
    systemctl() {
        case "$3:${5}" in
            Unit:*) if [[ $redirect == yes ]]; then echo other.service; else echo "${5%.timer}.service"; fi ;;
            Persistent:*) echo yes ;;
            TimersCalendar:*) echo '{ OnCalendar=*-*-* 06:00:00 ; }' ;;
            UnitFileState:*) echo enabled ;;
            ActiveState:apt-daily.timer) echo active ;;
            ActiveState:*) if [[ $redirect == yes ]]; then echo active; else echo inactive; fi ;;
            *) echo tomorrow ;;
        esac
    }
    if timer_state > "$tmp/timers"; then fail "漏报单个 inactive timer"; fi
    contains "$(cat "$tmp/timers")" "apt-daily-upgrade.timer  enabled / inactive"
    redirect=yes
    if timer_state > "$tmp/timers" 2>&1; then fail "漏报 timer 触发目标异常"; fi
    contains "$(cat "$tmp/timers")" "触发目标异常"
)

test_sources() (
    work="$tmp/apt"
    mkdir -p "$work/input" "$work/sources"
    cat > "$work/test.conf" <<EOF
Dir::Etc::sourcelist "/dev/null";
Dir::Etc::sourceparts "$work/input";
EOF
    export APT_CONFIG="$work/test.conf"
    cat > "$work/input/os.sources" <<'EOF'
Types: deb deb-src
URIs: https://deb.debian.org/debian
Suites: bookworm bookworm-updates bookworm-backports
Components: main
Architectures: arm64 amd64
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Enabled: no
Types: deb
URIs: https://deb.debian.org/debian
Suites: testing
Components: main
EOF
    cat > "$work/input/extra.list" <<'EOF'
# 真实行号包含注释
deb https://deb.debian.org/debian-security bookworm-security main
deb [signed-by=/etc/apt/keyrings/vendor.gpg] https://example.invalid bookworm main
deb https://global-key.invalid bookworm main
deb https://global-key.invalid stable main
EOF
    apt_data sources "$work"
    output=$(cat "$work/sources"/debian.*)
    contains "$output" "architectures: arm64 amd64"
    contains "$output" "bookworm-security"
    contains "$(cat "$work/origins")" "codename=bookworm-security,label=Debian-Security,site=deb.debian.org"
    for excluded in backports testing example.invalid global-key.invalid deb-src; do
        [[ $output != *"$excluded"* ]] || fail "未排除 $excluded"
    done
    printf '%s\n' 'deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://private.invalid/debian bookworm main' \
        'deb [signed-by=/etc/apt/keyrings/vendor.gpg] https://private.invalid/other bookworm main' > "$work/input/mixed.list"
    if apt_data sources "$work" > /dev/null 2>&1; then fail "接受了同站点额外来源"; fi
    rm "$work/input/mixed.list"
    echo 'deb https://deb.debian.org/debian stable main' >> "$work/input/extra.list"
    if apt_data sources "$work" > /dev/null 2>&1; then fail "接受了浮动的 Debian 源"; fi
)

test_local_policy() (
    work="$tmp/policy"
    mkdir "$work"
    policy="$work/99local-security-upgrades"
    printf '%s\n' 'origin=Debian,codename=bookworm,label=Debian,site=fixture.invalid' > "$work/origins"
    policy_text > "$policy"
    # 模拟镜像改变后需要重写，文件中的运维规则必须保留。
    sed 's/site=fixture.invalid/site=old.invalid/' "$policy" > "$work/old"
    cp "$work/old" "$policy"
    printf '%s\n' 'Unattended-Upgrade::Package-Blacklist { "example"; };' >> "$policy"
    cp "$policy" "$work/before"
    apt_data() { [[ $1 == policy-preflight || $effective == yes ]]; }
    effective=no
    if (select_policy) > "$work/result" 2>&1; then fail "本地规则会在重写时丢失"; fi
    contains "$(cat "$work/result")" "Package-Blacklist"
    cmp "$policy" "$work/before"
    # 真实预检可能先因旧镜像站点退出，此时仍须显示文件和未受管字段。
    apt_data() { return 1; }
    if (select_policy) > "$work/result" 2>&1; then fail "预检冲突被忽略"; fi
    contains "$(cat "$work/result")" "Package-Blacklist"
    contains "$(cat "$work/result")" "$policy"
    apt_data() { [[ $1 == policy-preflight || $effective == yes ]]; }
    effective=yes
    select_policy
    [[ ! -e $work/owned-policy ]] || fail "自定义文件被接管"
    sed 's/Automatic-Reboot "false"/Automatic-Reboot "true"/' "$work/old" > "$policy"
    effective=no
    if (select_policy) > "$work/result" 2>&1; then fail "覆盖了管理员修改的已有设置"; fi
    contains "$(cat "$work/result")" "Automatic-Reboot"
    cp "$work/old" "$policy"
    select_policy
    cmp "$policy" "$work/owned-policy"
    printf '%s\n' '// concurrent edit' >> "$policy"
    if (configure_updates) > "$work/result" 2>&1; then fail "并发修改被覆盖"; fi
    contains "$(cat "$work/result")" "已保留"
)

test_failure_log() (
    work="$tmp/logtest"
    mkdir "$work"
    log="$work/run.log"
    # shellcheck disable=SC2329
    apt_python() { echo 'bookworm-security/main/amd64 缺少 Packages ssh://test.invalid/private /var/lib/apt/lists/test.invalid_Packages' >&2; return 1; }
    if apt_data indexes "$work" apply > "$work/output" 2>&1; then fail "吞掉了校验失败"; fi
    cmp "$log" "$work/output"
    contains "$(cat "$log")" "bookworm-security/main/amd64"
    [[ $(cat "$log") != *test.invalid* ]] || fail "日志暴露了来源地址"
)

test_rollback_respects_new_edit() (
    work=$(mktemp -d "$tmp/rollback.XXXXXX")
    policy="$tmp/rollback.conf"
    backup='' staged="$tmp/rollback.staged" pending_policy=yes timers_touched=no transaction=未开始 phase=测试
    printf 'generated\n' > "$work/policy"
    printf 'generated\n' > "$staged"
    ln "$staged" "$policy"
    printf 'administrator edit\n' > "$policy"
    if (trap exit_report EXIT; exit 1) > "$tmp/rollback-output" 2>&1; then fail "预期失败退出"; fi
    contains "$(cat "$policy")" "administrator edit"
    contains "$(cat "$tmp/rollback-output")" "已保留当前状态"
)
test_failed_create_keeps_equal_admin_file() (
    work=$(mktemp -d "$tmp/no-create.XXXXXX")
    policy="$tmp/equal.conf" staged="$tmp/new.staged"
    backup='' pending_policy=yes timers_touched=no transaction=未开始 phase=测试
    printf 'generated\n' > "$work/policy"
    cp "$work/policy" "$staged"
    cp "$work/policy" "$policy"
    if (trap exit_report EXIT; exit 1) > "$tmp/no-create-output" 2>&1; then fail "预期失败退出"; fi
    contains "$(cat "$policy")" "generated"
)
test_failed_create_keeps_equal_admin_file

test_rollback_respects_new_edit

test_local_policy
test_failure_log

test_cloud_kernel
test_timer_state
if [[ -x /usr/bin/python3 ]] && /usr/bin/python3 -I -c 'import apt_pkg' 2>/dev/null; then
    test_sources
else
    echo "SKIP: 本机无 python3-apt，跳过来源解析测试"
fi
echo "PASS"
