# envi.ruleset

本仓库收录网络规则、Surge 模块与 VPS 维护工具。

| 路径 | 内容 |
| --- | --- |
| 根目录的 `*.list` | 按服务或用途组织的规则集 |
| [Surge/](Surge/) | Surge 模块 |
| [vps/](vps/) | 独立的 VPS 安装与维护脚本、eBPF 工具 |
| [vps/sing-box/](vps/sing-box/) | sing-box 管理脚本、TUIC 端口跳跃管理与组件测试 |
| [tests/](tests/) | 仓库级回归测试 |

安装和迁移步骤见 [sing-box 管理脚本说明](vps/sing-box/README.md)。组件使用 `sing-box-v<版本号>` 标签发布，发布包为 `code.tar.gz`。

## 组件许可

`vps/sing-box/` 是独立子项目，按 [GNU GPL 第 3 版](vps/sing-box/LICENSE) 分发。其他规则集、Surge 模块和 `vps/*.sh` 是独立作品，未通过 `source` 加载或链接 `vps/sing-box/src/*.sh`。该组件的许可证仅适用于该子项目。
