<div align="center">

# gemini-task-acp

[English](https://github.com/carleft/gemini-task-acp/blob/main/README.md) | [简体中文](https://github.com/carleft/gemini-task-acp/blob/main/README.zh-CN.md)

**把 Mac 上已经登录的 Gemini Task 变成 T3 Code 中可直接交互的 Agent。**

复用现有 `Gemini.app` 登录状态，无需 API Key、额外的 API 服务或另一次云端登录。

同时支持 Zed、Neovim、JetBrains 等 ACP 客户端。

[![npm](https://img.shields.io/npm/v/gemini-task-acp?style=flat-square)](https://www.npmjs.com/package/gemini-task-acp)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![ACP v1](https://img.shields.io/badge/ACP-v1-0969da?style=flat-square)](https://agentclientprotocol.com)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-orange?style=flat-square)](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)

[快速开始](#quick-start) · [为什么是 Gemini Task？](#why-gemini-task) · [功能概览](#what-it-does) · [使用要求](#requirements) · [工作原理与隐私](#privacy-and-safety) · [配置](#commands-and-common-configuration) · [排查](#troubleshooting)

</div>

> **非官方项目声明：** 与 Google 和 Gemini 官方无关；仅在本机驱动你自己已安装并登录的 `Gemini.app`。

<a id="quick-start"></a>
## 快速开始

你的 Mac 上已安装 T3 Code，官方 `Gemini.app` 已登录、正在运行，且能够使用 Task 模式？在交互式终端执行：

```sh
npm i -g gemini-task-acp
gemini-task-acp setup
```

1. 按 macOS 提示完成 **T3 辅助功能**与 **Gemini Safe Storage**（钥匙串）授权。桥接程序需要这些权限控制 App 并在本机读取加密回复；setup 不会替你授予权限。
2. 若 T3 Code 尚未启动，请启动或重启它，选择 **Gemini** Provider，在自己的测试工作区发送一条提示词。
3. 如果 setup 报告问题，运行 `gemini-task-acp doctor`，并按下方指引排查。

**安装前请确认**：桥接程序支持 macOS 14+，通过 npm 安装需要 Node.js 18+；本机 Gemini.app 仍需满足其自身的硬件、系统和账号要求，且使用期间屏幕必须解锁。参见[使用要求及局限性](#requirements)。

[![观看 Gemini.app Task 模式在 T3 Code 中的 25 秒演示](docs/assets/demo-cover.png)](https://github.com/user-attachments/assets/f663b16b-2167-417e-bba8-c3596060d895)

[观看 25 秒演示](https://github.com/user-attachments/assets/f663b16b-2167-417e-bba8-c3596060d895)：数据分析与图像生成（使用 v0.3.1 录制，等待时间已压缩）。

<a id="why-gemini-task"></a>
## 为什么是 Gemini Task？

如果你已经在 T3 Code 使用多个编码 Agent，希望直接使用 Gemini 桌面端 Task 的交互体验，这个项目将 Task 模式封装为本地 ACP Provider，不只是另开一个聊天窗口或从其他 Agent 后台派活。在 T3 Code 中可以新建 Gemini 会话、查看流式回复、选择支持的模型、恢复会话，并直接处理 Gemini 的原生权限卡片。

| 你想要什么？ | 可以选择 |
| --- | --- |
| 在 ACP 客户端使用 Google 官方命令行 Agent | [Gemini CLI](https://github.com/google-gemini/gemini-cli/blob/main/docs/cli/acp-mode.md)（`gemini --acp`） |
| 在 T3 Code 使用 Google 官方 Antigravity 编码 Agent | T3 Code 内置 Antigravity Provider |
| 通过 MCP/CLI 将工作派发给 macOS Gemini App | [GeminiDock](https://github.com/hejingzhouai/geminidock) 或 [gemini-task-bridge](https://github.com/xsj0413abc-ui/gemini-task-bridge) |
| **把已登录的 Gemini.app Task 模式作为 ACP Agent 直接交互** | **gemini-task-acp**（本地 ACP 命令，暂未收录在官方 ACP Registry） |

这是本机集成，而不是 API 反代。账号、工具、网络请求和使用限制仍由 Gemini.app 自身管理。

<a id="setup-reference"></a>
<a id="1-安装"></a>
<a id="2-接入-t3-code"></a>
<a id="3-首次授权并验证"></a>
<a id="4-其他-acp-客户端"></a>

**需要手动配置、排查授权，或接入其他 ACP 客户端？** 请直接查看[进阶接入与排查指南](https://github.com/carleft/gemini-task-acp/blob/main/docs/setup.zh-CN.md)，其中包含 Zed、Neovim、JetBrains 配置说明。

<a id="what-it-does"></a>
## 功能概览

- **复用现有登录态：** 将本机 `Gemini.app` 会话接入 ACP 客户端，无需 API Key 或额外云端登录。
- **与其他 Provider 共用工作区：** 在 T3 Code 中让 `gemini-task-acp` 与 Codex、Claude、Antigravity 等并列运行并自由切换。
- **保持交互式对话：** 流式输出回复与思考过程，并将 Gemini 的原生权限卡片转发给客户端。
- **管理模型与会话：** 动态发现可切换模型，支持取消、会话列表、恢复与标题更新。
- **安全排队并发任务：** 多个客户端或桥接进程可同时面向同一个 `Gemini.app`，不会争抢其前台界面。
- **自包含且可诊断：** npm 包内置 universal 原生 Swift 二进制，无 `postinstall`；`doctor` 可检查本机配置。

<a id="requirements"></a>
## 使用要求

- Apple Silicon 或 Intel Mac，运行 **macOS 14 (Sonoma) 或更高版本**。
- 通过 npm 安装需要 **Node.js 18+**。
- 同一台 Mac 上已安装、已登录并正在运行官方 **`Gemini.app`**；桥接程序不会替你启动它。
- 将 macOS **辅助功能**（AX）权限授予启动 `gemini-task-acp` 的**责任进程**（对于 T3 Code，即其启动器 `~/.t3/runtime/launcher/t3`），而非二进制本身。
- **屏幕未锁定且显示器已唤醒**。屏幕未锁定时，休眠显示器默认可被短暂唤醒；参见[自动唤醒配置](#commands-and-common-configuration)。

<a id="limitations"></a>
## 局限性

- **ad-hoc 签名发布包：** 选择 **「始终允许」** 后，日常使用与重启电脑都不会重复弹窗；仅在手动升级发布版本（或 `npx` 缓存变化）时需要重新确认一次钥匙串授权。
- **`Gemini.app` 界面语言：** 内置 AX 控件词表仅覆盖 **英文** 与 **简体中文（`zh-Hans`）**（暂不支持繁体中文、日文或其他语言）。若检测到 `Gemini.app` 使用其他界面语言，`doctor` 会主动告警，可仅对 `Gemini.app` 切换为英文：`defaults write com.google.GeminiMacOS AppleLanguages -array en`（随后重启 `Gemini.app`）。
- **同时仅一个前台回合：** 同一时刻只能有一个活跃提示词占用 `Gemini.app` 前台窗口。
- **未收录在官方 ACP Registry：** 请使用 `gemini-task-acp setup` 或按上文手动配置本地 T3 Code。
- **依赖私有存储与界面：** `Gemini.app` 的本地数据库结构或辅助功能标签变化后，桥接可能失效。

<a id="privacy-and-safety"></a>
## 工作原理与隐私

![gemini-task-acp 本地架构](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/architecture.zh-CN.svg)

- **基于 stdio 的标准 ACP：** 客户端通过本地 ACP v1 stdio 与 `gemini-task-acp` 通信，无需开放端口或单独启动服务。
- **辅助功能（AX）仅作控制面：** 发送提示词、管理会话与模型，以及点击权限、停止和可选的删除控件。
- **本地数据库是唯一回复来源：** 回复正文、思考过程、工具调用与完成状态只从 `ChatInfo2.store` 只读解密，绝不从 AX 窗口抓取。
- **无网络、无注入：** 桥接程序不发起外部网络请求，也从不向 `Gemini.app` 注入代码或修改它。

<details>
<summary>实现与安全细节</summary>

- **串行化：** 同一进程内的回合由 `turnQueue` 串行执行。跨桥接进程的逻辑 AX 临界区使用 `<stateDir>/ax-ui.lock` 上的 advisory `flock` 排队；数据库观测与权限等待不持锁。
- **只读 SQLite：** 数据库以 `mode=ro` 和 `PRAGMA query_only = ON` 打开，绝不修改。
- **最小化解密范围：** 钥匙串条目 `Gemini Keys`（授权弹窗显示为 `Gemini Safe Storage`）仅提供用户数据密钥 `key_id == 2`；忽略凭据 `key_id == 1`，并用 `memset_s` 清零密钥缓冲。
- **默认仅记录元数据：** `last-turn.log`、`turns/` 与 `doctor` 只记录长度、耗时、计数与事件名。可选 `TurnTrace` 内容日志默认关闭，仅在设置 `GEMINI_TASK_ACP_TRACE_CONTENT=1` 或创建 `<LOG_DIR>/trace-content.enabled` 时开启。
- **休眠显示器：** 屏幕未锁定但显示器休眠时，默认通过 `/usr/bin/caffeinate -u -t 2` 短暂唤醒；设置 `GEMINI_TASK_ACP_AUTO_WAKE=0` 可关闭。

</details>

<a id="commands-and-common-configuration"></a>
## 命令与常用配置

| 命令 | 作用 |
| --- | --- |
| `gemini-task-acp` | 启动 ACP v1 stdio 服务（默认） |
| `gemini-task-acp setup [--dry-run]` | 配置 T3 Code Provider 实例 `gemini`，交互式运行时执行钥匙串授权并为 T3 启动的 Provider 排队一次性辅助功能请求，然后输出只读 `doctor --json` 快速体检摘要；T3 运行时通过本地 RPC 更新并重新探测，未运行时备份并原子写入 `settings.json`。（`setup t3` 仍作为静默别名保留。） |
| `gemini-task-acp uninstall [--dry-run]` | 仅移除 T3 Code 的 Provider 实例（不会卸载 npm 包、钥匙串、辅助功能、配置、会话或日志；如需卸载 CLI，请运行 `npm uninstall -g gemini-task-acp`）。（`uninstall t3` 仍作为静默别名保留。） |
| `gemini-task-acp config` / `config <key>` / `config <key> <value>` / `config --unset <key>` | 查看或修改 `~/.config/gemini-task-acp/config.json`（权限 `0600`）中的持久化配置 |
| `gemini-task-acp doctor [--json]` | 严格只读检查辅助功能（shell 与最近一次 ACP host 快照）、非交互钥匙串状态、`Gemini.app`、登录态、锁屏、显示器、数据库可读性与清理统计；绝不弹窗或写入 |
| `gemini-task-acp help` | 打印顶层帮助（子命令帮助使用 `<command> --help`） |
| `gemini-task-acp --version` / `--help` | 打印版本（`-v`/`-V`）或帮助信息（`-h`） |

### 持久化配置

```sh
gemini-task-acp config
gemini-task-acp config delete-on-close
gemini-task-acp config delete-on-close delegated
gemini-task-acp config --unset delete-on-close
```

配置保存在 `~/.config/gemini-task-acp/config.json`（权限 `0600`）。优先级为：**环境变量 > 配置文件 > 内置默认值**。2 个公开配置键为：`delete-on-close`（`off` | `delegated` | `all`，默认 `off`）与 `auto-wake`（`true` | `false`，默认 `true`）。

公开环境变量覆盖（空字符串视为未设置）：

| 变量 | 默认值 | 作用 |
| --- | --- | --- |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE` | `off` | 覆盖 `delete-on-close`（`off`、`delegated` 或 `all`） |
| `GEMINI_TASK_ACP_AUTO_WAKE` | 开 | 覆盖 `auto-wake`（`0` / `false` / `no` 禁用短暂唤醒休眠显示器） |

`setup` 与 `uninstall` 同样支持 T3 的 `T3CODE_HOME`（默认 `~/.t3`）与 `T3_PORT`（默认 `3773`）环境变量。完整说明见 [`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md)。

### 语言与区域设置

输出默认为英文；设置 `LANG=zh_CN.UTF-8` 或 `LC_ALL=zh_CN.UTF-8` 可切换为简体中文。JSON 输出与日志保持英文，而 AX 控件匹配不受当前语言环境变量影响，始终同时支持英文与简体中文（`zh-Hans`）。若 `Gemini.app` 运行在繁体中文、日文、德文等其他界面语言下，`gemini-task-acp doctor` 会主动给出 `WARN` 提示；可仅对 `Gemini.app` 单独切换为英文界面：

```sh
defaults write com.google.GeminiMacOS AppleLanguages -array en
```

随后重启 `Gemini.app` 即可生效。

<details>
<summary>POSIX 区域设置优先级</summary>

优先级遵循标准 POSIX/gettext 规则（`LC_ALL` > `LC_MESSAGES` > `LANG`，空值跳过，`C`/`POSIX` 强制英文并忽略 `LANGUAGE`，否则按冒号分隔的 `LANGUAGE` 列表中首个 `en*`/`zh*` 决定）。详见 [`docs/configuration.md#language--locale`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md#language--locale)。

</details>

<a id="troubleshooting"></a>
## 排查

| 症状 | 排查与修复 |
| --- | --- |
| **T3 Code 提示找不到 `gemini-task-acp`** | 从桌面启动的应用可能未继承 shell 的 `PATH`。将 `which gemini-task-acp` 的输出填入 **可执行文件**（英文界面为 **Executable**）。 |
| **钥匙串反复弹窗** | 选择 **「始终允许」**。升级 ad-hoc 签名的二进制或改变 `npx` 缓存都会改变其身份并再次触发授权。 |
| **辅助功能权限报错** | 在 **系统设置 → 隐私与安全性 → 辅助功能** 中启用责任进程——对于 T3 Code，即 **T3** 启动器条目——而不是 `gemini-task-acp`、`Gemini` 或你的终端。请在交互式终端中重新运行 `gemini-task-acp setup`，让 T3 启动的 Provider 收到一次性请求；`doctor` 的辅助功能值只反映终端/shell 范围。 |
| **没有出现辅助功能弹窗 / 权限仍未授予** | 可能存在过期或不匹配的 T3/`t3` 条目。请退出 T3，在 **系统设置 → 隐私与安全性 → 辅助功能** 中用减号删除旧的 T3/`t3` 条目（这可能影响官方 T3），重新启动 T3，再重新运行 `gemini-task-acp setup`。`setup` 从不自动重置 TCC。 |
| **自定义 T3 重新构建/更新后丢失辅助功能授权** | ad-hoc 签名的启动器会改变代码身份并使授权失效。请使用固定的 Apple Development 身份和唯一稳定的 identifier 为外部自定义 T3 启动器签名；参见 [CONTRIBUTING.md](https://github.com/carleft/gemini-task-acp/blob/main/CONTRIBUTING.md#local-code-signing-reducing-keychain-prompts-on-rebuild)。 |
| **锁屏、显示器休眠或未登录** | 解锁 Mac，保持显示器唤醒或使用[自动唤醒配置](#commands-and-common-configuration)，并打开、登录 `Gemini.app`；运行 `gemini-task-acp doctor --json`。 |
| **回复卡住或为空** | 查看 `~/.config/gemini-task-acp/last-turn.log`（仅元数据）并运行 `gemini-task-acp doctor`；若钥匙串未授权，请在交互式终端重新运行 `gemini-task-acp setup`。提交 Issue 时，维护者可通过 `gemini-task-acp bugreport` 收集脱敏诊断包。 |
| **下载归档触发 Gatekeeper 警告** | 优先通过 `npm i -g gemini-task-acp` 安装，避免使用浏览器下载的未公证归档。 |

## 日常 CI

在 macOS 上运行 `bash scripts/ci.sh`，即可在独立目录验证已提交的 HEAD。仓库所有者向符合信任条件的开放 PR 或默认分支推送后，[local-ci](https://github.com/carleft/local-ci) 会自动执行检查，并向 GitHub 回传 **local-ci / test**。发布流程仍由 GitHub Actions 执行。详见 [CI 运行与排障指南](https://github.com/carleft/gemini-task-acp/blob/main/docs/ci.md)。

## 使用反馈

在 ACP 客户端试过了吗？如果首次接入遇到问题，欢迎在 [Issues](https://github.com/carleft/gemini-task-acp/issues) 提供客户端版本、macOS 版本和脱敏后的 `doctor` 结果（请勿分享对话内容、密钥或钥匙串数据）。如果对你有用，欢迎点 Star，让其他开发者更容易发现它。

<a id="development-and-license"></a>
## 开发与许可

- 参与贡献、本地构建、`.tgz` 测试、`make test` / Live E2E 与本地签名：[`CONTRIBUTING.md`](https://github.com/carleft/gemini-task-acp/blob/main/CONTRIBUTING.md)
- 文档索引：[`docs/README.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/README.md)
- 架构与设计决策：[`docs/architecture.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/architecture.md) · [`docs/decisions.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/decisions.md)
- 完整配置参考：[`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md)
- 安全策略：[`SECURITY.md`](https://github.com/carleft/gemini-task-acp/blob/main/SECURITY.md)
- 变更日志：[`CHANGELOG.md`](https://github.com/carleft/gemini-task-acp/blob/main/CHANGELOG.md)
- 支持与求助：[`SUPPORT.md`](https://github.com/carleft/gemini-task-acp/blob/main/SUPPORT.md)

`gemini-task-acp` 为源码可用（source-available）项目，采用 [MIT + NO CLAUDE License (MITNC-1.0)](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)，`Copyright (c) 2026 Carl Zuo`。它向除 Anthropic, PBC、其关联方及其产品/代理（包括 Claude）以外的所有人授予类 MIT 权利。该许可并非 OSI 认证的开源许可证，完整条款请参阅 [`LICENSE`](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)。
