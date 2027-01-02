# envi.ruleset

个人维护、公开提供的网络规则集、Surge 模块与 Linux VPS 运维工具集。各组件松耦合、按需取用、按现状提供（As-Is）。

为兼容客户端在线订阅与脚本自更新引用，现存文件路径与历史命名（如 `ChinaDNS.list`、`GlobalDNS.list`、`LocalAreaNetwork.list`、`vps/secure_sever.sh`）保持稳定，不作破坏性更名。

## 规则集（`*.list`）

`main` 上的 [rules/surge/](rules/surge/) 是一方规则的唯一编辑入口，含 17 个主集和 `patches/` 下 20 个补丁。根目录 13 份列表由此导出，勿直接编辑。工作流逐字节核对镜像。

- `trade.list` 由 `# @root` 标明 Broker 与 Topstep 分区。排序后的 `service.list` 同样按标记导出原 48 项，`-` 表示仅在新配方使用。
- `livestream.list`、`douyin.list`、`anthropic.list` 用 `# @v2-only <rule>` 保留旧入口，成对的 `# @v3-only-start` 和 `# @v3-only-end` 之间只放新配方规则。直播根表还从 Service 分区导出六项旧入口。指令严格使用单个空格。
- `# @surge-only Surge.tpl` 后的客户端 UA 只用于完整版 Surge。其余 7 份根镜像与对应主集逐字节一致。

未来孤儿分支 `cdn-stable` 只交付按版本生成的 Surge 与 Mihomo 规则、元数据和许可材料，按各输入分别注明来源、改动及分发条件，不继承 `main` 的脚本或历史。当前根目录规则采用 Surge 原生 `RULE-SET` 格式。部分列表包含 `USER-AGENT`、`PROCESS-NAME`、`IP-ASN` 或 `no-resolve` 选项，**不承诺对 Clash/Mihomo 等其他代理引擎全量兼容**。

| 文件 | 适用场景 / 分组 | 特殊规则提示 |
| --- | --- | --- |
| [ChinaDNS.list](ChinaDNS.list) | 国内 DNS 域名与 IP 段 | 含 `no-resolve` |
| [GlobalDNS.list](GlobalDNS.list) | 海外公共 DNS 域名与 IP 段 | 含 `no-resolve` |
| [LocalAreaNetwork.list](LocalAreaNetwork.list) | 局域网、保留地址与路由器管理域名 | 含 `no-resolve` |
| [anthropic.list](anthropic.list) | Anthropic / Claude 相关服务 | 含 `IP-ASN`、`no-resolve` |
| [audit.list](audit.list) | 媒体、资讯与信息平台 | — |
| [broker.list](broker.list) | 券商与外汇交易平台（OANDA、IBKR 等） | 含 `PROCESS-NAME`、`USER-AGENT` |
| [cryptocurrency.list](cryptocurrency.list) | 加密货币交易所及相关服务 | — |
| [douyin.list](douyin.list) | 抖音核心业务与相关子域名 | — |
| [emby.list](emby.list) | Emby 媒体服相关域名 | — |
| [ipinfo.list](ipinfo.list) | IP 归属、风险与信誉检测服务 | — |
| [livestream.list](livestream.list) | TikTok / ByteDance 及海外直播相关 | 含 `IP-ASN`、`PROCESS-NAME`、`USER-AGENT` |
| [service.list](service.list) | 常用安全、隐私、存储与 NAS 等服务 | — |
| [topstep.list](topstep.list) | Topstep 交易平台相关域名 | — |

Raw URL 模板与 Surge `RULE-SET` 引用示例（生产订阅如需防范上游变动，可将 `main` 替换为具体 commit SHA）：

```ini
# Raw URL: https://raw.githubusercontent.com/ExNG51/envi-ruleset/main/<name>.list
RULE-SET,https://raw.githubusercontent.com/ExNG51/envi-ruleset/main/anthropic.list,PROXY
```

