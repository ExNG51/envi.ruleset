# sing-box 管理脚本

> **修改与许可声明（GPL-3.0 第 4、5 条）**
>
> 本项目衍生自 [233boy/sing-box](https://github.com/233boy/sing-box)。ExNG51 自 2026-05-04 起持续修改，增加了稳定版本固定、备份与回滚、AnyTLS 证书管理和 TUIC 端口跳跃等功能。
> 2026-12-30，ExNG51 将项目迁入 [ExNG51/envi.ruleset](https://github.com/ExNG51/envi.ruleset/tree/main/vps/sing-box) 的 `vps/sing-box/`，改用独立发布标签，增加仅脚本迁移、指定事务回滚和旧版 TUIC 实例兼容。
>
> 包括上述修改在内的整个管理脚本项目按 [GNU GPL 第 3 版](LICENSE) 分发，保留原有版权、许可和免责通知。再分发时请保留这些通知与随附的完整许可证。本软件不提供任何担保，包括适销性或特定用途适用性的默示担保。

这是一个基于 sing-box 的安装与管理脚本 fork，主要用于个人 VPS 上的 sing-box 部署、配置管理、更新与回滚。

本 fork 偏向稳定和可维护性：默认使用固定的稳定 sing-box core 版本，关键文件写入前会创建本地备份事务，并尽量在配置写入和服务重启失败时给出明确提示。

## 特性

- 安装、更新、卸载 sing-box
- 添加、查看、更改、删除常见 inbound 配置
- 支持 VLESS Reality、TUIC、Trojan、Hysteria2、AnyTLS、Shadowsocks、VMess 等常见配置模板
- 支持二维码与 URL 输出
- 支持本地 backup / rollback
- 默认使用 pinned stable sing-box core
- AnyTLS 域名模式支持 sing-box ACME 自动证书
- 针对 UFW / firewalld 的 TCP 443 放行做了基础处理
- 针对 systemd `ProtectSystem` 环境补充 ACME data directory 可写路径处理

## 旧 VPS 一次性迁移（临时入口）

仅用于近期从旧仓库切换到 `ExNG51/envi.ruleset`。先预览，再选交互确认或 `--yes` 执行。每条命令先下载并检查脚本结束标记，退出时清理临时文件并保留退出码。

```bash
(tmp=$(mktemp) || exit 1; trap 'rm -f "$tmp"' EXIT; curl -fsSL https://raw.githubusercontent.com/ExNG51/envi.ruleset/main/vps/sing-box/migrate-legacy-vps.sh -o "$tmp" && grep -Fxq '# END migrate-legacy-vps.sh' "$tmp" && sudo bash "$tmp" --dry-run)
(tmp=$(mktemp) || exit 1; trap 'rm -f "$tmp"' EXIT; curl -fsSL https://raw.githubusercontent.com/ExNG51/envi.ruleset/main/vps/sing-box/migrate-legacy-vps.sh -o "$tmp" && grep -Fxq '# END migrate-legacy-vps.sh' "$tmp" && sudo bash "$tmp")
(tmp=$(mktemp) || exit 1; trap 'rm -f "$tmp"' EXIT; curl -fsSL https://raw.githubusercontent.com/ExNG51/envi.ruleset/main/vps/sing-box/migrate-legacy-vps.sh -o "$tmp" && grep -Fxq '# END migrate-legacy-vps.sh' "$tmp" && sudo bash "$tmp" --yes)
```

助手先更新管理脚本并核对服务、core 和配置。在运行 systemd 的主机上，检测到 TUIC 端口跳跃文件时会单独刷新公共文件，并核对实例、服务和 nft 规则。缺少 `nft` 时无法核对实例规则，可用 `--skip-tuic-hop` 跳过刷新。下载 `install.sh` 始终校验 TLS，证书异常时可用 `--install-script <local_path>` 指定可信副本。

请保存事务 ID。回滚时先恢复 TUIC，再恢复脚本。若事务未通过校验，先检查提示中的清单和备份文件。

## 全新安装与日常管理（长期入口）

新 VPS 先下载，成功后再用 `sudo` 执行安装器。默认使用固定版本的 sing-box core。安装完成后不会自动创建任何代理协议配置。可运行 `sing-box` 或 `sb` 手动添加协议。

```bash
(
    tmp_inst="$(mktemp)" || exit 1
    trap 'rm -f "$tmp_inst"' EXIT
    curl -fsSL https://raw.githubusercontent.com/ExNG51/envi.ruleset/main/vps/sing-box/install.sh -o "$tmp_inst" &&
        sudo bash "$tmp_inst"
)
```

直接将 `install.sh` 通过管道交给 `sudo bash` 时，需使用 `sudo bash -s -- --yes` 跳过确认。日常管理 TUIC 端口跳跃使用以下命令。

```bash
sudo /usr/local/bin/sing-box tuic hop menu
```

## 从旧仓库迁移或仅更新脚本

已有安装请使用 `--update-script`。`sing-box reinstall` 会先卸载并删除配置。迁移需要 root 权限、`wget`、`tar`、`jq` 和 `sha256sum` 或 `shasum`。先预览计划，再按提示确认。

```bash
(
    tmp_inst="$(mktemp)" || exit 1
    trap 'rm -f "$tmp_inst"' EXIT
    curl -fsSL https://raw.githubusercontent.com/ExNG51/envi.ruleset/main/vps/sing-box/install.sh -o "$tmp_inst" &&
        bash "$tmp_inst" --update-script --dry-run &&
        bash "$tmp_inst" --update-script
)
```

安装器会校验发布包和脚本，备份并替换 `/etc/sing-box/sh/`、`/usr/local/bin/sing-box` 和 `/usr/local/bin/sb`。它保留 core、配置和 TUIC 实例，不重启服务。看到 `[OK] update-script completed` 后，核对版本与 `repo=ExNG51/envi.ruleset`，记录 `tx_id` 和备份路径。取消也可能返回退出码 0。

后续可用 `sing-box update sh` 获取最高正式版。管理脚本标签采用 `sing-box-v1.36` 这样的格式。自动更新拒绝降级，指定版本可用 `sing-box update sh v1.36`。

### 旧版 TUIC 端口跳跃实例

曾使用独立管理脚本的 systemd 主机可另行运行 `sing-box tuic hop refresh-runtime`。该命令只刷新公共应用脚本与 systemd 模板并执行 `daemon-reload`，保留实例 `.env` 和 UFW 规则。可在执行前后比较 `/etc/tuic-port-hopping/instances/*.env` 的摘要。

`sing-box tuic hop update <port>` 默认继承原范围和间隔。旧实例缺少间隔时使用 30 秒。要重新计算范围，请显式传入 `--range auto`。

## 基本使用

查看帮助：

```bash
sing-box help
```

查看状态：

```bash
sing-box status
```

添加配置：

```bash
sing-box add
```

添加指定协议：

```bash
sing-box add anytls
sing-box add reality
sing-box add ss
```

查看配置：

```bash
sing-box info
sing-box url
sing-box qr
```

重启服务：

```bash
sing-box restart
```

查看日志：

```bash
sing-box log
```

## 版本策略

脚本默认使用固定的稳定 sing-box core 版本：

```text
v1.13.8
```

如需指定版本：

```bash
sing-box update core --core-version v1.13.8
```

如需跟随上游最新版本：

```bash
sing-box update core --latest
```

`--latest` 可能引入上游 breaking changes，仅在明确需要时使用。

## Backup / Rollback

脚本在修改关键文件前会创建本地备份事务，路径为：

```text
/etc/sing-box/backups/
```

要回到某次脚本更新前的状态，将 `tx_id` 替换为成功输出中的事务 ID。即使其他操作已更新 `latest` 指针，仍可定向恢复。仅含脚本和命令入口的事务回滚时跳过服务操作。

```bash
tx_id='替换为记录的事务 ID'
sing-box rollback "$tx_id" --dry-run
sing-box rollback "$tx_id" --yes
```

查看最近一次回滚计划：

```bash
sing-box rollback --dry-run
```

执行最近一次回滚：

```bash
sing-box rollback
```

跳过确认执行回滚：

```bash
sing-box rollback --yes
```

rollback 覆盖脚本管理的关键文件，例如 sing-box 配置、部分服务文件、脚本管理的二进制与配置文件。它不回滚系统软件包安装、云厂商安全组、脚本外手动修改的防火墙规则或证书服务外部状态。

脚本会通过带标记的 alias block 管理 `/root/.bashrc`，不会删除 block 外的用户自定义内容。

## AnyTLS ACME 注意事项

AnyTLS 域名模式使用 sing-box 的 ACME 自动证书能力。使用前请确认：

- 域名 A / AAAA 记录指向当前 VPS；
- 如使用 Cloudflare，记录应为 DNS only；
- TCP 443 未被其他服务占用；
- 本机防火墙和云厂商安全组已放行 TCP 443；
- sing-box core 包含 `with_acme`；
- 如 systemd unit 启用了 `ProtectSystem=full/strict`，脚本会为 ACME data directory 添加独立 drop-in，使其可写。

常用检查命令：

```bash
dig +short A your.domain.com
dig +short AAAA your.domain.com
ss -ltnp | grep -E ':(443)\b'
ufw status verbose
systemctl status sing-box --no-pager
journalctl -u sing-box -n 200 --no-pager
```

验证证书：

```bash
openssl s_client -connect your.domain.com:443 -servername your.domain.com -showcerts </dev/null 2>/dev/null \
  | openssl x509 -noout -issuer -subject -dates
```

## 常用命令

```text
sing-box add [protocol]       添加配置
sing-box info [name]          查看配置
sing-box url [name]           输出 URL
sing-box qr [name]            输出二维码
sing-box change [name]        更改配置
sing-box del [name]           删除配置
sing-box status               查看运行状态
sing-box restart              重启服务
sing-box log                  查看日志
sing-box update core          更新 core
sing-box rollback             回滚最近一次脚本管理的写入
sing-box help                 查看完整帮助
```

## 维护说明

本子项目是个人维护的 fork，目标是满足自用 VPS 场景下的稳定部署和可回滚管理。

使用前建议先阅读 `sing-box help`，并在生产环境中谨慎执行删除、更新和回滚操作。
