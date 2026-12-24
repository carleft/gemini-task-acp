<div align="center">

# gemini-task-acp

[English](https://github.com/carleft/gemini-task-acp/blob/main/README.md) | [简体中文](https://github.com/carleft/gemini-task-acp/blob/main/README.zh-CN.md)

**在 T3 Code 与其他 ACP 客户端中直接使用本机已登录的 Gemini.app（Task 模式）。**

[![npm](https://img.shields.io/npm/v/gemini-task-acp?style=flat-square)](https://www.npmjs.com/package/gemini-task-acp)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![ACP v1](https://img.shields.io/badge/ACP-v1-0969da?style=flat-square)](https://agentclientprotocol.com)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-orange?style=flat-square)](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)

```sh
npm i -g gemini-task-acp
```

[功能概览](#what-it-does) · [使用要求](#requirements) · [快速开始](#quick-start) · [隐私与安全](#privacy-and-safety) · [局限性](#limitations) · [命令与配置](#commands-and-common-configuration) · [排查](#troubleshooting) · [许可](#development-and-license)

</div>

> **非官方项目声明：** `gemini-task-acp` 是独立项目，与 Google 或 Gemini 官方没有任何关联或背书。它仅在本机驱动你自己已安装并登录的 `Gemini.app`。

<a id="what-it-does"></a>
## 功能概览

- **复用 `Gemini.app` 登录态：** 将本机已有的 Google 登录会话接入 ACP 客户端，无需 API Key 或额外登录。
- **流式输出回复与思考过程：** 从 Gemini 本地数据库只读获取助手正文与 thought 更新，并通过 ACP v1 stdio 实时转发。
- **完整交互控制：** 支持发送消息、取消运行中回合、会话恢复/列表/标题更新，以及动态发现可切换模型。
- **原样转发原生权限卡片：** 当 Gemini 请求访问目录或调用工具时，通过 `session/request_permission` 交给客户端决定允许或拒绝。
- **自包含 macOS 二进制：** npm 包内置 universal（`arm64` + `x64`）原生 Swift 二进制，无 `postinstall` 钩子或额外网络下载。
- **内置环境诊断：** `gemini-task-acp doctor` 可检查辅助功能、`Gemini.app`、登录状态、锁屏/显示器休眠与本地数据库可读性。

### 工作原理

![gemini-task-acp 本地架构](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/architecture.zh-CN.svg)

- **基于 stdio 的标准 ACP：** 客户端（如 T3 Code 或 Zed）通过本地 stdio 以 Agent Client Protocol 与 `gemini-task-acp` 通信，无需开放端口或单独启动服务。
- **辅助功能作为控制面：** `gemini-task-acp` 仅通过 macOS 辅助功能 API 驱动官方 `Gemini.app` 的控制面：发送提示词、切换与新建会话、选择模型、点击权限卡片与停止按钮、可选的会话删除（`delete-on-close` / `gc-chats`）、附加剪贴板图片、导出原始图片、关闭临时弹窗，以及在屏幕未锁定时通过 `/usr/bin/caffeinate -u -t 2` 短暂唤醒休眠显示器（设置 `GEMINI_TASK_ACP_AUTO_WAKE=0` 可关闭）。
- **只读读取本地回复：** 回复正文、思考过程、工具调用与完成状态只从 Gemini 加密的本地数据库（`ChatInfo2.store`，以只读方式打开，经你授权 macOS 钥匙串后在本地解密）解密获得，绝不从 AX 窗口抓取，也绝不修改 Gemini 的存储。
- **多实例安全排队：** 多个 ACP 桥接进程可以同时运行并共享同一个 `Gemini.app`。跨进程的逻辑 AX 临界区通过 `<stateDir>/ax-ui.lock` 上的建议性 `flock` 串行化（默认 `GEMINI_TASK_ACP_AX_LOCK_TIMEOUT=30` 秒）；在同一进程内，回合仍由 `turnQueue` 串行化，数据库流式观测与客户端权限等待不会持有 AX 锁。
- **无网络、无注入：** `gemini-task-acp` 不发起任何网络请求，也不向 `Gemini.app` 注入或修改代码。你的 Google 登录与所有云端流量都严格留在官方应用内。

<a id="requirements"></a>
## 使用要求

- **macOS 14 (Sonoma) 或更高版本**（Apple Silicon 或 Intel）。
- **Node.js 18+**（用于通过 npm 安装）。
- **官方 `Gemini.app`**（`com.google.GeminiMacOS`）已安装、已登录且**正在同一台 Mac 上运行**（本工具不会替你启动 Gemini）。
- **辅助功能权限**授予给启动 `gemini-task-acp` 的**宿主应用**（如 `T3 Code`、`终端`、`iTerm2` 或 `Zed`），而不是二进制文件本身。
- **屏幕未锁定且显示器保持唤醒**，以便 macOS WindowServer 将 Gemini 主窗口暴露给辅助功能。若屏幕未锁定但显示器休眠，`gemini-task-acp` 会通过 `/usr/bin/caffeinate -u -t 2` 短暂唤醒；设置 `GEMINI_TASK_ACP_AUTO_WAKE=0` 可关闭此行为。锁屏状态无法驱动。
- **钥匙串访问 `Gemini Safe Storage`：** 由于读取回复需要访问 Gemini 加密的本地数据库，macOS 会弹窗请求允许访问钥匙串中的 `Gemini Safe Storage`。你可能需要输入 macOS 登录密码或使用触控 ID（Touch ID）；选择 **「始终允许」** 后，同一版本不再重复弹窗。

<a id="quick-start"></a>
## 快速开始

### 1. 安装

推荐通过 npm 全局安装：

```sh
npm i -g gemini-task-acp
npm update -g gemini-task-acp   # 后续升级
```

> **关于 `npx`（仅作回退方案）：** 仅当 T3 Code 找不到全局 `gemini-task-acp` 命令且你不想填写绝对路径时，才使用 `npx -y gemini-task-acp`。如果一直复用同一份已授权过的缓存二进制，不一定每次都会弹窗；但 `npx` 可能会解析、更新或缓存另一份包副本，二进制或版本变化会再次触发 macOS 钥匙串授权。全局安装更稳定。

### 2. 接入 T3 Code

`gemini-task-acp` 不在官方 ACP Registry 中（Registry 要求提供 ACP `authMethods`，而本服务直接复用 `Gemini.app` 的登录态）。在 T3 Code 中手动添加一次本地 ACP 命令即可：

1. 打开 T3 Code → **Settings → Providers → Add provider → Show more → Local ACP command**。
2. 将 **Command** 设为 `gemini-task-acp`。
   - 若从桌面启动的 T3 Code 找不到该命令，请在终端运行 `which gemini-task-acp`（或 `npm prefix -g`），将得到的完整绝对路径填入。
   - 仅作回退方案：将 **Command** 设为 `npx`，**Arguments** 分行填写 `-y` 和 `gemini-task-acp`。
3. 使用全局命令时 **Arguments** 留空，将 **Display name** 设为 `Gemini Task ACP`。
4. 添加并启用后，选择 **Gemini Task ACP** 发送一条消息。

### 3. 授权首次运行权限并验证

1. **辅助功能：** 打开 **系统设置 → 隐私与安全性 → 辅助功能**，勾选宿主应用（在 T3 Code 中使用勾选 **T3 Code**；手动运行 `doctor` 勾选 **终端 / iTerm2**）。
2. **钥匙串：** 首次读取回复时 macOS 会请求访问 `Gemini Safe Storage`。使用登录密码或触控 ID 验证，并选择 **「始终允许」**。
3. **Gemini 权限卡片：** 当 Gemini 需要访问工作区目录或工具时，原生权限卡片会转发到 T3 Code，由你决定允许或拒绝。
4. **验证就绪状态：**
   ```sh
   gemini-task-acp doctor
   gemini-task-acp doctor --check-decrypt
   ```
   确认 `doctor` 报告就绪（或 `doctor --json` 显示 `"ready": true`），且 `--check-decrypt` 退出码为 `0`。

### 4. 其他 ACP 客户端

在 T3 Code 跑通后，可将同样的命令填入其他 ACP 客户端（Zed、Neovim、JetBrains）的配置中（例如 Zed `settings.json` 的 `agent_servers`）：

```json
{
  "command": "gemini-task-acp"
}
```

非 T3 客户端会自动使用 `GenericClientAdapter`。如果客户端找不到全局命令，优先填写 `which gemini-task-acp` 的绝对路径，而不是 `npx -y gemini-task-acp`，以减少重复的钥匙串授权。

<a id="privacy-and-safety"></a>
## 隐私与安全

- **只读本地数据库：** 以严格只读模式（`mode=ro`，`PRAGMA query_only = ON`）打开 Gemini 的本地 SQLite 数据库，绝不写入。
- **最小化内存解密：** 从钥匙串读取 `Gemini Keys` 后仅解析用户数据密钥 `key_id == 2`（忽略 `key_id == 1` 凭据），用后通过 `memset_s` 清零内存缓冲。
- **仅作控制面：** 辅助功能严格只用于控制操作：发送提示词、切换与新建会话、选择模型、点击权限卡片与停止按钮、可选的会话删除（`delete-on-close` / `gc-chats`）、附加剪贴板图片与导出原始图片、关闭临时弹窗，以及在屏幕未锁定时通过 `/usr/bin/caffeinate -u -t 2` 短暂唤醒休眠显示器（设置 `GEMINI_TASK_ACP_AUTO_WAKE=0` 可关闭）。回复正文、思考过程、工具调用与完成状态只从只读的 `ChatInfo2.store` 解密获得，绝不从 AX 窗口抓取。
- **无网络、无代码注入：** 不发起任何外部网络请求，也不向 `Gemini.app` 注入或修改代码。
- **默认仅元数据日志：** `~/.config/gemini-task-acp/` 下的回合日志（`last-turn.log` 与 `turns/`）及 `doctor --check-decrypt` 仅记录元数据（字符数、耗时、事件名），不含提示词或回复正文。
- **可选内容追踪：** `TurnTrace` 内容追踪默认关闭，仅在显式设置 `GEMINI_TASK_ACP_TRACE_CONTENT=1` 或创建 `<LOG_DIR>/trace-content.enabled` 时开启。

<a id="limitations"></a>
## 局限性

- **仅支持 macOS：** 依赖 macOS 辅助功能、钥匙串和 macOS 版 `Gemini.app`（npm 会拒绝非 macOS 安装）。
- **同时仅一个前台回合：** 同一时刻只能有一个活跃回合占用 `Gemini.app` 前台窗口。同一进程内的回合由 `turnQueue` 串行化；多个 ACP 桥接进程可以同时运行，其逻辑 AX 操作会在 `<stateDir>/ax-ui.lock` 上安全排队，而数据库流式观测与权限等待不持锁。
- **需保持运行且未锁屏：** `Gemini.app` 必须保持打开且已登录，屏幕未锁定。屏幕未锁定但显示器休眠时，会通过 `/usr/bin/caffeinate -u -t 2` 短暂唤醒，除非设置 `GEMINI_TASK_ACP_AUTO_WAKE=0`；锁屏状态无法驱动。
- **T3 Code 需手动添加：** 未收录在官方 ACP Registry 中，需要手动配置一次 Local ACP command。
- **ad-hoc / 未公证签名：** 当前发布包二进制采用 ad-hoc 签名，升级新版本后二进制哈希（`cdhash`）变化会重新触发一次钥匙串授权。（升级**不会**让宿主应用的辅助功能权限失效。）
- **依赖私有存储与界面结构：** 依赖 `Gemini.app` 的私有本地数据库格式与辅助功能标签，`Gemini.app` 更新后可能需要适配。

<a id="commands-and-common-configuration"></a>
## 命令与常用配置

| 命令 | 作用 |
| --- | --- |
| `gemini-task-acp` | 启动 ACP v1 stdio 服务（默认） |
| `gemini-task-acp doctor [--json] [--check-decrypt]` | 检查辅助功能、`Gemini.app`、登录态、锁屏、显示器、数据库可读性与清理统计；仅在传入 `--check-decrypt` 时访问钥匙串（只输出元数据） |
| `gemini-task-acp gc-chats [--apply] [--delegated-only\|--all] [--older-than <sec>] [--json]` | 预览或清理 `sessions.json` 中的过期空壳及已关闭/孤儿 Gemini 对话（默认 dry-run） |
| `gemini-task-acp --version` / `--help` | 打印版本或帮助信息 |

常用环境变量（空字符串视为未设置）：

| 变量 | 默认值 | 作用 |
| --- | --- | --- |
| `GEMINI_TASK_ACP_CLIENT_ADAPTER` | 自动 | 强制指定 `generic` 或 `t3` 适配器 |
| `GEMINI_TASK_ACP_T3_PROMPT_MODE` | `compact` | T3 提示词信封模式：`compact` 或 `raw` |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE` | `off` | `session/close` 策略：`off`（仅标记待 `gc-chats --apply` 清理，不抢焦点）、`delegated` 或 `all` |
| `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION` | 开 | 设为 `0` / `false` / `no` 可禁用交互式钥匙串弹窗 |
| `GEMINI_TASK_ACP_AUTO_WAKE` | 开 | 设为 `0` / `false` / `no` 可禁用通过 `/usr/bin/caffeinate -u -t 2` 短暂唤醒休眠显示器 |
| `GEMINI_TASK_ACP_AX_LOCK_TIMEOUT` | `30` | 等待跨进程 AX 队列锁 `<stateDir>/ax-ui.lock` 的秒数 |
| `GEMINI_TASK_ACP_SCRATCH_DIRS` | 空 | 冒号分隔的目录列表，generic 适配器在这些目录跳过 `[Working Directory: ...]` |
| `GEMINI_TASK_ACP_MODELS` | 动态发现 | 逗号分隔的模型列表，覆盖动态发现 |
| `GEMINI_TASK_ACP_TRACE_CONTENT` | 关 | `1` / `true` / `on` 开启可选 `TurnTrace` JSONL 日志 |

完整环境变量表与适配器识别规则见 [`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md)。

### 语言与区域设置

输出默认为英文；设置 `LANG=zh_CN.UTF-8`（或 `LC_ALL=zh_CN.UTF-8`）可切换为简体中文。优先级遵循标准 POSIX/gettext 规则（`LC_ALL` > `LC_MESSAGES` > `LANG`，空值跳过，`C`/`POSIX` 强制英文并忽略 `LANGUAGE`，否则按冒号分隔的 `LANGUAGE` 列表中首个 `en*`/`zh*` 决定）。JSON 输出与日志保持英文不变，AX 控件匹配则自动同时兼容英文与简体中文，不受当前语言环境变量影响。详见 [`docs/configuration.md#language--locale`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md#language--locale)。

<a id="troubleshooting"></a>
## 排查

- **T3 Code 提示找不到命令：** 从桌面启动的 T3 Code 可能未继承终端的 `PATH`。请在终端运行 `which gemini-task-acp` 并将绝对路径填入 **Command**（或退回使用 `npx` 加 `-y` 与 `gemini-task-acp`）。
- **钥匙串反复弹窗：** 在 macOS 弹窗中为 `Gemini Safe Storage` 选择 **「始终允许」**。升级 ad-hoc 签名的新版本，或由 `npx` 拉取到不同缓存副本，都会因哈希变化重新触发一次授权。
- **辅助功能权限报错：** 确认 **系统设置 → 隐私与安全性 → 辅助功能** 勾选的是启动本命令的**宿主应用**（如 `T3 Code` 或 `终端`），而非二进制本身。重装或更新宿主应用后请重新确认。
- **锁屏、休眠或未登录：** 运行 `gemini-task-acp doctor --json`。锁屏时 WindowServer 不会暴露主窗口，且本工具不会替你启动或登录 `Gemini.app`。屏幕未锁定但显示器休眠时，会通过 `/usr/bin/caffeinate -u -t 2` 短暂唤醒，除非设置 `GEMINI_TASK_ACP_AUTO_WAKE=0`。
- **回复卡住或为空：** 先查看 `~/.config/gemini-task-acp/last-turn.log`（仅元数据），再运行 `gemini-task-acp doctor --check-decrypt`。若近期升级过 `Gemini.app`，请留意仓库 Issue。
- **下载归档触发 Gatekeeper 警告：** 请优先通过 `npm i -g gemini-task-acp` 安装，避免用浏览器手动下载带 `com.apple.quarantine` 属性的未公证归档。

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
