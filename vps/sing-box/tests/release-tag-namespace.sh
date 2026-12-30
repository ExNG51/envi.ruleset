#!/usr/bin/env bash
set -eo pipefail
. "$(dirname "$0")/lib/repo_paths.sh"
cd "$SING_BOX_ROOT"
tmpdir=$(mktemp -d)
testdir=$tmpdir
trap 'rm -rf "$tmpdir"' EXIT
is_sh_repo=ExNG51/envi.ruleset
is_sh_tag_prefix=sing-box-
digest="sha256:$(printf '%064d' 1)"
first=$(jq -cn '[range(29) | {tag_name:"v3.0",draft:false,prerelease:false}] + [{tag_name:"sing-box-v1.9",draft:false,prerelease:false}]')
second='[{"draft":false,"tag_name":"sing-box-v1.36.1","prerelease":false,"author":{"draft":true},"body":"},\"tag_name\": ["},{"tag_name":"sing-box-v8.0","draft":true,"prerelease":false},{"draft":false,"prerelease":true,"tag_name":"sing-box-v9.0"},{"tag_name":"sing-box-v1.35","draft":false,"prerelease":false}]'
mock_wget() {
    case $2 in
    *envi.ruleset/releases\?per_page=30\&page=1\&*) echo "$first" ;;
    *page=2\&*) echo "$second" ;;
    *) return 1 ;;
    esac
}
check_parser() {
    local first=$first second=$second
    # 仅加载下载函数，不启动安装。
    awk '/^sh_release_tag\(\)/ {copy=1} /^get_github_asset_digest\(\)/ {last=1}
        copy {print} last && /^}/ {exit}' "$file" >"$testdir/lib"
    . "$testdir/lib"
    _wget() { mock_wget "$@"; }
    tmpdir=$testdir
    if [[ $parser == awk ]]; then
        type() { [[ $2 != jq ]] && builtin type "$@"; }
    fi
    for v in v1.36.1 1.36.1 sing-box-v1.36.1; do
        [[ $(sh_release_tag "$v") == sing-box-v1.36.1 ]]
        [[ $(sh_display_version "$v") == v1.36.1 ]]
    done
    if sh_release_tag v1.2-rc; then exit 1; fi
    [[ $(version_compare v1.36 v1.36.0) == 0 ]]
    [[ $(version_compare v1.9 v1.10) == -1 ]]
    [[ $(latest_sh_tag) == sing-box-v1.36.1 ]]
    for second in '[' 'invalid' "$second bad" '[]'; do
        if [[ $second == '[]' ]]; then first='[{"tag_name":"v2.0","draft":false,"prerelease":false}]'; fi
        if latest_sh_tag 2>/dev/null; then exit 1; fi
    done
    _wget() { return 22; }
    if latest_sh_tag 2>/dev/null; then exit 1; fi
    download_to_file() {
        printf '{"assets":[{"name":"other","digest":"%s"},{"digest":"%s","author":{"name":"other"},"name":"code.tar.gz"}]}' "$digest" "$test_digest" >"$2"
    }
    test_digest=$digest
    [[ $(get_github_asset_digest "$is_sh_repo" sing-box-v1.36 code.tar.gz) == "$digest" ]] || exit 1
    for test_digest in "$digest"x "${digest%?}" "${digest%?}A" "$digest"'\n' null; do
        if get_github_asset_digest repo tag code.tar.gz; then exit 1; fi
    done
    unset -f type || true
}
for file in install.sh src/download.sh; do
    for parser in jq awk; do
        check_parser
    done
done
_wget() { mock_wget "$@"; }

# 直接执行工作流的已发布分支，确保 jq 在命令替换吞掉换行前拒绝无效摘要。
awk '/^            is_draft=/,/^            fi$/' "$WORKFLOW_FILE" >"$testdir/metadata"
check_workflow() {
    printf '{"draft":false,"prerelease":false,"assets":[{"name":"code.tar.gz","digest":"%s"}]}' "$1" >"$testdir/response"
    resp_file="$testdir/response" GITHUB_OUTPUT="$testdir/output" tag=test bash -e "$testdir/metadata" >"$testdir/log" 2>&1
}
check_workflow "$digest"
grep -qx 'should_release=false' "$testdir/output"
if check_workflow "$digest"'\n'; then exit 1; fi
grep -q 'release state is invalid' "$testdir/log"

. src/core.sh
. src/download.sh
load() { :; }
msg() { echo "$*"; }
err() { echo "$*" >&2; exit 1; }
_green() { echo "$*"; }
begin_backup_transaction_if_needed() { return 1; }
download() { echo "download $*"; }
is_core_name=sing-box
is_sh_ver=v1.36.1.0
out=$(update sh)
[[ $out == *"最新版本 ($is_sh_ver, 源: $is_sh_repo)"* && $out != *download* ]]
is_sh_ver=v1.37
if (update sh) >"$tmpdir/log" 2>&1; then exit 1; fi
grep -q '拒绝自动降级' "$tmpdir/log"
for v in 1.36 v1.36 sing-box-v1.36; do
    out=$(update sh "$v")
    [[ $out == *"download sh v1.36"*"/releases/tag/sing-box-v1.36"* ]]
done
echo '[PASS] namespaced releases and digests'
