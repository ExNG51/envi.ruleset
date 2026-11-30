#!/usr/bin/env bash
# Debian 12 Bookworm 日常维护。用法见 --help。
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

usage() {
    cat <<'EOF'
Debian 12 Bookworm 安全维护（systemd）
  sudo bash debian-security-maintain.sh             执行维护
  sudo bash debian-security-maintain.sh --dry-run   使用本机索引预演
  bash debian-security-maintain.sh --help           显示帮助

手动更新包括主库、安全库及已配置的 bookworm-updates，允许新增依赖。
每日自动更新使用 Bookworm 主库与安全库。脚本保留本地配置，不主动重启。
手动刷新限于所选 Debian 源；系统定时器按主机配置刷新索引。
需要 python3-apt；Debian 云镜像通常已安装。
退出码 0 完成（可能有待办），1 失败或缺少必要数据，2 参数错误。
EOF
}

log=''
redact_urls() {
    sed "$@" -E 's#[[:alpha:]][[:alnum:]+.-]*://[^[:space:]]+#[repo]#g; s#(mirror\+file|file|copy):/[^[:space:]]+#[repo]#g; s#(/[^[:space:]]*)?/lists/([^[:space:]]+)#[apt-index]#g'
}

message() {
    local tag=$1 color=$2
    shift 2
    if [[ -n $log ]]; then printf '%s %s\n' "$tag" "$*" | redact_urls >> "$log"; fi
    if [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-} != dumb ]]; then
        printf '\033[%sm%s\033[0m %s\n' "$color" "$tag" "$*"
    else
        printf '%s %s\n' "$tag" "$*"
    fi
}
info() { message '[i]' 36 "$@"; }
ok() { message '[OK]' 32 "$@"; }
warnings=0
warn() { warnings=$((warnings + 1)); message '[WARN]' 33 "$@" >&2; }
die() { message '[ERROR]' 31 "$@" >&2; exit 1; }
stage() { phase=$1; message '>>>' 34 "$phase"; }

# 通过 APT 的原生目标定位生效条目。保留源选项，只收窄二进制仓库及发行代号。
apt_data() {
    local rc=0 fd=1 output="$2/apt-diagnostic"
    apt_python "$@" 2>&1 | redact_urls > "$output" || rc=$?
    if ((rc)); then fd=2; fi
    if [[ -n $log ]]; then
        tee -a "$log" < "$output"
    else
        cat "$output"
    fi >&"$fd"
    if grep -q '^\[WARN\]' "$output"; then warnings=$((warnings + 1)); fi
    return "$rc"
}

