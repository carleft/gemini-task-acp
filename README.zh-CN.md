<div align="center">

# gemini-task-acp

[English](https://github.com/carleft/gemini-task-acp/blob/main/README.md) | [简体中文](https://github.com/carleft/gemini-task-acp/blob/main/README.zh-CN.md)

**把 Mac 上已经登录的 Gemini Task 变成 T3 Code 中可直接交互的 Agent。**

通过 ACP v1 stdio 复用现有 `Gemini.app` 登录状态，无需 API Key 或额外云端登录；同时支持 Zed、Neovim、JetBrains 等 ACP 客户端。

[![npm](https://img.shields.io/npm/v/gemini-task-acp?style=flat-square)](https://www.npmjs.com/package/gemini-task-acp)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![ACP v1](https://img.shields.io/badge/ACP-v1-0969da?style=flat-square)](https://agentclientprotocol.com)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-orange?style=flat-square)](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)

[快速开始](#quick-start) · [为什么是 Gemini Task？](#why-gemini-task) · [使用要求与限制](#requirements) · [隐私与原理](#privacy-and-safety) · [命令](#commands-and-common-configuration) · [排查](#troubleshooting)

</div>

> **非官方项目声明：** 与 Google 和 Gemini 官方无关；仅在本机驱动你自己已安装并登录的 `Gemini.app`。

<a id="quick-start"></a>
## 快速开始

确认已安装 T3 Code，且官方 `Gemini.app` 已登录、正在运行并显示 Task 模式后，在交互式终端执行：

安装或更新：

```sh
npm i -g gemini-task-acp@latest
```

首次配置（升级后也请重新运行一次，让 T3 加载新版本）：

```sh
gemini-task-acp setup
```

1. 按 macOS 提示完成 **T3 辅助功能**与 **Gemini Safe Storage**（钥匙串）授权。钥匙串请选择 **「始终允许」**；`setup` 不会替你授予权限。
2. 若 T3 Code 尚未启动，请启动或重启它，选择 **Gemini** Provider 并发送一条消息。
3. 若 `setup` 报告问题，运行 `gemini-task-acp doctor`。

> 需要手动配置、[在 T3 Code 中保留 Gemini 图标](https://github.com/carleft/gemini-task-acp/blob/main/docs/setup.zh-CN.md#keep-gemini-icon)、授权细节或 Zed/Neovim/JetBrains 接入？请看 [`docs/setup.zh-CN.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/setup.zh-CN.md)。

[![观看 Gemini.app Task 模式在 T3 Code 中的 25 秒演示](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/demo-cover.png)](https://github.com/user-attachments/assets/f663b16b-2167-417e-bba8-c3596060d895)

[观看 25 秒演示](https://github.com/user-attachments/assets/f663b16b-2167-417e-bba8-c3596060d895)：数据分析与图像生成（使用 v0.3.1 录制，等待时间已压缩）。

<a id="why-gemini-task"></a>
## 为什么是 Gemini Task？

| 你想要什么？ | 可以选择 |
| --- | --- |
| 在 ACP 客户端使用 Google 官方命令行 Agent | [Gemini CLI](https://github.com/google-gemini/gemini-cli/blob/main/docs/cli/acp-mode.md)（`gemini --acp`） |
| 在 T3 Code 使用 Google 官方 Antigravity 编码 Agent | T3 Code 内置 Antigravity Provider |
| 通过 MCP/CLI 将工作派发给 macOS Gemini App | [GeminiDock](https://github.com/hejingzhouai/geminidock) 或 [gemini-task-bridge](https://github.com/xsj0413abc-ui/gemini-task-bridge) |
| **把已登录的 `Gemini.app` Task 模式作为 ACP Agent 直接交互** | **gemini-task-acp**（本地 ACP 命令，暂未收录在官方 ACP Registry） |

这是本机集成，而非 API 反代：账号、工具、网络请求与使用限制仍由 `Gemini.app` 自身管理。

<a id="requirements"></a>
## 使用要求与限制

- **macOS 14+**（Apple Silicon 或 Intel）与 **Node.js 18+**。npm 包内置 universal 原生 Swift 二进制，无 `postinstall`。
- 同一台 Mac 上已安装、已登录并正在运行官方 **`Gemini.app`**（桥接程序不会替你启动它），且**屏幕未锁定**（休眠显示器默认可短暂唤醒，可用 `auto-wake` 关闭）。
- 将 macOS **辅助功能**（AX）权限授予**责任进程**（T3 Code 为 `~/.t3/runtime/launcher/t3`），而非 `gemini-task-acp` 二进制本身。
- **`Gemini.app` 界面语言：** 内置 AX 词表覆盖**英文**与**简体中文（`zh-Hans`）**。若使用其他界面语言，可仅对 `Gemini.app` 切换为英文：`defaults write com.google.GeminiMacOS AppleLanguages -array en`，随后重启。
- **ad-hoc 签名发布包：** 升级到新版本（或 `npx` 缓存变化）后需重新确认一次钥匙串授权；选择 **「始终允许」** 后日常使用与重启电脑不会重复弹窗。
- **同时仅一个前台回合：** 多进程可安全排队，但同一时刻只能有一个活跃提示词占用 `Gemini.app` 前台窗口。`Gemini.app` 私有数据库结构或 AX 标签变化可能导致桥接失效。
- **输入附件与生成图片限制：** 输入图片在发送前会核对目标输入框与剪贴板归属；macOS `NSPasteboard` 无跨应用原子锁，外部剪贴板改动可能中止发送。由于 `ChatInfo2.store` 无法提供将剪贴板字节独立绑定到目标图片的摘要或所有权凭证，Live 原图复制（`Copy image`）已在发起复制前禁用；仅保留可核实的本轮 DB 内联图片与安全 `https://` 链接（链接可能需要已登录客户端才能打开，缺失结果会明确报告）。上方的 v0.3.1 演示录像早于该限制；P0.7 输入/导出约束目前尚未在实机 `Gemini.app` 上验证。

<a id="privacy-and-safety"></a>
## 工作原理与隐私

![gemini-task-acp 本地架构](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/architecture.zh-CN.svg)

- **基于 stdio 的标准 ACP：** 无需开放端口或常驻后台服务，多客户端通过跨进程锁安全排队。
- **辅助功能（AX）仅作控制面：** 发送提示词、管理会话与模型，以及点击权限、停止和可选删除控件。
- **只读本地数据库是唯一回复来源：** 正文、思考过程、工具调用与完成状态只从 `ChatInfo2.store` 只读解密（`mode=ro`、`PRAGMA query_only = ON`），绝不从 AX 抓取。
- **无网络、无注入、默认仅记录元数据：** 桥接程序不发起外部网络请求、不修改 `Gemini.app`、仅读取钥匙串中的用户数据密钥 `key_id == 2`（忽略凭据 `key_id == 1`），且默认不落盘对话内容（可选 `TurnTrace` 默认关闭）。安全与锁机制细节见 [`docs/architecture.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/architecture.md)。

<a id="commands-and-common-configuration"></a>
## 命令

| 命令 | 作用 |
| --- | --- |
| `gemini-task-acp` | 启动 ACP v1 stdio 服务（默认） |
| `gemini-task-acp setup [--dry-run]` | 注册/刷新 T3 Code Provider `gemini`、触发钥匙串授权、在交互式终端为 T3 排队辅助功能请求，并输出只读 `doctor --json` 摘要 |
| `gemini-task-acp uninstall [--dry-run]` | 仅移除 T3 Code Provider 实例（卸载 CLI 请用 `npm uninstall -g gemini-task-acp`） |
| `gemini-task-acp config [<key> [<value>] \| --unset <key>]` | 查看或修改 `~/.config/gemini-task-acp/config.json` 中的 `delete-on-close`（`off` \| `delegated` \| `all`，默认 `off`）与 `auto-wake`（`true` \| `false`，默认 `true`） |
| `gemini-task-acp doctor [--json]` | 严格只读环境检查（绝不弹窗或写入） |
| `gemini-task-acp help` / `--version` | 打印帮助或版本（子命令帮助用 `<command> --help`） |

环境变量覆盖（`GEMINI_TASK_ACP_DELETE_ON_CLOSE`、`GEMINI_TASK_ACP_AUTO_WAKE`）、`T3CODE_HOME`/`T3_PORT` 以及 POSIX 语言设置（默认英文，`LANG=zh_CN.UTF-8` 切换简体中文）详见 [`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md)。运行参数按 **环境变量 → `~/.config/gemini-task-acp/config.json` → 内置默认值** 解析。部分适配器会从提示词派生本地会话标题，并可能把已核实的生成图片或产物落到 `<stateDir>/media/` 与 `<stateDir>/artifacts/`（内联输入图片临时落到 `<stateDir>/tmp-input/`；路径可配置）。

<a id="troubleshooting"></a>
## 排查

| 症状 | 修复方式 |
| --- | --- |
| **T3 Code 提示找不到 `gemini-task-acp`** | 桌面启动的应用可能未继承 shell 的 `PATH`。将 `which gemini-task-acp` 的输出填入**可执行文件**（**Executable**）。 |
| **钥匙串反复弹窗** | 选择 **「始终允许」**。升级 ad-hoc 签名二进制或改变 `npx` 缓存会触发一次重新授权。 |
| **辅助功能权限报错** | 在**系统设置 → 隐私与安全性 → 辅助功能**中启用 **T3** 启动器条目（不是 `gemini-task-acp`、`Gemini` 或终端），然后在交互式终端重跑 `gemini-task-acp setup`。 |
| **未弹出辅助功能提示 / 仍未授权** | 退出 T3，在辅助功能列表中删除旧的 T3/`t3` 条目（可能影响官方 T3），重启 T3 后重跑 `gemini-task-acp setup`。 |

更多排查（回复卡住、`last-turn.log`、`bugreport`、自定义 T3 签名、显示唤醒、Gatekeeper）：[`docs/setup.zh-CN.md#more-troubleshooting`](https://github.com/carleft/gemini-task-acp/blob/main/docs/setup.zh-CN.md#more-troubleshooting)。

## 文档、反馈与许可

- 接入、授权、保留 Gemini 图标与其他 ACP 客户端：[`docs/setup.zh-CN.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/setup.zh-CN.md)
- 配置与语言设置：[`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md)
- 架构与设计决策：[`docs/architecture.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/architecture.md) · [`docs/decisions.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/decisions.md)
- 参与贡献、本地构建、CI 与签名：[`CONTRIBUTING.md`](https://github.com/carleft/gemini-task-acp/blob/main/CONTRIBUTING.md) · [`docs/ci.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/ci.md)
- 文档索引：[`docs/README.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/README.md) · [`CHANGELOG.md`](https://github.com/carleft/gemini-task-acp/blob/main/CHANGELOG.md) · [`SECURITY.md`](https://github.com/carleft/gemini-task-acp/blob/main/SECURITY.md) · [`SUPPORT.md`](https://github.com/carleft/gemini-task-acp/blob/main/SUPPORT.md)

遇到问题？欢迎携带客户端版本、macOS 版本与脱敏后的 `doctor` 结果提交 [Issue](https://github.com/carleft/gemini-task-acp/issues)（请勿分享对话内容或钥匙串数据）。`gemini-task-acp bugreport` 会打包元数据与本机路径供维护者排查，对外分享前请先自行审阅。如果对你有帮助，欢迎点 Star。

源码可用，采用 [MITNC-1.0](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)（`Copyright (c) 2026 Carl Zuo`）：向除 Anthropic, PBC、其关联方及其产品/代理（包括 Claude）外的所有人授予类 MIT 权利，非 OSI 认证的开源许可证。
