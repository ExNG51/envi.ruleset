make_tmpdir() {
    mktemp -d "${TMPDIR:-/tmp}/sing-box-download.XXXXXX" || err "创建临时目录失败."
}

verify_https_url() {
    case $1 in
    https://*) ;;
    *) err "拒绝非 HTTPS 下载地址: $1" ;;
    esac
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

download_to_file() {
    local url=$1
    local output=$2
    verify_https_url "$url"
    _wget -t 5 -q -O "$output" "$url"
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

get_latest_version() {
    case $1 in
    core)
        name=$is_core_name
        url="https://api.github.com/repos/${is_core_repo}/releases/latest?v=$RANDOM"
        ;;
    sh)
        local tag
        tag=$(latest_sh_tag) || err "获取管理脚本最新版本失败."
        latest_ver=$(sh_display_version "$tag") || err "无效的脚本版本."
        return 0
        ;;
    caddy)
        name="Caddy"
        url="https://api.github.com/repos/$is_caddy_repo/releases/latest?v=$RANDOM"
        ;;
    esac
    latest_ver=$(_wget -qO- "$url" | grep tag_name | grep -E -o 'v([0-9.]+)')
    [[ ! $latest_ver ]] && {
        err "获取 ${name} 最新版本失败."
    }
    unset name url
}

stage_script_release() {
    local stage=$1 tag=$2 f digest is_dont_auto_exit=1
    local archive=$tmpdir/sh.tar.gz
    digest=$(get_github_asset_digest "$is_sh_repo" "$tag" code.tar.gz) || return 1
    download_to_file "https://github.com/$is_sh_repo/releases/download/$tag/code.tar.gz" "$archive" || return 1
    verify_sha256 "$archive" "$digest" || return 1
    mkdir "$stage" && tar zxf "$archive" -C "$stage" || return 1
    [[ -d $stage/src && ! -L $stage/src ]] || return 1
    for f in LICENSE README.md install.sh sing-box.sh src/{backup,bbr,caddy,cert,core,dns,download,firewall,help,import,init,log,systemd,tuic,tuic_port_hopping,version}.sh; do
        [[ -f $stage/$f && -s $stage/$f && ! -L $stage/$f ]] || return 1
    done
    for f in "$stage/sing-box.sh" "$stage/install.sh" "$stage"/src/*.sh; do
        bash -n "$f" || return 1
    done
    [[ $(awk -F= '/^is_sh_ver=/ {print $2}' "$stage/sing-box.sh") == "${tag#"$is_sh_tag_prefix"}" ]] || return 1
    chmod +x "$stage/sing-box.sh"
}

download() {
    latest_ver=${2:-}
    if [[ ! $latest_ver && $1 == core ]]; then
        if [[ ${IS_USE_LATEST_VERSION:-false} == true ]]; then
            get_latest_version "$1"
        else
            latest_ver=$DEFAULT_SING_BOX_STABLE_VERSION
        fi
    elif [[ ! $latest_ver ]]; then
        get_latest_version "$1"
    fi
    local tmpdir
    tmpdir=$(make_tmpdir) || return 1
    expected_sha256=
    case $1 in
    core)
        name=$is_core_name
        asset="${is_core}-${latest_ver:1}-linux-${is_arch}.tar.gz"
        tmpfile=$tmpdir/$asset
        link="https://github.com/${is_core_repo}/releases/download/${latest_ver}/${asset}"
        expected_sha256=$(get_github_asset_digest "$is_core_repo" "$latest_ver" "$asset") || err "无法获取 $asset 的有效 SHA256 digest."
        download_file
        backup_path_before_write "$is_core_bin"
        tar zxf "$tmpfile" --strip-components 1 -C "$is_core_dir/bin"
        [[ -f $is_core_bin ]] || {
            rm -rf "$tmpdir"
            err "${name} 压缩包中未找到可执行文件."
        }
        safe_chmod_path +x "$is_core_bin"
        ;;
    sh)
        local stage=$tmpdir/staged-sh sb_bin=${is_sh_bin/$is_core/sb} tag rc=0
        # 解压和验证全部成功后才快照、替换。生产目录内不再执行 chmod。
        [[ $is_core_dir == /*/sing-box && $is_sh_dir == "$is_core_dir/sh" &&
            -d $is_sh_dir && ! -L $is_sh_dir && ! -d $is_sh_bin && ! -d $sb_bin ]] &&
            tag=$(sh_release_tag "$latest_ver") &&
            stage_script_release "$stage" "$tag" &&
            backup_path_before_write "$is_sh_dir" &&
            backup_path_before_write "$is_sh_bin" &&
            backup_path_before_write "$sb_bin" &&
            write_backup_transaction_manifest "$IS_BACKUP_TXN_DIR" &&
            rollback_validate_manifest "$IS_BACKUP_TXN_DIR/manifest.json" &&
            rollback_preflight_backup_files "$IS_BACKUP_TXN_DIR" "$IS_BACKUP_TXN_DIR/manifest.json" &&
            command rm -rf -- "$is_sh_dir"/* "$is_sh_dir"/.[!.]* "$is_sh_dir"/..?* &&
            cp -a "$stage"/{LICENSE,README.md,install.sh,sing-box.sh,src} "$is_sh_dir/" &&
            safe_link_file "$is_sh_dir/$is_core.sh" "$is_sh_bin" &&
            safe_link_file "$is_sh_dir/$is_core.sh" "$sb_bin" || rc=1
        command rm -rf -- "$tmpdir" || rc=1
        unset latest_ver expected_sha256
        return "$rc"
        ;;
    caddy)
        name="Caddy"
        asset="caddy_${latest_ver:1}_linux_${is_arch}.tar.gz"
        tmpfile=$tmpdir/$asset
        link="https://github.com/${is_caddy_repo}/releases/download/${latest_ver}/${asset}"
        expected_sha256=$(get_github_asset_digest "$is_caddy_repo" "$latest_ver" "$asset") || err "无法获取 $asset 的有效 SHA256 digest."
        download_file
        tar zxf "$tmpfile" -C "$tmpdir"
        [[ -f $tmpdir/caddy ]] || {
            rm -rf "$tmpdir"
            err "${name} 压缩包中未找到可执行文件."
        }
        safe_copy_file "$tmpdir/caddy" "$is_caddy_bin"
        safe_chmod_path 0755 "$is_caddy_bin"
        ;;
    esac
    rm -rf "$tmpdir"
    unset latest_ver expected_sha256 asset
}

download_file() {
    if ! download_to_file "$link" "$tmpfile"; then
        rm -rf "$tmpdir"
        err "\n下载 ${name} 失败.\n"
    fi
    verify_sha256 "$tmpfile" "$expected_sha256"
}
