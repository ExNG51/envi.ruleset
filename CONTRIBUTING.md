# 提交与本地验证

本仓库是个人维护的公开规则与运维工具集。本文定义全仓统一的 Git 提交信息规范与本地验证约定。
[`.githooks/commit-msg`](.githooks/commit-msg) 是机器校验的权威源。规范向前生效，不回溯改写历史。

在仓库根目录执行一次即可启用本地 Hook。

```sh
git config core.hooksPath .githooks
```

## Header

格式为 `<type>(<scope>)[!]: <subject>`。括号和 scope 必填，只有破坏性变更才加 `!`。
整行用英文（ASCII），冒号后留一个空格。subject 用祈使句、一般现在时，以小写字母或数字开头，
保留文件名和专有名词的大小写，末尾不加句号或空白。整行目标 ≤ 64 字符，65–72 仍可通过。

### 选择 type 和 scope

type 表示变更性质，scope 表示所属模块，两者独立。测试、CI 和文档也要选对应模块，
例如 `test(snell)`、`ci(repo)`、`docs(sing-box)`，不能把 `test`、`ci`、`docs` 用作 scope。

- `feat` 新增能力或列表，`fix` 修复错误，`perf` 改善性能。
- `refactor` 调整结构且行为不变，`style` 仅整理格式。
- `build` 调整构建或依赖，`ci` 调整自动化流水线，`test` 增补或修正测试。
- `docs` 仅改文档，`chore` 例行维护、数据更新或版本调整，`revert` 撤销已有变更。

scope 只允许下表十项，选择能覆盖变更的最具体模块。

| scope | 覆盖范围 |
| --- | --- |
| `repo` | 仓库级配置、贡献规范、根级工作流和跨模块维护 |
| `rules` | 所有 `*.list`，在 subject 写明涉及的文件名 |
| `surge` | `Surge/` 下的模块 |
| `vps` | `vps_setup.sh`、`secure_sever.sh`、`debian-security-maintain.sh` 及跨脚本公共改动，subject 标明脚本名 |
| `sing-box` | `vps/sing-box/` 的通用功能、构建与发版 |
| `tuic` | sing-box 内的 TUIC 专项功能与端口跳跃 |
| `snell` | Snell 管理脚本与配套测试 |
| `shadowsocks` | Shadowsocks 管理脚本与配套测试 |
| `ddns` | Cloudflare DDNS 安装与同步 |
| `ebpf` | TCP 指纹管理脚本、eBPF 源码与构建产物 |

`cdn-stable` 的自动整包提交用 `repo`，`main` 的 `rules` 提交仍须在 subject 点名文件。

### 常用写法

```text
chore(rules): add example.org to ChinaDNS.list
chore(rules): remove example.org from GlobalDNS.list
fix(rules): correct a suffix in service.list
chore(rules): add example.org to service.list and emby.list
chore(rules): remove stale entries from ChinaDNS.list and GlobalDNS.list
fix(rules): move example.org from ChinaDNS.list to GlobalDNS.list
feat(rules): add example.list
chore(rules): remove example.list
chore(sing-box): bump version to v1.37
fix(vps): clarify the reboot prompt in vps_setup.sh
```

## Body 与 Footer

Header 与正文或 Footer 之间空一行。带 `!` 时必须在非空正文中说明破坏性影响，
或使用 `BREAKING CHANGE:` / `BREAKING-CHANGE:` Footer，冒号后留空白并在同一行写明影响。
仅写 `Refs:`、`Signed-off-by:` 等普通 Footer 或空的破坏性变更标签均不满足要求。
若说明另起一行，该行须为非空、非 trailer 的正文。
涉及安全边界或至少 3 个文件的复合变更，建议分行写明 Why（原因）、Risk（风险）和 Migration（迁移步骤）。
Footer 放在末尾，用空行与正文分隔。用 `BREAKING CHANGE:` 说明不兼容变更，
用 `Refs:` 关联问题，用 `Co-Authored-By:` 标明共同作者。

## Hook 校验

Hook 去掉 CR，截断 Git 剪刀线及后续 diff，忽略以 `#` 开头的行。以下规则按剩余行判断。

- **豁免** 首行以 `Merge `、`Revert "`、`fixup! `、`squash! `、`amend! ` 开头的 Git 原生消息。
- **拒绝** 消息或首行为空、首行含非 ASCII、格式或枚举非法、首行以句号或空白结尾、首行超过 80 字符、
  正文或 Footer 前第二行未留空，或带 `!` 却既无非空说明正文，也无带说明的
  `BREAKING CHANGE:` / `BREAKING-CHANGE:` Footer。
- **警告** 首行 73–80 字符、subject 首词命中非祈使态词表（如 `added`、`fixes`、`updating`，忽略大小写），
  或正文叙述行超过 80 字符。正文跳过含 `://` 的行、缩进行和 trailer 行（含 `git-subtree-` 前缀）。
  警告不阻断提交。英文表达、祈使语气和变更说明是否充分仍需人工检查。

## 本地核心回归

在仓库根目录按改动范围执行。完整测试与 CI 边界见 [README.md](README.md)。

```sh
python3 -m unittest tests/test_snell_manager.py tests/vps/test_debian_kernel_reboot.py tests/vps/test_debian_security_indexes.py
bash tests/vps/test_debian_security_maintain.sh
bash tests/vps/test_snell_manager_ui.sh
(cd vps/sing-box && bash tests/ci-workflow-coverage.sh && bash tests/release-package-scope.sh)
```