apt_python() {
    /usr/bin/python3 -I - "$@" <<'PY'
from collections import Counter
import tempfile
import time
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlsplit

import apt_pkg

apt_pkg.init()
config = apt_pkg.config
work = Path(sys.argv[2])
archive_key = "/usr/share/keyrings/debian-archive-keyring.gpg"
allowed = {"bookworm", "bookworm-security", "bookworm-updates"}
base_origins = [
    "origin=Debian,codename=bookworm,label=Debian",
    "origin=Debian,codename=bookworm,label=Debian-Security",
    "origin=Debian,codename=bookworm-security,label=Debian-Security",
]
debian_sites = {suite: set() for suite in allowed}
extra_sites = set()

def fail(message):
    sys.exit(message)

def apt_targets(options, fields, *filters):
    fmt = "\t".join("$(" + name + ")" for name in fields)
    result = subprocess.check_output(["apt-get", *options, "indextargets", "--format", fmt, *filters], text=True)
    return [line.split("\t") for line in result.splitlines()]

def select(uri, suites, signing, location):
    host = urlsplit(uri).hostname or ""
    debian_host = host == "debian.org" or host.endswith(".debian.org")
    keys = signing.replace(",", " ").split()
    standard_keys = all(re.fullmatch(r"/usr/share/keyrings/debian-archive-[\w-]+\.gpg", k)
                        for k in keys if k.startswith("/"))
    has_archive_key = any(k.startswith("/") for k in keys) and standard_keys
    if (not debian_host and not has_archive_key) or not standard_keys or "-----BEGIN" in signing:
        if debian_host:
            fail(f"{location} Debian 来源使用独立密钥，请核对 Signed-By")
        extra_sites.add(host)
        print(f"[i] 排除未配置 Debian 归档密钥的额外仓库  {location}")
        return []
    selected = []
    for suite in suites:
        if suite in allowed:
            if not re.fullmatch(r"[a-zA-Z0-9_.:-]*", host):
                fail(f"{location} 站点无法用于精确匹配规则")
            debian_sites[suite].add(host)
            selected.append(suite)
        elif suite == "bookworm-backports" or (suite.endswith("-backports") and not debian_host):
            print(f"[i] 排除 Backports  {location} ({suite})")
        elif debian_host or keys or suite in {"stable", "oldstable", "testing", "unstable", "sid", "trixie", "bullseye"}:
            fail(f"{location} 来源发行名 {suite} 超出 Bookworm 范围")
        else:
            print(f"[i] 排除额外仓库  {location}")
    return selected

def check_options(options, location):
    for key, value in options.items():
        if ((key in {"trusted","allow-insecure","allow-weak","allow-downgrade-to-insecure"} and value.lower() not in {"no","0","false"})
            or (key in {"check-valid-until","check-date"} and value.lower() not in {"yes","1","true"})):
            fail(f"{location} 禁用了 APT 安全检查 ({key})")

def validation_options(options, location):
    saved = {key: options[key] for key in ("signed-by", "date-max-future", "valid-until-min", "valid-until-max")
             if key in options}
    saved["location"] = location
    return saved

def write_sources():
    targets = apt_targets(["--no-release-info", "-o", "Dir::Cache::pkgcache=",
                           "-o", "Dir::Cache::srcpkgcache="], ["SOURCESENTRY", "RELEASE"], "Created-By: Packages")
    selected = set()
    output = {"list": [], "sources": []}
    source_options = {}
    for entry in sorted({row[0] for row in targets}):
        path, number = entry.rsplit(":", 1)
        raw = Path(path).read_text()
        idx = int(number) - 1
        if path.endswith(".sources"):
            clean = "\n".join(line for line in raw.splitlines() if not line.startswith("#"))
            sections = re.split(r"\n{2,}", clean.strip("\n"))
            section = apt_pkg.TagSection(sections[idx] + "\n")
            options = {k.lower(): section[k] for k in section.keys()}
            for uri_number, uri in enumerate(options["uris"].split(), 1):
                suites = select(uri, options["suites"].split(), options.get("signed-by", ""), entry)
                if not suites:
                    continue
                check_options(options, entry)
                stanza = dict(options, types="deb", uris=uri, suites=" ".join(suites))
                signing = stanza.get("signed-by", "").strip()
                if not any(k.startswith("/") for k in signing.split()):
                    stanza["signed-by"] = (archive_key + " " + signing).strip()
                output["sources"].append("\n".join(f"{k}: {v}" for k, v in stanza.items()) + "\n")
                source_options[f"debian.sources:{len(output['sources'])}"] = validation_options(stanza, f"{entry} URI#{uri_number}")
                selected.update(suites)
        else:
            line = raw.splitlines()[idx].split("#", 1)[0].strip()
            match = re.fullmatch(r"deb\s+(?:\[([^\]]*)\]\s+)?(\S+)\s+(\S+)(.*)", line)
            if not match:
                fail(f"{entry} 无法保留原始 APT 选项")
            opt, uri, suite, components = match.groups()
            opts = dict(pair.split("=", 1) for pair in (opt or "").split())
            signing = opts.get("signed-by", "")
            if not select(uri, [suite], signing, entry):
                continue
            check_options(opts, entry)
            if not any(k.startswith("/") for k in signing.split(",")):
                opts["signed-by"] = (archive_key + "," + signing).rstrip(",")
            rendered = " ".join(f"{k}={v}" for k, v in opts.items())
            output["list"].append(f"deb [{rendered}] {uri} {suite}{components}")
            source_options[f"debian.list:{len(output['list'])}"] = validation_options(opts, entry)
            selected.add(suite)
    if not {"bookworm", "bookworm-security"} <= selected:
        fail("缺少固定代号的 Bookworm 主库或安全库；自建镜像请指定 Debian 归档 Signed-By")
    if extra_sites & (debian_sites["bookworm"] | debian_sites["bookworm-security"]):
        fail("额外源与 Debian 自动更新源共用相同站点，无法安全限定每日候选范围")
    patterns = [origin + ",site=" + site for origin in base_origins
                for site in sorted(debian_sites["bookworm-security" if "label=Debian-Security" in origin else "bookworm"])]
    (work / "origins").write_text("\n".join(patterns) + "\n")
    (work / "source-options.json").write_text(json.dumps(source_options))
    for suffix, entries in output.items():
        (work / "sources" / ("debian." + suffix)).write_text("\n".join(entries) + "\n")

def check_release_dates(section, options, suite):
    def seconds(option, setting, default=0):
        # APT 2.6: 非零的来源选项优先，其次按 Release Label 设置，最后使用全局值。
        global_value = config.find_i("Acquire::" + setting, default)
        value = config.find_i(f"Acquire::{setting}::{section['Label']}", global_value)
        return int(options.get(option, 0)) or value

    date = apt_pkg.str_to_time(section["Date"])
    now = int(time.time())
    if date > now + seconds("date-max-future", "Max-FutureTime", 10):
        fail(f"{suite} 签名清单尚未生效，请检查系统时间")
    until = apt_pkg.str_to_time(section["Valid-Until"]) if "Valid-Until" in section else None
    minimum = seconds("valid-until-min", "Min-ValidTime")
    maximum = seconds("valid-until-max", "Max-ValidTime")
    if minimum and until is not None:
        until = max(until, date + minimum)
    if maximum:
        until = min(until, date + maximum) if until is not None else date + maximum
    if until is not None and now > until:
        fail(f"{suite} 缓存已过期，请检查系统时间并刷新索引")

def signed_release(prefix, options, suite, method_config, location):
    # 快照保证验签与解析读取相同的字节，即使另一个 APT 进程正在刷新缓存。
    release = Path(str(prefix) + "InRelease")
    inline = release.is_file()
    if not inline:
        release = Path(str(prefix) + "Release")
    data = release.read_bytes()
    # gpgv 收到原生 601 配置后会以 APT sandbox 用户运行，仅公开这份只读签名快照。
    with tempfile.TemporaryDirectory(prefix="debian-release-", dir="/tmp") as temp:
        directory = Path(temp)
        directory.chmod(0o711)
        snapshot = directory / "Release"
        snapshot.write_bytes(data)
        snapshot.chmod(0o644)
        signature = snapshot
        if not inline:
            signature = directory / "Release.gpg"
            signature.write_bytes(Path(str(release) + ".gpg").read_bytes())
            signature.chmod(0o644)
        keys = ",".join(key if key.startswith("/") else key.upper()
                        for key in options["signed-by"].replace(",", " ").split())
        request = f"600 URI Acquire\nURI: gpgv:{signature}\nFilename: {snapshot}\nSigned-By: {keys}\n\n"
        result = subprocess.run(["/usr/lib/apt/methods/gpgv"], input=method_config + request,
                                text=True, capture_output=True)
    if result.returncode or "201 URI Done" not in result.stdout.splitlines():
        fail(f"{location} 缓存未通过该源 Signed-By 校验")
    body = data.decode().replace("\r\n", "\n")
    if inline:
        body = "\n".join(line.rstrip(" \t\r") for line in body.split("\n"))
        armor, separator, payload = body.partition("\n\n")
        body, terminator, _ = payload.partition("\n-----BEGIN PGP SIGNATURE-----")
        if not (armor.split("\n", 1)[0] == "-----BEGIN PGP SIGNED MESSAGE-----" and separator and terminator):
            fail(f"{suite} InRelease 格式无效")
        body = re.sub(r"^- ", "", body, flags=re.M)
    section = apt_pkg.TagSection(body.rstrip("\n") + "\n")
    label = "Debian-Security" if suite == "bookworm-security" else "Debian"
    if suite not in allowed or (section["Codename"], section["Origin"], section["Label"]) != (suite, "Debian", label):
        fail(f"{suite} 签名清单的发行代号或来源不符")
    check_release_dates(section, options, location)
    hashes = {}
    for line in section["SHA256"].splitlines():
        if line.strip():
            digest, size, key = line.split()
            if not re.fullmatch("[0-9a-f]{64}", digest) or not size.isdecimal() or key in hashes:
                fail(f"{suite} SHA256 清单记录无效")
            hashes[key] = (digest, int(size))
    if not hashes:
        fail(f"{suite} 缺少 SHA256 清单")
    print(f"[i] {suite} 索引发布于 {section['Date']}", flush=True)
    return section, hashes

def validate_indexes():
    preview = sys.argv[3] == "preview"
    hint = "请执行正常维护以刷新" if preview else "刷新后仍缺失，请检查仓库与本机索引"
    options = ["-c", str(work / ("sim.conf" if preview else "scope.conf"))]
    source_options = json.loads((work / "source-options.json").read_text())
    fields = ["URI", "CODENAME", "ORIGIN", "LABEL", "TRUSTED", "FILENAME"]
    available = {uri: (codename, origin, label, trusted, Path(filename))
                 for uri, codename, origin, label, trusted, filename in apt_targets(options, fields, "Created-By: Packages")}
    fields = ["URI", "RELEASE", "BASE_URI", "SOURCESENTRY", "METAKEY", "ARCHITECTURE",
              "COMPONENT", "FILENAME", "Force-Support-For-All"]
    configured = apt_targets([*options, "--no-release-info"], fields, "Created-By: Packages")
    # 同一个 URI/suite 的不同组件共享 APT 的 Release 选项；来源中非零的时间设置覆盖缺省值。
    by_release = {}
    for _, _, base, entry, *_ in configured:
        source = source_options[Path(entry).name]
        merged = by_release.setdefault(base, dict(source))
        for name in ("date-max-future", "valid-until-min", "valid-until-max"):
            if int(source.get(name, 0)):
                merged[name] = source[name]
    method_config = "601 Configuration\n" + subprocess.check_output(
        ["apt-config", *options, "dump", "--no-empty", "--format", "Config-Item: %F=%V\n"], text=True
    ) + "\n"
    native = config.find("APT::Architecture")
    core_suites = {"bookworm", "bookworm-security"}
    core_found = set()
    releases = {}
    empty = Counter()
    unsupported = set()
    for uri, suite, base, entry, key, arch, component, filename, force_all in configured:
        target = f"{suite}/{component}/{arch}（{source_options[Path(entry).name]['location']}）"
        if base not in releases:
            prefix = Path(filename).parent / apt_pkg.uri_to_filename(base)
            try:
                releases[base] = signed_release(prefix, by_release[base], suite, method_config, target)
            except FileNotFoundError:
                fail(f"{target} 缺少签名清单或签名文件；{hint}")
            except (KeyError, OSError, ValueError, TypeError, AttributeError, OverflowError) as exc:
                fail(f"{target} 无法读取或解析签名清单（{type(exc).__name__}）")
        section, hashes = releases[base]
        architectures = section.get("Architectures", "").split()
        core = suite in core_suites and arch == native and component == "main"
        if uri not in available and arch == "all" and force_all != "yes" and (
            (architectures and "all" not in architectures)
            or "Packages" in section.get("No-Support-for-Architecture-all", "").split()
        ):
            continue
        foreign_unlisted = arch not in (native, "all") and architectures and arch not in architectures
        if key not in hashes:
            # 仅在签名清单明确不支持外部架构、且没有发布该目标时跳过。
            # 如果有其他算法或压缩文件的记录，缺少未压缩 SHA256 仍是错误。
            components = section.get("Components", "").split()
            known_component = any(c == component or c.rsplit("/", 1)[-1] == component for c in components)
            if foreign_unlisted and known_component and uri not in available:
                filenames = (line.split()[-1] for field in ("SHA256", "SHA512", "SHA1", "MD5Sum")
                             for line in section.get(field, "").splitlines() if line.strip())
                if not any(name == key or name.startswith(key + ".") for name in filenames):
                    unsupported.add((suite, arch))
                    continue
            fail(f"{target} 签名清单缺少未压缩 Packages 的 SHA256，请核对来源组件和架构")
        digest, size = hashes[key]
        if size == 0:
            if core or digest != hashlib.sha256(b"").hexdigest():
                fail(f"{target} 必需索引为空或空索引摘要不匹配")
            empty[suite] += 1
            if foreign_unlisted:
                unsupported.add((suite, arch))
            if uri not in available:
                continue
        if uri not in available:
            fail(f"{target} 缺少 Packages，签名清单预期 {size} 字节；{hint}")
        codename, origin, label, trusted, path = available[uri]
        if (codename, origin, label, trusted) != (suite, "Debian", section["Label"], "yes"):
            fail(f"{target} 本机索引的发行代号、来源或信任状态不符")
        if not path.is_file():
            fail(f"{target} 缺少 Packages，签名清单预期 {size} 字节；{hint}")
        # update 的缓存命中可复用旧文件，即使正式维护也要核对解压后的摘要。
        with subprocess.Popen(["/usr/lib/apt/apt-helper", "cat-file", str(path)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as reader:
            actual = hashlib.file_digest(reader.stdout, "sha256").hexdigest()
            if reader.wait() or actual != digest:
                fail(f"{target} 本机 Packages 与签名清单不匹配，预期 {size} 字节")
        if core:
            core_found.add(suite)
    for suite in sorted(core_suites - core_found):
        fail(f"{suite}/main/{native} 缺少必需的本机架构索引；{hint}")
    for suite, count in sorted(empty.items()):
        print(f"[i] {suite} 有 {count} 个空索引，无需下载")
    if unsupported:
        packages = subprocess.check_output(["dpkg-query", "-W", "-f=${db:Status-Status} ${Architecture}\\n"], text=True)
        installed = {line.split()[1] for line in packages.splitlines() if line.startswith("installed ")}
        for suite, arch in sorted(unsupported):
            if arch in installed:
                print(f"[WARN] {suite} 未发布 {arch} 索引，本机已安装此架构的软件包，请核对更新覆盖")
            else:
                print(f"[i] {suite} 未发布外部架构 {arch}，已跳过")
    print("[OK] 已验证软件包索引  " + " / ".join(sorted({suite for _, suite, *_ in configured})))

def check_daily_origins():
    # 定时任务使用全局索引。检查是否有额外来源会被 Debian 的 Origin 规则误选。
    fields = ["FILENAME", "CODENAME", "LABEL"]
    selected = apt_targets(["-c", str(work / "scope.conf")], fields, "Created-By: Packages")
    permitted = {name for name, suite, _ in selected if suite in {"bookworm", "bookworm-security"}}
    patterns = set((work / "origins").read_text().splitlines())
    observed = set()
    for file in apt_pkg.Cache(None).file_list:
        if file.index_type != "Debian Package Index":
            continue
        candidate_origin = f"origin={file.origin},codename={file.codename},label={file.label},site={file.site}"
        if candidate_origin in patterns:
            observed.add(file.filename)
    if observed != permitted:
        fail("每日任务的实际仓库与预期站点不符，请检查来源和 Signed-By")

def check_policy():
    normalize = lambda s: frozenset(p.strip() for p in s.replace("${distro_codename}", "bookworm").replace("${distro_id}", "Debian").split(","))
    expected = {normalize(s) for s in (work / "origins").read_text().splitlines()}
    default = {normalize(s) for s in base_origins}
    origins = {normalize(s) for s in config.value_list("Unattended-Upgrade::Origins-Pattern")}
    legacy = config.value_list("Unattended-Upgrade::Allowed-Origins")
    def known_origin(pattern):
        return {field for field in pattern if not field.startswith("site=")} in default
    if legacy or any(not known_origin(origin) for origin in origins):
        fail("现有无人值守来源包含自定义策略，请核对 Allowed-Origins / Origins-Pattern")
    if origins - (expected | default) and not (work / "owned-policy").exists():
        fail("现有无人值守站点规则与本次来源不一致，请核对本地策略")
    if any(opt == "--force-confnew" or
           (opt.startswith("--force-") and "confnew" in opt[8:].split(","))
           for opt in config.value_list("DPkg::Options")):
        fail("每日更新会继承冲突选项 --force-confnew，请核对本地 DPkg::Options")
    if sys.argv[1] == "policy-preflight":
        for key in ("Package-Blacklist", "Package-Whitelist"):
            values = config.value_list("Unattended-Upgrade::" + key)
            if values:
                print(f"[WARN] 每日更新使用本机 {key}，其中包含 {len(values)} 项规则")
    if config.find_b("Unattended-Upgrade::InstallOnShutdown") or config.value_list("Unattended-Upgrade::Update-Days"):
        fail("现有 InstallOnShutdown / Update-Days 限制与每日更新冲突")
    if sys.argv[1] == "policy-preflight":
        return
    errors = []
    if origins != expected:
        errors.append("Origins-Pattern")
    for key in ("Enable","Update-Package-Lists","Unattended-Upgrade"):
        if config.find_i("APT::Periodic::" + key, -1) != 1:
            errors.append("APT::Periodic::" + key)
    for key in ("Automatic-Reboot","Remove-Unused-Kernel-Packages","Remove-New-Unused-Dependencies","Remove-Unused-Dependencies"):
        if config.find_b("Unattended-Upgrade::" + key, True):
            errors.append(key)
    if errors:
        fail("待设置或存在覆盖的配置项  " + ", ".join(errors))

action = sys.argv[1]
if action == "sources":
    write_sources()
elif action == "indexes":
    validate_indexes()
elif action == "daily-origins":
    check_daily_origins()
elif action == "verify-scope":
    if (any(config.value_list(key) for key in ("DPkg::Pre-Invoke","DPkg::Post-Invoke","DPkg::Pre-Install-Pkgs"))
        or config.find_b("Unattended-Upgrade::AutoFixInterruptedDpkg", True)
        or config.find_dir("Dir::State::lists").rstrip("/") != sys.argv[3]):
        fail("无人值守验证的来源或自动修复开关被其他配置覆盖")
else:
    check_policy()
PY
}

policy_text() {
    cat <<'EOF'
// Managed by debian-security-maintain.sh
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
#clear Unattended-Upgrade::Allowed-Origins;
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Origins-Pattern {
EOF
    if [[ ${1:-} == legacy ]]; then
        cat <<'EOF'
    "origin=Debian,codename=bookworm,label=Debian";
    "origin=Debian,codename=bookworm,label=Debian-Security";
    "origin=Debian,codename=bookworm-security,label=Debian-Security";
EOF
    else
        sed 's/^/    "/; s/$/";/' "$work/origins"
    fi
    cat <<'EOF'
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
Unattended-Upgrade::Remove-New-Unused-Dependencies "false";
Unattended-Upgrade::Remove-Unused-Dependencies "false";
EOF
}

exit_report() {
    local rc=$?
    trap - EXIT
    if [[ $pending_policy == yes ]]; then
        if [[ -n $backup && -e $staged ]]; then
            info "本次配置尚未替换"
        elif [[ -z $backup && ! $staged -ef $policy ]]; then
            info "本次配置尚未创建或已被替换，保留当前状态"
        elif [[ -L $policy || ! -f $policy ]] || ! cmp -s "$work/policy" "$policy"; then
            warn "配置在验证期间发生变化，已保留当前状态${backup:+；原备份 $backup}"
        elif [[ -n $backup ]]; then
            if cp -p -- "$backup" "$staged" && mv -fT -- "$staged" "$policy"; then
                warn "已恢复原自动更新配置"
            else
                warn "配置恢复失败，备份位于 $backup"
            fi
        elif rm -f -- "$policy"; then
            warn "已撤销本次新增的自动更新配置"
        else
            warn "撤销配置失败，请核对 $policy"
        fi
    fi
    if ((rc)); then
        message '[ERROR]' 31 "停止于「$phase」。软件包事务：$transaction" >&2
        if [[ -f $work/before && -n $log && $transaction != 未开始 ]]; then
            dpkg --audit >> "$log" 2>&1 || :
            package_changes || warn "软件包变更统计不可用，请核对 /var/log/dpkg.log"
        fi
        if [[ $timers_touched == yes ]]; then timer_state || :; fi
    fi
    [[ -z $staged ]] || rm -f -- "$staged"
    [[ -z $work ]] || rm -rf -- "$work"
    [[ -z $log ]] || info "详细日志  $log"
    if ((rc)); then exit 1; fi
    exit 0
}

# 将软件源地址从输出中移除，终端只保留进度与错误。pipefail 保留子命令失败状态。
run_logged() {
    local rc=0
    "$@" 2>&1 | redact_urls -u |
        awk -v logfile="$log" '
            { print >> logfile; fflush(logfile) }
            /^([EWN]:|Err:|dpkg: error)/ {print; fflush(); next}
            /^(Get:|Unpacking |Setting up )/ {
                if (++count == 1 || count % 10 == 0) { print "[i] " $0; fflush() }
            }' || rc=$?
    if ((rc)); then
        tail -n 5 "$log" >&2
        die "命令 $1 返回 $rc，请查看本阶段日志"
    fi
}

package_changes() {
    dpkg-query -W -f='${binary:Package}\t${db:Status-Status}\t${Version}\n' > "$work/after" || return 1
    awk -F '\t' 'NR==FNR {if ($2=="installed") old[$1]=$3; next}
        $2=="installed" {if (!($1 in old)) added++; else if ($3!=old[$1]) upgraded++}
        END {printf "[i] 已观察到的软件包变更  升级 %d，新增 %d\n", upgraded, added}' "$work/before" "$work/after"
}

health() {
    local audit
    audit=$(dpkg --audit)
    [[ -z $audit ]] || die "dpkg 状态异常，请处理后重跑：$audit"
    run_logged apt-get "${apt_opts[@]}" check
}

timer_definition() {
    local unit=$1 target calendar persistent
    target=$(systemctl show -p Unit --value "$unit") || return 1
    calendar=$(systemctl show -p TimersCalendar --value "$unit") || return 1
    persistent=$(systemctl show -p Persistent --value "$unit") || return 1
    if [[ $target != "${unit%.timer}.service" ]]; then
        warn "$unit 触发目标异常，请检查 Unit 设置"
        return 1
    fi
    if [[ $persistent != yes || $calendar != *"OnCalendar=*-*-* "* ]]; then
        warn "$unit 每日持久调度未就绪，请检查 timer 的本地覆盖配置"
        return 1
    fi
}

check_timer_definitions() {
    local unit
    for unit in apt-daily.timer apt-daily-upgrade.timer; do
        timer_definition "$unit" || die "$unit 定义不符合每日维护策略"
    done
}

timer_state() {
    local unit enabled active next status=0
    for unit in apt-daily.timer apt-daily-upgrade.timer; do
        enabled=$(systemctl show -p UnitFileState --value "$unit") || return 1
        active=$(systemctl show -p ActiveState --value "$unit") || return 1
        next=$(systemctl show -p NextElapseUSecRealtime --value "$unit") || return 1
        info "$unit  $enabled / $active  下次：${next:-未知}"
        timer_definition "$unit" || status=1
        [[ -n $next && $next != n/a ]] || status=1
        [[ $enabled == enabled && $active == active ]] || status=1
    done
    return "$status"
}

# 仅归一化脚本拥有的值。同一站点规则可随镜像变化，额外指令必须保留下来。
policy_shape() {
    awk '
        { sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
        !NF || /^\/\// {next}
        /^"origin=Debian,codename=bookworm(-security)?,label=Debian(-Security)?,site=[a-zA-Z0-9_.:-]*";$/ {
            sub(/,site=[a-zA-Z0-9_.:-]*";$/, ",site=<site>\";")
            if ($0 == previous) next
        }
        { print; previous=$0 }
    ' "$1"
}

select_policy() {
    [[ ! -L $policy ]] || die "配置是符号链接，请核对 $policy"
    policy_text > "$work/policy"
    if [[ -e $policy ]]; then
        [[ -f $policy ]] || die "配置路径不是普通文件：$policy"
        cp -p -- "$policy" "$work/local-policy"
        policy_shape "$work/policy" > "$work/template.shape"
        policy_shape "$work/local-policy" > "$work/local.shape"
        if { grep -Fxq "// Managed by debian-security-maintain.sh" "$work/local-policy" &&
             cmp -s "$work/template.shape" "$work/local.shape"; } ||
           cmp -s <(sed '/^\/\//d; /^[[:space:]]*$/d' "$work/local-policy") \
                  <(policy_text legacy | sed '/^\/\//d; /^[[:space:]]*$/d'); then
            mv -- "$work/local-policy" "$work/owned-policy"
        else
            # 只打印字段名，保留管理员的值和注释的隐私。
            awk 'NR==FNR {known[$0]=1; next} !($0 in known) {
                if ($1=="#clear") $0=$2
                if (match($0,/^[A-Za-z0-9_:#.-]+/)) print substr($0,1,RLENGTH)
            }' "$work/template.shape" "$work/local.shape" | sort -u > "$work/local-fields"
        fi
    fi
    local fields=''
    if [[ -f $work/local-fields ]]; then fields=$(paste -sd, "$work/local-fields"); fi
    if ! apt_data policy-preflight "$work"; then
        die "策略预检失败，请核对 APT 配置（本地文件 $policy）${fields:+，已保留字段 $fields}"
    fi
    if [[ -e $policy ]]; then
        if cmp -s "$work/policy" "$policy"; then
            apt_data policy "$work" || die "受管配置的生效值存在覆盖，请核对 apt.conf"
        elif [[ ! -e $work/owned-policy ]]; then
            apt_data policy "$work" || die "已保留 $policy 中的本地修改，请核对 ${fields:-配置结构或来源规则}"
        fi
    fi
}

configure_updates() {
    if ! apt_data policy "$work"; then
        if [[ -e $policy ]] && cmp -s "$work/policy" "$policy"; then
            die "配置文件已符合模板，但生效值存在覆盖，请检查 apt.conf"
        fi
        staged=$(mktemp "${policy%/*}/.debian-security-maintain.XXXXXX")
        install -m 644 "$work/policy" "$staged"
        if [[ -e $work/owned-policy ]]; then
            if [[ -L $policy || ! -f $policy ]] || ! cmp -s "$policy" "$work/owned-policy"; then
                die "配置包含本地或并发修改，已保留 $policy"
            fi
            backup=$(mktemp /var/backups/99local-security-upgrades.XXXXXX)
            cp -p -- "$work/owned-policy" "$backup"
            info "原策略备份  $backup"
        fi
        if [[ -e $work/owned-policy ]]; then
            if [[ -L $policy || ! -f $policy ]] || ! cmp -s "$policy" "$work/owned-policy"; then
                die "配置在备份时发生变化，已保留 $policy"
            fi
            pending_policy=yes
            mv -fT -- "$staged" "$policy"
        else
            # 第一次创建时原子拒绝已出现的文件。
            pending_policy=yes
            ln -T -- "$staged" "$policy" || die "配置已出现或无法创建，已保留 $policy"
        fi
        apt_data policy "$work"
    fi
    # 使用每日任务的实际来源与索引验证策略，关闭该次验证的 dpkg 自动修复。
    # APT_CONFIG 先于系统片段读取。将最终覆盖放在主配置末尾，确保模拟不运行安装钩子。
    local original_main
    original_main=$(/usr/bin/python3 -I -c 'import apt_pkg; apt_pkg.init(); print(apt_pkg.config.find_file("Dir::Etc::main"))')
    : > "$work/verify-main"
    if [[ -f $original_main ]]; then
        cat -- "$original_main" >> "$work/verify-main"
        printf '\n' >> "$work/verify-main"
    fi
    cat "$work/no-hooks.conf" >> "$work/verify-main"
    echo 'Unattended-Upgrade::AutoFixInterruptedDpkg "false";' >> "$work/verify-main"
    printf 'Dir::Etc::main "%s/verify-main";\n' "$work" > "$work/verify.conf"
    apt_data daily-origins "$work"
    APT_CONFIG="$work/verify.conf" apt_data verify-scope "$work" "$lists"
    run_logged env APT_CONFIG="$work/verify.conf" unattended-upgrade --dry-run
    check_timer_definitions
    pending_policy=no
    timers_touched=yes
    local unit
    for unit in apt-daily.timer apt-daily-upgrade.timer; do
        if [[ $(systemctl show -p UnitFileState --value "$unit") != enabled ||
              $(systemctl show -p ActiveState --value "$unit") != active ]]; then
            run_logged systemctl enable --now "$unit"
        fi
    done
    timer_state
}

system_snapshot() {
    uname -a
    uptime
    free -h
    df -h / /boot /var
}

boot_files_present() {
    [[ -s /boot/vmlinuz-$1 && -s /boot/initrd.img-$1 ]]
}

restart_report() {
    local data state running target meta candidate dep kernel build installed
    if ! data=$(needrestart -b -r l); then data=""; warn "needrestart 检查失败"; fi
    printf '%s\n' "$data" >> "$log"
    state=$(awk '/^NEEDRESTART-KSTA:/ {print $2}' <<< "$data")
    running=$(uname -r)
    target=$(awk '/^NEEDRESTART-KEXP:/ {print $2}' <<< "$data")
    local boot_ok=yes reboot=no kernel_known=yes
    if [[ $running == *-cloud-amd64 ]] || dpkg-query -W -f='${db:Status-Status}' linux-image-cloud-amd64 2>/dev/null | grep -Fxq installed; then
        meta=$(dpkg-query -W -f='${db:Status-Status} ${Version}' linux-image-cloud-amd64 2>/dev/null || :)
        apt-get -c "$work/sim.conf" -s --no-remove install linux-image-cloud-amd64 >> "$log" 2>&1 || warn "内核元包升级模拟失败"
        candidate=$(apt-cache "${apt_opts[@]}" policy linux-image-cloud-amd64 | awk '/Candidate:/ {print $2}')
        if [[ $meta != installed\ * || ${meta#installed } != "$candidate" ]]; then
            warn "Cloud 内核元包  ${meta:-缺失}，候选 ${candidate:-未知}"
        fi
        dep=$(dpkg-query -W -f='${Depends}' linux-image-cloud-amd64 2>/dev/null || :)
        if [[ $dep =~ (linux-image-([0-9][a-zA-Z0-9.+~-]*-cloud-amd64)) ]]; then
            local image=${BASH_REMATCH[1]}
            kernel=${BASH_REMATCH[2]}
            installed=$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$image" 2>/dev/null || :)
            if [[ $installed != installed\ * ]] || ! boot_files_present "$kernel"; then
                boot_ok=no
                warn "先检查目标内核包及 /boot 引导文件  $kernel"
            elif [[ $running != "$kernel" ]]; then
                reboot=yes
            else
                build=$(uname -v)
                if [[ $build =~ Debian[[:space:]]+([^[:space:]]+) ]]; then
                    dpkg --compare-versions "${BASH_REMATCH[1]}" eq "${installed#installed }" || reboot=yes
                else
                    kernel_known=no
                    warn "运行中的 Debian 内核构建版本未知"
                fi
            fi
        else
            boot_ok=unknown
            warn "Cloud 内核元包目标未知，先核对引导文件"
        fi
    fi
    case $state in
        2|3) reboot=yes ;;
        1) : ;;
        *) warn "needrestart 无法确定内核状态" ;;
    esac
    [[ ! -f /run/reboot-required ]] || reboot=yes
    if [[ -s /run/reboot-required.pkgs ]]; then cat /run/reboot-required.pkgs >> "$log"; fi
    if [[ $reboot == no && $boot_ok == yes && $kernel_known == yes && $state == 1 ]]; then
        ok "当前未发现系统重启需求"
    elif [[ $reboot == yes && $boot_ok == yes ]]; then
        warn "待重启  当前 $running / 预计 ${kernel:-${target:-未知}}，请安排维护窗口"
    fi
    local services
    services=$(awk '/^NEEDRESTART-SVC:/ {print $2}' <<< "$data")
    if [[ -n $services ]]; then warn "待重启服务"; printf '  %s\n' "$services" | sed '2,$s/^/  /'; fi
}

main() {
    local preview=no
    case "${1:-}" in
        --help|-h) if (($# == 1)); then usage; return; fi ;;
        --dry-run) preview=yes ;;
        '') : ;;
        *) usage >&2; return 2 ;;
    esac
    if (($# > 1)) || [[ $# == 1 && $1 != --dry-run ]]; then usage >&2; return 2; fi
    [[ -r /etc/os-release ]] || die "需要 Debian 12 Bookworm"
    # shellcheck disable=SC1091
    source /etc/os-release
    [[ ${ID:-} == debian && ${VERSION_CODENAME:-} == bookworm && ${VERSION_ID:-} == 12 ]] || die "需要 Debian 12 Bookworm"
    (( EUID == 0 )) || die "请使用 sudo bash 执行以读取完整 APT 配置"
    [[ -d /run/systemd/system ]] || die "需要正在运行的 systemd"
    /usr/bin/python3 -I -c 'import apt_pkg' 2>/dev/null || die "需要系统软件包 python3-apt"
    phase=预检 transaction=未开始 work='' log='' staged='' backup='' pending_policy=no timers_touched=no
    policy=/etc/apt/apt.conf.d/99local-security-upgrades
    trap exit_report EXIT
    trap 'exit 1' INT TERM HUP
    work=$(mktemp -d)
    mkdir -m 700 "$work/sources"
    if [[ $preview == no ]]; then
        exec 9>/run/debian-security-maintain.lock
        flock -n 9 || die "已有维护进程在运行，请稍后重试"
        install -d -m 700 /var/log/debian-security-maintain
        log=$(mktemp "/var/log/debian-security-maintain/$(date +%Y%m%d-%H%M%S)-XXXXXX.log")
    fi
    stage "Debian 12 安全维护"
    apt_data sources "$work"
    local lists
    lists=$(/usr/bin/python3 -I -c 'import apt_pkg; apt_pkg.init(); print(apt_pkg.config.find_dir("Dir::State::lists").rstrip("/"))')
    cat > "$work/scope.conf" <<EOF
Dir::Etc::sourcelist "/dev/null";
Dir::Etc::sourceparts "$work/sources";
Dir::State::lists "$lists";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
APT::Get::List-Cleanup "false";
DPkg::Lock::Timeout "60";
APT::Ignore-Hold "false";
APT::Get::allow-change-held-packages "false";
APT::Get::allow-downgrades "false";
APT::Get::force-yes "false";
Acquire::Check-Date "true";
Acquire::Check-Valid-Until "true";
EOF
    local -a apt_opts=(-c "$work/scope.conf")
    cat > "$work/no-hooks.conf" <<'EOF'
#clear APT::Install::Pre-Invoke;
#clear APT::Install::Post-Invoke;
#clear APT::Install::Post-Invoke-Success;
#clear DPkg::Pre-Invoke;
#clear DPkg::Post-Invoke;
#clear DPkg::Pre-Install-Pkgs;
EOF
    cat "$work/scope.conf" "$work/no-hooks.conf" > "$work/sim.conf"
    local -a sim_opts=(-c "$work/sim.conf" -s --no-remove)
    local -a tools=(debian-security-support needrestart unattended-upgrades)
    select_policy
    check_timer_definitions
    local holds report
    if [[ $preview == yes ]]; then
        stage "只读预演（本机缓存）"
        apt_data indexes "$work" preview
        local audit
        audit=$(dpkg --audit)
        [[ -z $audit ]] || die "$audit"
        apt-get "${sim_opts[@]}" check
        apt-get "${sim_opts[@]}" --with-new-pkgs upgrade
        apt-get "${sim_opts[@]}" install "${tools[@]}"
        apt_data policy "$work" || info "正式维护将校验并配置每日更新"
        timer_state || info "正式维护将校验并启用两个定时器"
        ok "预演完成，以上为基于缓存的各项独立估算"
        return
    fi
    info "详细日志  $log"
    system_snapshot >> "$log"
    stage "刷新并验证 Debian 索引"
    run_logged apt-get "${apt_opts[@]}" --error-on=any update
    apt_data indexes "$work" apply
    health
    stage "升级软件包与维护工具"
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l APT_LISTCHANGES_FRONTEND=none UCF_FORCE_CONFFOLD=1
    unset UCF_FORCE_CONFFNEW UCF_FORCE_CONFFMISS
    local -a apply_opts=("${apt_opts[@]}" -y --no-remove
        -o Dpkg::Options::=--no-force-confnew -o Dpkg::Options::=--no-force-confdef
        -o Dpkg::Options::=--no-force-confmiss -o Dpkg::Options::=--force-confold)
    dpkg-query -W -f='${binary:Package}\t${db:Status-Status}\t${Version}\n' > "$work/before"
    transaction='已请求升级，提交进度以 dpkg 状态为准'
    run_logged apt-get "${apply_opts[@]}" --with-new-pkgs upgrade
    transaction='系统升级已完成，已请求安装维护工具'
    run_logged apt-get "${apply_opts[@]}" install "${tools[@]}"
    transaction='升级与维护工具安装已完成'
    package_changes
    health
    stage "每日自动更新"
    configure_updates
    stage "维护后检查"
    holds=$(apt-mark showhold)
    [[ -z $holds ]] || warn "锁定的软件包  ${holds//$'\n'/ }"
    report=$(apt "${apt_opts[@]}" list --upgradable 2>>"$log")
    printf '%s\n' "$report" >> "$log"
    local count
    count=$(awk 'NR>1 && NF {n++} END {print n+0}' <<< "$report")
    info "本次 Debian 来源范围内待更新 $count"
    if (( count )); then apt-get -c "$work/sim.conf" -s dist-upgrade >> "$log"; fi
    report=$(check-support-status) || die "安全支持检查执行失败"
    if [[ -n $report ]]; then
        printf '%s\n' "$report" >> "$log"
        warn "存在安全支持受限或即将结束的软件包："
        awk '/^  - / {print; next} /^  Source:/ {print}' <<< "$report"
    else
        ok "软件包支持检查未报告受限项"
    fi
    restart_report
    report=$(systemctl --failed --no-legend --plain --no-pager)
    [[ -z $report ]] || warn "异常 systemd 单元：$report"
    local service details last result overrides condition
    for service in apt-daily.service apt-daily-upgrade.service; do
        details=$(systemctl show "$service" -p LoadState -p Result -p ConditionResult -p ExecMainStartTimestamp -p ExecStart -p DropInPaths)
        printf '%s\n%s\n' "$service" "$details" >> "$log"
        [[ $(systemctl show "$service" -p LoadState --value) == loaded ]] || die "$service 未加载，请检查 unit"
        overrides=$(systemctl show "$service" -p DropInPaths --value)
        [[ -z $overrides ]] || info "$service 使用本地覆盖，执行配置已记入日志"
        condition=$(systemctl show "$service" -p ConditionTimestamp --value)
        if [[ -n $condition && $(systemctl show "$service" -p ConditionResult --value) == no ]]; then
            warn "$service 上次触发时条件未满足  $condition"
        fi
        last=$(systemctl show "$service" -p ExecMainStartTimestamp --value)
        result=$(systemctl show "$service" -p Result --value)
        if [[ -z $last ]]; then info "$service 暂无执行记录"
        elif [[ $result == success ]]; then info "$service 上次进程结果为成功  $last"
        else warn "$service 上次进程结果  $result ($last)"; fi
    done
    journalctl -u apt-daily.service -u apt-daily-upgrade.service --since '7 days ago' -n 50 --no-pager >> "$log"
    if [[ -s /var/log/unattended-upgrades/unattended-upgrades.log ]]; then
        tail -n 50 /var/log/unattended-upgrades/unattended-upgrades.log >> "$log"
    fi
    if [[ -e /var/lib/apt/periodic/upgrade-stamp ]]; then
        info "最近每日升级标记  $(stat -c %y /var/lib/apt/periodic/upgrade-stamp)"
    else
        info "每日升级暂无执行标记"
    fi
    system_snapshot >> "$log"
    if ((warnings)); then warn "维护完成，请处理上方待办"; else ok "维护完成"; fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
