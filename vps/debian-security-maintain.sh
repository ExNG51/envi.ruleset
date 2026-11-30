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
每日自动更新使用 Bookworm 主库与安全库。检测到内核待重启时，可在终端确认处理 GRUB 并立即重启，默认跳过。
手动刷新限于所选 Debian 源；系统定时器按主机配置刷新索引。
正式维护会按需安装或重装 Debian 的 python3-apt；只读预演仅报告缺失依赖。
退出码 0 完成（可能有待办），1 失败或缺少必要数据，2 参数错误。
EOF
}

log=''
system_python=/usr/bin/python3
reboot_target=''
grub_cfg=/boot/grub/grub.cfg
grub_defaults=/etc/default/grub
grub_backups=/var/backups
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
    if [[ $1 == sources ]]; then
        write_apt_sources "$2" 2>&1 | redact_urls > "$output" || rc=$?
    else
        apt_python "$@" 2>&1 | redact_urls > "$output" || rc=$?
    fi
    if ((rc)); then fd=2; fi
    if [[ -n $log ]]; then
        tee -a "$log" < "$output"
    else
        cat "$output"
    fi >&"$fd"
    if grep -q '^\[WARN\]' "$output"; then warnings=$((warnings + 1)); fi
    return "$rc"
}

# perl-base 是 Debian 基础系统的一部分；生成同一份来源范围后才能安装 Python 依赖。
write_apt_sources() {
    local dir=$1
    # shellcheck disable=SC2016 # APT 模板使用字面量占位符
    apt-get --no-release-info -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache= \
        indextargets --format '$(SOURCESENTRY)' 'Created-By: Packages' | sort -u > "$dir/entries" || return 1
    PERL5OPT='' PERL5LIB='' PERLLIB='' /usr/bin/perl - "$dir" <<'PERL'
use strict;
use warnings;
my ($dir) = @ARGV;
my $archive_key = '/usr/share/keyrings/debian-archive-keyring.gpg';
my (%sites, %extra, %count);
for my $type (qw(list sources)) {
    open my $empty, '>', "$dir/sources/debian.$type" or die "$!";
    close $empty or die "$!";
}
open my $metadata, '>', "$dir/source-options" or die "$!";
open my $origins, '>', "$dir/origins" or die "$!";

sub project {
    my ($type, $uri, $suites, $options, $where, $components) = @_;
    my ($authority) = $uri =~ m{^[A-Za-z][A-Za-z0-9+.-]*://([^/?#]*)};
    my $host = lc($authority // '');
    $host =~ s/^.*\@//;
    $host =~ s/:([0-9]+)$// unless $host =~ /\]$/;
    $host =~ s/^\[(.*)\]$/$1/;
    my $official = $host =~ /(?:^|\.)debian\.org$/;
    my @keys = grep {length} split /[\s,]+/, $options->{'signed-by'} // '';
    my @paths = grep {m{^/}} @keys;
    if ((!$official && !@paths) || grep(!m{^/usr/share/keyrings/debian-archive-[\w-]+\.gpg$}, @paths)
        || grep(/-----BEGIN/, @keys)) {
        die "$where Debian 来源使用独立密钥，请核对 Signed-By\n" if $official;
        $extra{$host} = 1;
        print "[i] 排除额外仓库  $where\n";
        return;
    }
    die "$where 站点无法用于精确匹配规则\n" unless $host =~ /^[a-zA-Z0-9_.:-]*$/;
    my @selected;
    for my $suite (split ' ', $suites) {
        if ($suite =~ /^bookworm(?:-security|-updates)?$/) {
            push @selected, $suite;
            $sites{$suite}{$host} = 1;
        } elsif ($suite eq 'bookworm-backports' || (!$official && $suite =~ /-backports$/)) {
            print "[i] 排除 Backports  $where ($suite)\n";
        } else {
            die "$where 来源发行名 $suite 超出 Bookworm 范围\n";
        }
    }
    return unless @selected;
    for my $key (qw(trusted allow-insecure allow-weak allow-downgrade-to-insecure check-valid-until check-date)) {
        next unless exists $options->{$key};
        my $safe = $key =~ /^check-/ ? qr/^(?:yes|1|true)$/i : qr/^(?:no|0|false)$/i;
        die "$where 禁用了 APT 安全检查 ($key)\n" unless $options->{$key} =~ $safe;
    }
    unshift @keys, $archive_key unless @paths;
    my %fields = %$options;
    $fields{'signed-by'} = join($type eq 'list' ? ',' : ' ', @keys);
    open my $out, '>>', "$dir/sources/debian.$type" or die "$!";
    if ($type eq 'list') {
        my $opts = join(' ', map {"$_=$fields{$_}"} sort keys %fields);
        print $out "deb [$opts] $uri @selected$components\n";
    } else {
        @fields{qw(types uris suites)} = ('deb', $uri, join(' ', @selected));
        for my $key (sort keys %fields) { print $out "$key: $fields{$key}\n"; }
        print $out "\n";
    }
    close $out or die "$!";
    # 每条记录采用固定数量的 NUL 分隔字段，保留空选项与路径中的空格。
    my $entry = "debian.$type:" . ++$count{$type};
    print $metadata join("\0", $entry, $where,
        map {$fields{$_} // ''} qw(signed-by date-max-future valid-until-min valid-until-max)), "\0";
}

open my $entries, '<', "$dir/entries" or die "$!";
while (my $entry = <$entries>) {
    chomp $entry;
    my ($path, $number) = $entry =~ /^(.*):([1-9][0-9]*)$/ or die "无法定位 APT 来源条目\n";
    open my $source, '<', $path or die "无法读取 $path: $!\n";
    my $raw = do {local $/; <$source>};
    die "$entry 含有无效的空字符\n" if index($raw, "\0") >= 0;
    $raw =~ s/\r\n/\n/g;
    if ($path =~ /\.sources$/) {
        $raw =~ s/^#[^\n]*(?:\n|$)//mg;
        $raw =~ s/^\n+//;
        my @sections = split /\n{2,}/, $raw;
        my (%fields, $key);
        for my $line (split /\n/, $sections[$number-1] // '') {
            if ($line =~ /^([^\s:]+):[ \t]*(.*)$/) {
                $key = lc $1;
                die "$entry 重复字段 $key\n" if exists $fields{$key};
                $fields{$key} = $2;
            } elsif (defined $key && $line =~ /^[ \t]/) {
                $fields{$key} .= "\n$line";
            } else { die "$entry 无法保留 deb822 条目\n"; }
        }
        for (values %fields) { s/[ \t\r\n]+$//; }
        die "$entry 无法定位生效的二进制来源\n" unless ($fields{types} // '') =~ /(?:^|\s)deb(?:\s|$)/
            && ($fields{enabled} // 'yes') !~ /^(?:no|false|off|0)$/i && $fields{uris} && $fields{suites};
        my $i = 0;
        for my $uri (split ' ', $fields{uris}) {
            project('sources', $uri, $fields{suites}, \%fields, "$entry URI#" . ++$i, '');
        }
    } else {
        my @lines = split /\n/, $raw;
        my $line = $lines[$number-1] // '';
        $line =~ s/\s*(?:\#.*)?$//;
        my ($opts, $uri, $suite, $components) = $line =~ /^\s*deb\s+(?:\[([^\]]*)\]\s+)?(\S+)\s+(\S+)(.*)$/
            or die "$entry 无法保留原始 APT 选项\n";
        my %fields;
        for my $pair (split ' ', $opts // '') {
            my ($key, $value) = split /=/, $pair, 2;
            die "$entry 无法保留 APT 选项\n" unless defined $value;
            $key = lc $key;
            die "$entry 重复的 APT 选项 $key\n" if exists $fields{$key};
            $fields{$key} = $value;
        }
        project('list', $uri, $suite, \%fields, $entry, $components);
    }
}
die "缺少固定代号的 Bookworm 主库或安全库；自建镜像请指定 Debian 归档 Signed-By\n"
    unless $sites{bookworm} && $sites{'bookworm-security'};
for my $pattern (
    ['bookworm', 'bookworm', 'Debian'],
    ['bookworm-security', 'bookworm', 'Debian-Security'],
    ['bookworm-security', 'bookworm-security', 'Debian-Security'],
) {
    my ($repo, $suite, $label) = @$pattern;
    for my $site (sort keys %{$sites{$repo}}) {
        die "额外源与 Debian 自动更新源共用相同站点\n" if $extra{$site};
        print $origins "origin=Debian,codename=$suite,label=$label,site=$site\n";
    }
}
close $metadata or die "$!";
close $origins or die "$!";
PERL
}

apt_python() {
    "$system_python" -I - "$@" <<'PY'
from collections import Counter
import tempfile
import time
import hashlib
import re
import subprocess
import sys
from pathlib import Path

import apt_pkg

apt_pkg.init()
config = apt_pkg.config
work = Path(sys.argv[2])
allowed = {"bookworm", "bookworm-security", "bookworm-updates"}
base_origins = [
    "origin=Debian,codename=bookworm,label=Debian",
    "origin=Debian,codename=bookworm,label=Debian-Security",
    "origin=Debian,codename=bookworm-security,label=Debian-Security",
]

def fail(message):
    sys.exit(message)

def apt_targets(options, fields, *filters):
    fmt = "\t".join("$(" + name + ")" for name in fields)
    result = subprocess.check_output(["apt-get", *options, "indextargets", "--format", fmt, *filters], text=True)
    return [line.split("\t") for line in result.splitlines()]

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
    columns = ("location", "signed-by", "date-max-future", "valid-until-min", "valid-until-max")
    fields = (work / "source-options").read_bytes().decode().split("\0")
    if fields.pop() != "" or len(fields) % (len(columns) + 1):
        fail("临时来源元数据不完整")
    source_options = {}
    width = len(columns) + 1
    for i in range(0, len(fields), width):
        values = fields[i+1:i+width]
        source_options[fields[i]] = {key: value for key, value in zip(columns, values) if value}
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
if action == "indexes":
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
    [[ -z ${bootstrap_dir:-} ]] || rm -rf -- "$bootstrap_dir"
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

snapshot_packages() {
    dpkg-query -W -f='${binary:Package}\t${db:Status-Status}\t${Version}\n' > "$work/before"
}

package_changes() {
    dpkg-query -W -f='${binary:Package}\t${db:Status-Status}\t${Version}\n' > "$work/after" || return 1
    awk -F '\t' 'NR==FNR {if ($2=="installed") old[$1]=$3; next}
        $2=="installed" {if (!($1 in old)) added++; else if ($3!=old[$1]) upgraded++}
        END {printf "[i] 已观察到的软件包变更  升级 %d，新增 %d\n", upgraded, added}' "$work/before" "$work/after"
}

probe_python_apt() {
    "$system_python" -I -c 'import apt_pkg'
}

ensure_python_apt() {
    local preview=$1 status
    if probe_python_apt 2>"$work/python-import-error"; then return 0; fi
    status=$(dpkg-query -W -f='${db:Status-Status} ${Version}' python3-apt 2>/dev/null || :)
    info "系统 Python 无法导入 apt_pkg；python3-apt 状态：${status:-未安装}"
    sed -n '$p' "$work/python-import-error" | redact_urls >&2
    [[ -z $log ]] || redact_urls < "$work/python-import-error" >> "$log"
    [[ $preview == no ]] || die "只读预演未安装依赖。请去掉 --dry-run 执行正式维护以修复"
    repair_python_apt
}

repair_python_apt() {
    stage "修复系统 Python 的 APT 绑定"
    local version arch indexes audit
    local -a packages=(python3-apt)
    if [[ -x $system_python ]]; then
        version=$("$system_python" -I -c 'import sys; print("%d.%d" % sys.version_info[:2])') ||
            die "系统解释器无法启动，请检查 /usr/bin/python3 和 python3.11-minimal"
        [[ $version == 3.11 ]] || die "Bookworm 需要系统 Python 3.11，当前为 $version；请用 readlink -f /usr/bin/python3 核对系统解释器"
    else
        packages+=(python3-minimal python3.11-minimal)
    fi
    audit=$(dpkg --audit)
    [[ -z $audit ]] || die "dpkg 状态异常，请处理后重跑：$audit"
    arch=$(dpkg --print-architecture)
    # 冷启动使用独立索引，避免在 Python 尚不可用时信任旧的本地缓存。
    bootstrap_dir=$(mktemp -d /tmp/debian-security-apt.XXXXXX)
    chmod 711 "$bootstrap_dir"
    install -d -m 755 "$bootstrap_dir/lists" "$bootstrap_dir/archives"
    local -a scope=(-o "Dir::State::lists=$bootstrap_dir/lists" -o "Dir::Cache::archives=$bootstrap_dir/archives")
    # 私有索引刷新不会更新系统索引，主机的缓存更新钩子留给随后的正式刷新。
    cat "$work/scope.conf" > "$work/bootstrap-update.conf"
    cat >> "$work/bootstrap-update.conf" <<'EOF'
#clear APT::Update::Pre-Invoke;
#clear APT::Update::Post-Invoke;
#clear APT::Update::Post-Invoke-Success;
EOF
    run_logged apt-get -c "$work/bootstrap-update.conf" "${scope[@]}" --error-on=any update
    # shellcheck disable=SC2016 # APT 模板使用字面量占位符
    indexes=$(apt-get "${apt_opts[@]}" "${scope[@]}" indextargets \
        --format '$(RELEASE)|$(CODENAME)|$(ORIGIN)|$(LABEL)|$(TRUSTED)|$(ARCHITECTURE)|$(COMPONENT)' 'Created-By: Packages')
    if ! awk -F '|' -v native="$arch" '
        $1 !~ /^(bookworm|bookworm-security|bookworm-updates)$/ || $1!=$2 || $3!="Debian" ||
        $4!=($1=="bookworm-security"?"Debian-Security":"Debian") || $5!="yes" { bad=1 }
        $6==native && $7=="main" {main[$1]=1}
        END { exit (bad || !main["bookworm"] || !main["bookworm-security"]) }
    ' <<< "$indexes"; then die "依赖修复所需的 Bookworm 主库或安全库索引未通过来源核验"; fi
    run_logged apt-get "${apt_opts[@]}" "${scope[@]}" check
    snapshot_packages
    transaction='已请求安装或重装系统 Python 依赖'
    run_logged apt-get "${apply_opts[@]}" "${scope[@]}" --no-install-recommends --reinstall install "${packages[@]}"
    transaction='APT 依赖修复命令已完成'
    if ! probe_python_apt 2>"$work/python-import-error"; then
        redact_urls < "$work/python-import-error" | tee -a "$log" >&2
        die "安装后 apt_pkg 仍无法加载，请检查 /usr/bin/python3 的指向，并运行 dpkg -V python3-apt python3-minimal"
    fi
    rm -rf -- "$bootstrap_dir"
    bootstrap_dir=''
    ok "已验证 /usr/bin/python3 可以加载 apt_pkg，继续维护"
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
    original_main=$("$system_python" -I -c 'import apt_pkg; apt_pkg.init(); print(apt_pkg.config.find_file("Dir::Etc::main"))')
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
    reboot_target=''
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
        reboot_target=${kernel:-${target:-}}
        if [[ ! $reboot_target =~ ^[0-9][a-zA-Z0-9.+~-]*$ ]]; then reboot_target=''; fi
        warn "待重启  当前 $running / 预计 ${kernel:-${target:-未知}}，请安排维护窗口"
    fi
    local services
    services=$(awk '/^NEEDRESTART-SVC:/ {print $2}' <<< "$data")
    if [[ -n $services ]]; then warn "待重启服务"; printf '  %s\n' "$services" | sed '2,$s/^/  /'; fi
}

# 只识别 Debian 标准菜单中常规启动使用的字面默认项，保留自定义选择逻辑。
grub_menu_default() {
    awk '
        /^[[:space:]]*set[[:space:]]+default=/ {
            line=$0
            sub(/^[[:space:]]*set[[:space:]]+default=/, "", line)
            if (line == "\"${next_entry}\"") next
            if (line !~ /^"[^"]+"$/) invalid=1
            value=substr(line, 2, length(line)-2)
            count++
        }
        END { if (invalid || count != 1) exit 1; print value }
    ' "$1"
}

grub_first_boots_kernel() {
    awk -v kernel="$2" '
        $1=="menuentry" || $1=="submenu" {
            if (!seen++) active=(/^menuentry[[:space:]]/ && /--class gnu-linux[[:space:]]/)
            else active=0
        }
        active && /^}/ {active=0}
        active && ($1=="linux" || $1=="linuxefi") {
            images++; image=($2=="/vmlinuz-"kernel || $2=="/boot/vmlinuz-"kernel)
        }
        active && ($1=="initrd" || $1=="initrdefi") {
            ramdisks++; ramdisk=($NF=="/initrd.img-"kernel || $NF=="/boot/initrd.img-"kernel)
        }
        END {exit !(images==1 && image && ramdisks==1 && ramdisk)}
    ' "$1"
}

grub_ready() {
    local target=$1 environment mount
    boot_files_present "$target" || { warn "目标内核或 initramfs 缺失：$target"; return 1; }
    [[ $(dpkg-query -W -f='${db:Status-Status}' "linux-image-$target" 2>/dev/null) == installed ]] ||
        { warn "目标内核包尚未确认安装：linux-image-$target"; return 1; }
    for mount in /boot /boot/efi; do
        if findmnt --fstab --mountpoint "$mount" >/dev/null && ! mountpoint -q "$mount"; then
            warn "请先挂载 $mount，再处理引导"
            return 1
        fi
    done
    if [[ ! -f $grub_cfg || -L $grub_cfg ]] ||
       ! grep -Fxq '### BEGIN /etc/grub.d/10_linux ###' "$grub_cfg"; then
        warn "请人工核对当前引导器及 Debian GRUB 菜单 $grub_cfg"
        return 1
    fi
    grub-script-check "$grub_cfg" || { warn "现有 GRUB 菜单语法检查失败"; return 1; }
    if [[ -e ${grub_cfg%/*}/grubenv ]]; then
        environment=$(grub-editenv "${grub_cfg%/*}/grubenv" list) ||
            { warn "无法读取 GRUB 启动环境"; return 1; }
        if grep -q '^next_entry=.' <<< "$environment"; then
            warn "GRUB 已指定下一次启动项，请先人工核对 next_entry"
            return 1
        fi
    fi
}

# 定位唯一的旧内核赋值，只替换值。备份用原始字节，保留其他行及行尾注释。
plan_grub_pin_edit() {
    "$system_python" -I - "$grub_defaults" "$1" "$work" <<'PY'
import re
import sys
from pathlib import Path

base, pin, work = Path(sys.argv[1]), sys.argv[2].encode(), Path(sys.argv[3])
pattern = re.compile(rb"""^([ \t]*GRUB_DEFAULT=)(["'])""" + re.escape(pin) +
                     rb"""\2(?=[ \t]*(?:#[^\r\n]*)?\r?$)""", re.M)
matches = []
for path in [base, *sorted(Path(str(base) + ".d").glob("*.cfg"))]:
    if not path.is_file():
        continue
    data = path.read_bytes()
    updated, count = pattern.subn(rb"\g<1>0", data)
    if count:
        if count != 1 or path.is_symlink() or matches:
            sys.exit("固定内核的配置不唯一或为符号链接，请人工核对 GRUB_DEFAULT")
        matches.append((path, data, updated))
if not matches:
    sys.exit("未找到与当前菜单匹配的 GRUB_DEFAULT 配置行")
path, data, updated = matches[0]
(work / "grub-default.before").write_bytes(data)
(work / "grub-default.after").write_bytes(updated)
print(path)
PY
}

# 在 /boot/grub 内生成并检查候选菜单，最后才原子替换正在使用的 grub.cfg。
install_grub_menu() (
    # EXIT 在部分 Bash 版本中晚于函数局部变量销毁。事务状态属于此子 shell。
    defaults_path=$1 target=$2 old_default=$3 menu='' edit='' changed=no publishing=no
    saved=$(mktemp -d "$grub_backups/debian-security-grub.XXXXXX")
    info "GRUB 备份  $saved"
    cp -p -- "$grub_cfg" "$saved/grub.cfg" || exit 1

    # shellcheck disable=SC2329 # EXIT trap
    finish_grub_edit() {
        local rc=$?
        trap - EXIT
        if [[ $changed == yes && $rc != 0 && ! -e $edit ]] && [[ $publishing != yes || -e $menu ]]; then
            if [[ ! -L $defaults_path && -f $defaults_path ]] && cmp -s "$defaults_path" "$work/grub-default.after"; then
                if cp -p -- "$saved/defaults" "$edit" && mv -fT -- "$edit" "$defaults_path"; then
                    warn "候选菜单验证未完成，已恢复 $defaults_path"
                else
                    warn "配置恢复失败，请核对 $saved/defaults"
                fi
            else
                warn "配置在处理期间已变化，已保留当前内容；备份位于 $saved"
            fi
        fi
        [[ -z $edit ]] || rm -f -- "$edit"
        [[ -z $menu ]] || rm -f -- "$menu" "$menu.new"
        exit "$rc"
    }
    trap finish_grub_edit EXIT
    trap 'exit 1' HUP INT TERM
    if [[ -n $defaults_path ]]; then
        [[ -f $defaults_path && ! -L $defaults_path ]] || die "配置路径已变化：$defaults_path"
        cp -p -- "$defaults_path" "$saved/defaults" || exit 1
        printf '%s\n' "$defaults_path" > "$saved/defaults.path"
        edit=$(mktemp "${defaults_path%/*}/.debian-grub.XXXXXX")
        cp -p -- "$saved/defaults" "$edit" && cat "$work/grub-default.after" > "$edit" || exit 1
        if ! cmp -s "$defaults_path" "$work/grub-default.before" ||
           ! cmp -s "$saved/defaults" "$work/grub-default.before"; then
            die "GRUB 默认配置已变化，请重新运行"
        fi
        changed=yes
        mv -fT -- "$edit" "$defaults_path" || exit 1
    fi
    menu=$(mktemp "${grub_cfg%/*}/.debian-grub-menu.XXXXXX")
    cp -p -- "$saved/grub.cfg" "$menu" || exit 1
    run_logged grub-mkconfig -o "$menu" || exit 1
    grub-script-check "$menu" || die "生成的 GRUB 菜单语法检查失败"
    if [[ $(grub_menu_default "$menu") != 0 ]] || ! grub_first_boots_kernel "$menu" "$target"; then
        die "生成的菜单未将 $target 及对应 initramfs 作为默认启动项"
    fi
    grub_ready "$target" || exit 1
    if ! cmp -s "$saved/grub.cfg" "$grub_cfg" || [[ $(grub_menu_default "$grub_cfg") != "$old_default" ]]; then
        die "当前 GRUB 菜单在处理期间已变化"
    fi
    if [[ -n $defaults_path ]] && { [[ -L $defaults_path ]] || ! cmp -s "$defaults_path" "$work/grub-default.after"; }; then
        die "默认配置在生成菜单期间已变化"
    fi
    publishing=yes
    mv -fT -- "$menu" "$grub_cfg" || exit 1
)

confirm_kernel_reboot() {
    local answer=''
    [[ -t 0 && -t 1 ]] || return 1
    read -r -p "确认执行以上操作并立即重启？SSH 和服务将暂时中断 [y/N] " answer &&
        [[ $answer == [yY] || $answer == [yY][eE][sS] ]]
}

offer_kernel_reboot() {
    [[ -n $reboot_target ]] || return 0
    local target=$reboot_target running default pinned source_file='' rebuild=no
    running=$(uname -r)
    stage "可选的内核重启"
    info "主机 $(hostname)  当前 $running  目标 $target"
    if [[ ! -t 0 || ! -t 1 ]]; then info "非交互运行，请在维护窗口处理重启"; return 0; fi
    grub_ready "$target" || return 0
    if ! dpkg --compare-versions "$target" ge "$running"; then
        warn "目标内核低于正在运行的版本，请人工选择启动项"
        return 0
    fi
    default=$(grub_menu_default "$grub_cfg") || { warn "GRUB 默认项不是可确认的单一设置"; return 0; }
    pinned="Advanced options for Debian GNU/Linux>Debian GNU/Linux, with Linux $running"
    if [[ $default == "$pinned" && $target != "$running" ]]; then
        source_file=$(plan_grub_pin_edit "$pinned") || { warn "无法安全定位旧内核配置"; return 0; }
        info "将备份并修改 $source_file"
        info "将固定的 $running 改为 GRUB_DEFAULT=0，重新生成并检查菜单"
        rebuild=yes
    elif [[ $default == 0 ]]; then
        if grub_first_boots_kernel "$grub_cfg" "$target"; then
            info "默认项已指向目标内核和 initramfs，可直接重启"
        else
            rebuild=yes
            info "将备份并重新生成 GRUB 菜单，核对第一项后重启"
        fi
    else
        warn "GRUB 使用其他指定启动项，请人工核对默认配置"
        return 0
    fi
    if ! confirm_kernel_reboot; then info "已跳过，稍后可重新运行维护命令"; return 0; fi
    if [[ $rebuild == yes ]]; then
        grub_ready "$target" || die "确认后引导检查未通过，已停止重启"
        [[ $(grub_menu_default "$grub_cfg") == "$default" ]] || die "默认项已变化，请重新运行"
        install_grub_menu "$source_file" "$target" "$default"
        ok "GRUB 菜单已更新并通过检查，默认目标为 $target"
    fi
    grub_ready "$target" || die "重启前引导检查未通过"
    if [[ $(grub_menu_default "$grub_cfg") != 0 ]] || ! grub_first_boots_kernel "$grub_cfg" "$target"; then
        die "当前菜单未指向已确认的内核，已停止重启"
    fi
    info "正在请求重启；重新登录后用 uname -r 核对 $target"
    run_logged systemctl reboot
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
    phase=预检 transaction=未开始 bootstrap_dir='' work='' log='' staged='' backup='' pending_policy=no timers_touched=no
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
    cat > "$work/scope.conf" <<EOF
Dir::Etc::sourcelist "/dev/null";
Dir::Etc::sourceparts "$work/sources";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
APT::Get::List-Cleanup "false";
DPkg::Lock::Timeout "60";
APT::Ignore-Hold "false";
APT::Get::allow-change-held-packages "false";
APT::Get::allow-downgrades "false";
APT::Get::force-yes "false";
APT::Get::AllowUnauthenticated "false";
Acquire::AllowInsecureRepositories "false";
Acquire::AllowWeakRepositories "false";
Acquire::AllowDowngradeToInsecureRepositories "false";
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
    local -a apply_opts=("${apt_opts[@]}" -y --no-remove
        -o Dpkg::Options::=--no-force-confnew -o Dpkg::Options::=--no-force-confdef
        -o Dpkg::Options::=--no-force-confmiss -o Dpkg::Options::=--force-confold)
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l APT_LISTCHANGES_FRONTEND=none UCF_FORCE_CONFFOLD=1
    unset UCF_FORCE_CONFFNEW UCF_FORCE_CONFFMISS
    check_timer_definitions
    ensure_python_apt "$preview"
    lists=$("$system_python" -I -c 'import apt_pkg; apt_pkg.init(); print(apt_pkg.config.find_dir("Dir::State::lists").rstrip("/"))')
    select_policy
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
    [[ -f $work/before ]] || snapshot_packages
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
    offer_kernel_reboot
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
