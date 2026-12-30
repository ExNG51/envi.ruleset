#!/usr/bin/env bash
set -eo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
is_core=sing-box
is_core_name=sing-box
is_core_dir=$root/etc/sing-box
is_sh_dir=$is_core_dir/sh
is_sh_bin=$root/usr/local/bin/sing-box
sb=$root/usr/local/bin/sb
is_sh_repo=ExNG51/envi.ruleset
is_sh_tag_prefix=sing-box-
is_sh_ver=v1.36
mkdir -p "$is_sh_dir" "$root/usr/local/bin" "$root/package"
cp -a LICENSE README.md install.sh sing-box.sh src "$is_sh_dir/"
sed 's/^is_sh_ver=.*/is_sh_ver=v1.36/' sing-box.sh >"$is_sh_dir/sing-box.sh"
chmod +x "$is_sh_dir/sing-box.sh"
cp -a "$is_sh_dir/." "$root/package/"
sed 's/^is_sh_ver=.*/is_sh_ver=v1.37/' sing-box.sh >"$root/package/sing-box.sh"
chmod -x "$root/package/sing-box.sh"
echo '# new version' >>"$root/package/src/core.sh"
touch "$is_sh_dir/.old" "$is_sh_dir/obsolete"
cp -a "$is_sh_dir" "$root/before"
ln -s "$is_sh_dir/sing-box.sh" "$is_sh_bin"
ln -s "$is_sh_bin" "$sb"

. src/backup.sh
. src/core.sh
load() { . "$is_sh_dir/src/$1"; }
err() { echo "$*" >&2; return 1; }
_green() { echo "$*"; }
msg() { echo "$*"; }
rollback_service_action() { touch "$root/service"; }
_wget() {
    case $6 in
    */releases/tags/sing-box-v1.37\?*)
        printf '{"assets":[{"name":"code.tar.gz","digest":"sha256:%s"}]}' "$hash" >"$5" ;;
    */releases/download/sing-box-v1.37/code.tar.gz) cp "$root/release" "$5" ;;
    *) return 1 ;;
    esac
}
pack() { tar czf "$root/release" -C "$root/package" .; }
run_update() {
    if type -P sha256sum >/dev/null; then
        hash=$(sha256sum "$root/release" | awk '{print $1}')
    else
        hash=$(shasum -a 256 "$root/release" | awk '{print $1}')
    fi
    main update sh v1.37 >"$root/log" 2>&1
}
assert_restored() {
    diff -r "$root/before" "$is_sh_dir"
    grep -qx 'is_sh_ver=v1.36' "$is_sh_dir/sing-box.sh"
    [[ -x $is_sh_dir/sing-box.sh && $(readlink "$is_sh_bin") == "$is_sh_dir/sing-box.sh" ]] || exit 1
    [[ $(readlink "$sb") == "$is_sh_bin" && ! -e $root/service ]] || exit 1
}
expect_failure() {
    if run_update || grep -q '更新成功' "$root/log"; then
        cat "$root/log" >&2
        exit 1
    fi
    [[ $IS_BACKUP_ACTIVE == false ]] || exit 1
    assert_restored
}

pack
run_update
grep -q '更新成功' "$root/log"
grep -qx 'is_sh_ver=v1.37' "$is_sh_dir/sing-box.sh"
[[ -x $is_sh_bin && -x $sb && ! -e $is_sh_dir/.old && ! -e $is_sh_dir/obsolete ]] || exit 1
txn=$(rollback_latest_dir)
jq -e --arg d "$is_sh_dir" --arg a "$is_sh_bin" --arg b "$sb" \
    '([.files[].path]|sort) == ([$d,$a,$b]|sort)' "$txn/manifest.json" >/dev/null
main rollback --yes >/dev/null
assert_restored

# 父目录已有快照时，后续写子文件也不能覆盖它。
init_backup_transaction parent
backup_path_before_write "$is_sh_dir"
echo changed >"$is_sh_dir/sing-box.sh"
safe_chmod_path +x "$is_sh_dir/sing-box.sh"
finalize_backup_transaction
main rollback --yes >/dev/null
assert_restored

previous=$(cat "$is_backup_dir/latest")
printf 'invalid archive' >"$root/release"
expect_failure
rm "$root/package/src/tuic.sh"
pack
expect_failure
[[ $(cat "$is_backup_dir/latest") == "$previous" ]] || exit 1
cp src/tuic.sh "$root/package/src/"
pack
ln() { touch "$root/link-failed"; return 1; }
expect_failure
[[ -f $root/link-failed ]] || exit 1
unset -f ln
mv() {
    if [[ $3 == */latest && $IS_BACKUP_OPERATION == update-sh ]]; then touch "$root/finalize-failed"; return 1; fi
    command mv "$@"
}
expect_failure
[[ -f $root/finalize-failed ]] || exit 1
mv() {
    [[ $3 != */latest ]] || return 1
    command mv "$@"
}
previous=$(cat "$is_backup_dir/latest")
expect_failure
[[ $(cat "$is_backup_dir/latest") == "$previous" ]] || exit 1
echo '[PASS] real update sh, rollback, bad archives, link and finalize failures'
