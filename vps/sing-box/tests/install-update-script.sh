#!/usr/bin/env bash
set -eo pipefail
self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
cd "$(dirname "$self")/.."
project=$PWD
. tests/lib/version.sh
ver=$(manager_version_from_launcher sing-box.sh)

# 每次在独立 bash 中执行真实安装入口和 EXIT/信号处理。
if [[ $1 == child ]]; then
    set +e
    root=$2
    fault=$3
    shift 3
    IS_INSTALL_LIB_ONLY=true . ./install.sh
    . "$root/paths"
    cd "$root/source" || exit 1
    export TMPDIR="$root/tmp" PATH="$root/mock:$PATH"
    ensure_root_for_execution() { :; }
    detect_install_environment() { :; }
    execute_install() { echo full >>"$root/full"; }
    _wget() {
        case "$*" in
        *'releases?per_page=30&page=1&'*)
            printf '[{"tag_name":"sing-box-%s","draft":false,"prerelease":false}]' "$ver" ;;
        *"/releases/tags/sing-box-$ver?"*)
            printf '{"assets":[{"digest":"sha256:%s","name":"code.tar.gz"}]}' "$(cat "$root/hash")" >"$5" ;;
        *"/releases/download/sing-box-$ver/code.tar.gz")
            [[ $fault != download ]] && cp "$root/code.tar.gz" "$5" ;;
        *) return 1 ;;
        esac
    }
    cp() {
        if [[ $fault == write && $2 == */staged-sh/. ]]; then return 1; fi
        command cp "$@"
    }
    ln() {
        if [[ $3 == "$sb" ]]; then
            case $fault in
            link | fallback) return 1 ;;
            die) backup_die injected; return $? ;;
            TERM | INT) kill -s "$fault" "$$"; echo continued >>"$root/unexpected" ;;
            esac
        fi
        command ln "$@"
    }
    mv() {
        if [[ $fault == manifest && $3 == */manifest.json ]]; then return 1; fi
        if [[ $3 == */latest && ( $fault == fallback || ( $fault == finalize && $IS_BACKUP_OPERATION == update-sh ) ) ]]; then return 1; fi
        command mv "$@"
    }
    main "$@"
    exit $?
fi

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
cat >"$root/paths" <<'PATHS'
is_core_dir=$root/etc/sing-box
is_sh_dir=$is_core_dir/sh
is_sh_bin=$root/usr/local/bin/sing-box
sb=$root/usr/local/bin/sb
is_core_bin=$is_core_dir/bin/sing-box
is_backup_dir=$is_core_dir/backups
is_config_json=$is_core_dir/config.json
is_conf_dir=$is_core_dir/conf
PATHS
. "$root/paths"
mkdir -p "$root"/{source,tmp,mock,usr/local/bin} "$is_core_dir/bin"
touch "$root/mock/wget" "$is_core_dir"/bin/tls.{key,cer}
chmod +x "$root/mock/wget"
cp -a LICENSE README.md install.sh sing-box.sh src "$root/source/"
touch "$root/source/forbidden"
cat >>"$root/source/src/backup.sh" <<'MOCK'
rollback_service_action() { echo "$*" >>"$root/unexpected"; }
MOCK

run_case() {
    local rc=0 expected=$1
    shift
    bash "$self" child "$root" "$@" >"$root/out" 2>&1 || rc=$?
    if [[ $rc != "$expected" || -e $root/unexpected || -n $(ls -A "$root/tmp") ]]; then
        cat "$root/out" >&2
        echo "case $* expected=$expected actual=$rc" >&2
        exit 1
    fi
}
run_case 0 fresh --yes
grep -q full "$root/full"
run_case 1 fresh --update-script --yes
run_case 0 plan --update-script --dry-run
grep -q 'Configs: untouched' "$root/out"
grep -q 'Services: untouched' "$root/out"
if grep -Eq 'core package|/bin/jq|config.json|start:' "$root/out"; then exit 1; fi
run_case 0 cancel --update-script <<<q
grep -q '取消' "$root/out"
run_case 1 conflict --update-script --latest --dry-run
run_case 1 conflict -v 1.2 --update-script --plan
run_case 1 conflict --update-script -f install.sh --plan
echo config >"$is_config_json"
run_case 1 partial --yes
grep -q 'config.json' "$root/out"
run_case 1 partial --yes --update-script
mkdir "$is_sh_dir"
run_case 1 empty --yes --update-script
echo old >"$is_sh_dir/sing-box.sh"
echo stale >"$is_sh_dir/.stale"
ln -s "$is_sh_dir/sing-box.sh" "$is_sh_bin"
mkdir "$is_conf_dir"
echo inbound >"$is_conf_dir/test.json"
echo core >"$is_core_bin"
echo original >"$sb"
run_case 1 complete --yes
grep -q -- '--update-script' "$root/out"