## Surge 模块（`Surge/`）

| 模块 | 功能 | 平台与外部依赖 |
| --- | --- | --- |
| [Surge/4in1Panel.sgmodule](Surge/4in1Panel.sgmodule) | 四合一面板（网络信息、刷新 DNS、流量统计、流媒体解锁检测） | 声明 `#!system=ios`；引用 4 个第三方远程 JS，含 `ip-api.com` 静态 `[Host]` |
| [Surge/DoH.sgmodule](Surge/DoH.sgmodule) | 启用 DNS over HTTPS 与 `auto-suspend` | 声明 `#!system=ios`；无外部脚本依赖 |
| [Surge/StreamUnlockCheck.sgmodule](Surge/StreamUnlockCheck.sgmodule) | 流媒体解锁检测面板 | 未限定 `#!system`；引用第三方远程 JS |
| [Surge/TrafficStatistics.sgmodule](Surge/TrafficStatistics.sgmodule) | 实时流量统计面板 | 未限定 `#!system`；引用第三方远程 JS |
| [Surge/flushDNS.sgmodule](Surge/flushDNS.sgmodule) | 刷新 DNS 并显示延迟与服务器面板 | 未限定 `#!system`；引用第三方远程 JS |

使用提示：

- [Surge/4in1Panel.sgmodule](Surge/4in1Panel.sgmodule) 已聚合其余 3 个单项面板模块与 `net-info-panel.js`，并包含 `ip-api.com` 静态 `[Host]` 映射，请勿与单项面板重复启用。
- 除 [Surge/DoH.sgmodule](Surge/DoH.sgmodule) 外，其余 4 个模块均引用第三方 GitHub 可变分支（`main` / `master`）上的远程 JS；启用前请自行评估上游供应链风险。

## VPS 运维工具（`vps/`）

| 组件 | 目标环境与核心职责 | 使用入口 |
| --- | --- | --- |
| [vps/vps_setup.sh](vps/vps_setup.sh) | Linux VPS 通用初始化向导（独立公网 IP / NAT 两种 profile） | `bash vps/vps_setup.sh --help` |
| [vps/secure_sever.sh](vps/secure_sever.sh) | Linux（UFW / Fail2ban / OpenSSH）安全加固工具 | `bash vps/secure_sever.sh --help` |
| [vps/debian-security-maintain.sh](vps/debian-security-maintain.sh) | **仅限 Debian 12 Bookworm**（`systemd`）日常与安全更新维护 | `bash vps/debian-security-maintain.sh --help` |
| [vps/shadowsocks-manager.sh](vps/shadowsocks-manager.sh) | Linux（`systemd` / OpenRC）Shadowsocks-Rust 与可选 Shadow-TLS v3 管理 | `bash vps/shadowsocks-manager.sh --help` |
| [vps/snell-manager.sh](vps/snell-manager.sh) | Linux（`systemd`）Snell Server 安装、更新与配置管理 | `bash vps/snell-manager.sh --help` |
| [vps/install_cloudflare_ddns.sh](vps/install_cloudflare_ddns.sh) + [vps/sync_cloudflare_ddns.sh](vps/sync_cloudflare_ddns.sh) | Cloudflare 双栈 DDNS 安装与 `cron` 同步套件（后者含从 `main` 分支自更新逻辑） | 不支持 `--help`；阅读源码与配置要求后以 `root` 运行安装脚本 |
| [vps/tcp-fp-macos-manager.sh](vps/tcp-fp-macos-manager.sh) + [vps/ebpf/](vps/ebpf/) | Linux（`systemd` + `tc` eBPF）出站 TCP SYN 指纹对齐，内嵌由 [vps/ebpf/](vps/ebpf/) 构建的预编译字节码 | `bash vps/tcp-fp-macos-manager.sh --help` |
| [vps/sing-box/](vps/sing-box/README.md) | 独立管理的 sing-box 安装、配置、备份回滚与 TUIC 端口跳跃子项目，独立发布 `code.tar.gz` | 见 [vps/sing-box/README.md](vps/sing-box/README.md) |