. src/backup.sh
. src/core.sh
err() { echo "$*" >&2; return 1; }
rollback_service_action() { echo "$*" >>"$root/unexpected"; }
protected() { cksum "$is_config_json" "$is_core_bin" "$is_conf_dir"/*.json; }
baseline=$(protected)
init_backup_transaction history
backup_path_before_write "$is_config_json"
finalize_backup_transaction
history=$IS_BACKUP_TXN_ID
assert_original() {
    [[ $(cat "$is_sh_dir/sing-box.sh") == old && -f $is_sh_dir/.stale ]]
    [[ -L $is_sh_bin && $(readlink "$is_sh_bin") == "$is_sh_dir/sing-box.sh" ]]
    [[ ! -L $sb && $(cat "$sb") == original ]]
    [[ $(protected) == "$baseline" && ! -e $root/unexpected ]]
}
pack() {
    tar czf "$root/code.tar.gz" -C "$root/source" LICENSE README.md install.sh sing-box.sh src
    if type -P sha256sum >/dev/null; then
        sha256sum "$root/code.tar.gz" | awk '{print $1}' >"$root/hash"
    else
        shasum -a 256 "$root/code.tar.gz" | awk '{print $1}' >"$root/hash"
    fi
}
pack
run_case 1 download --update-script --yes
printf 'bad' >>"$root/code.tar.gz"
run_case 1 digest --update-script --yes
grep -q 'SHA256 校验失败' "$root/out"
for module in core version tuic; do
    mv "$root/source/src/$module.sh" "$root/saved"
    pack
    run_case 1 missing --update-script --yes
    grep -q "src/$module.sh" "$root/out"
    mv "$root/saved" "$root/source/src/$module.sh"
done
echo 'if' >>"$root/source/src/version.sh"
run_case 1 syntax -l --update-script --yes
grep -q '语法校验失败' "$root/out"
cp src/version.sh "$root/source/src/version.sh"
run_case 1 manifest -l --update-script --yes
grep -q '清单写入' "$root/out"
assert_original
[[ $(cat "$is_backup_dir/latest") == "$history" ]]
if compgen -G "$is_backup_dir/*pre-rollback*" >/dev/null; then exit 1; fi

for fault in write link die finalize TERM INT fallback; do
    rc=1
    case $fault in TERM) rc=143 ;; INT) rc=130 ;; esac
    previous=$(cat "$is_backup_dir/latest")
    run_case "$rc" "$fault" -l --update-script --yes
    assert_original
    txn=$(sed -n 's/.*正在恢复 //p' "$root/out")
    [[ $txn == "$is_backup_dir/"*update-sh* ]]
    snapshot=$(jq -r '.files[0].backup_path' "$txn/manifest.json")
    [[ $(cat "$txn/$snapshot/sing-box.sh") == old ]]
    jq -e '.files|length==3' "$txn/manifest.json" >/dev/null
    latest=$(cat "$is_backup_dir/latest")
    if [[ $fault == fallback ]]; then
        [[ $latest == "$previous" ]]
    else
        [[ $latest != "$previous" && $latest == *pre-rollback* ]]
        [[ -f $is_backup_dir/$latest/manifest.json ]]
    fi
done

pack
run_case 0 remote --update-script --yes
tx_id=$(cat "$is_backup_dir/latest")
grep -Fq "[OK] update-script completed ver=$ver repo=ExNG51/envi.ruleset tx_id=$tx_id " "$root/out"
[[ -x $is_sh_bin && -L $sb && ! -e $is_sh_dir/.stale ]]
[[ $(protected) == "$baseline" ]]
manifest=$is_backup_dir/$tx_id/manifest.json
rollback_manifest_touches "$manifest" '/sh$'
(
    set -u
    unset is_sh_dir is_caddy_conf
    rollback_manifest_is_script_only "$manifest"
    [[ $(backup_relative_path "$is_core_dir/sh") == "${is_core_dir#/}/sh" ]]
)
init_backup_transaction later
backup_path_before_write "$is_sh_bin"
finalize_backup_transaction
main rollback "$tx_id" --dry-run >"$root/plan"
grep -Fq "$is_sh_dir" "$root/plan"
[[ -L $sb ]]
main rollback --yes "$tx_id" >"$root/result"
assert_original
for invalid in ../bad .. bad..id bad/id --other; do
    if main rollback "$invalid" --plan 2>/dev/null; then exit 1; fi
done
rm "$sb"
run_case 0 local -l --yes --update-script
[[ -L $sb && ! -e $is_sh_dir/forbidden && ! -e $is_sh_dir/.stale ]]
main rollback "$(cat "$is_backup_dir/latest")" --yes >"$root/result"
[[ ! -L $sb && ! -e $sb && ! -e $root/unexpected && $(protected) == "$baseline" ]]

# 保留原 main 和确认逻辑，仅替换系统探测和安装动作。
export root
uninstall() { echo called >"$root/uninstalled"; }
if get reinstall <<<y 2>"$root/copy-error"; then exit 1; fi
[[ ! -e $root/uninstalled ]]
sed '/^if .*IS_INSTALL_LIB_ONLY/,$d' install.sh >"$is_sh_dir/install.sh"
cat >>"$is_sh_dir/install.sh" <<'MOCK'
detect_install_environment() { :; }
ensure_root_for_execution() { :; }
check_install_state() { :; }
execute_install() { echo entered >>"$root/entered"; return 17; }
main "$@"
MOCK
rc=0
get reinstall <<<y >"$root/out" || rc=$?
[[ $rc == 17 && -e $root/uninstalled && -s $root/entered ]]
rc=0
bash -s -- --yes <<<"$(cat "$is_sh_dir/install.sh")" >"$root/out" || rc=$?
[[ $rc == 17 && $(wc -l <"$root/entered") -eq 2 ]]
echo '[PASS] script-only transaction, rollback and reinstall'