使用与安全前提：

- 独立运维脚本均需 `root` 权限（多数依赖 `systemd`），建议先下载落盘审阅；上表标有 `--help` 的脚本可先运行 `--help` 查看说明（部分支持 `--dry-run` 只读预演）。
- `vps/install_cloudflare_ddns.sh` 与 `vps/sync_cloudflare_ddns.sh` 不支持 `--help`——直接执行会进入安装向导或在有效配置下触发自更新与双栈 DDNS 同步，请先阅读脚本头部与配置要求后再运行。
- 涉及防火墙、SSH、内核或网络栈变更前，请先确认远程回退通道并做好现有配置备份。

## 测试、CI 与维护

根目录 [tests/](tests/) 通过 `.gitignore` 白名单追踪核心回归测试，子项目测试位于 [vps/sing-box/tests/](vps/sing-box/tests/)。可在仓库根目录按需运行：

```sh
python3 -m unittest tests/test_snell_manager.py tests/vps/test_debian_kernel_reboot.py tests/vps/test_debian_security_indexes.py
bash tests/vps/test_debian_security_maintain.sh
bash tests/vps/test_snell_manager_ui.sh
(cd vps/sing-box && for f in tests/*.sh tests/audit/*.sh; do bash "$f" || exit 1; done)
```

GitHub Actions 工作流边界：

- [root-regression.yml](.github/workflows/root-regression.yml)：监听 `vps/snell-manager.sh`、`vps/debian-security-maintain.sh`、`tests/**`、`vps/install_cloudflare_ddns.sh`、`rules/surge/**`、根 `*.list` 及自身变更，运行回归测试、DDNS 守卫与镜像比对。
- [sing-box.yml](.github/workflows/sing-box.yml)：监听 `vps/sing-box/**` 及自身变更，运行子项目测试；当 `main` 分支中 `sing-box.sh` 的 `is_sh_ver` 对应标签与 Release 尚未发布时，自动打包 `code.tar.gz`（排除测试目录与临时迁移脚本）并发布 `sing-box-v<版本号>`。

提交信息规范与本地验证钩子（`.githooks/commit-msg`）见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 许可与免责声明

`main` 按路径分别授权。`vps/sing-box/` 为 GPL-3.0，`vps/ebpf/` 为 GPL-2.0。`vps/tcp-fp-macos-manager.sh` 管理脚本本身为 All Rights Reserved，其中嵌入的 `tcp_fp_macos.o` 按 GPL-2.0 分发。已标明 MIT 的脚本保留原版权声明与许可。未另行授权的一方内容为 All Rights Reserved，公开可读不代表获准再分发。

- **`vps/sing-box/`**：衍生自 `233boy/sing-box`，独立按 [GNU GPL v3.0](vps/sing-box/LICENSE) 分发；仓库其余组件未通过 `source` 加载或链接 `vps/sing-box/src/*.sh`。
- **`vps/ebpf/` 与内嵌字节码**：[vps/ebpf/tcp_fp_macos.c](vps/ebpf/tcp_fp_macos.c)、[vps/ebpf/build.sh](vps/ebpf/build.sh) 及编译产物 [vps/ebpf/tcp_fp_macos.o](vps/ebpf/tcp_fp_macos.o)（含内嵌于 [vps/tcp-fp-macos-manager.sh](vps/tcp-fp-macos-manager.sh) 中的预编译 eBPF 字节码）按 [GNU GPL v2.0](vps/ebpf/LICENSE) 许可。
- **其余文件**：未单独声明许可证的规则集、Surge 模块与独立脚本保留所有权利（All Rights Reserved），仅供公开查阅与个人参考。

本仓库全部内容按现状提供（As-Is），不附带任何明示或默示担保；网络分流策略调整及高权限系统维护均存在中断或安全风险，请自行审阅并承担使用后果。
