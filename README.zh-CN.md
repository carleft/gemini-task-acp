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

1. 按 macOS 提示完成 **T3 辅助功能**与 **Gemini Safe Storage（钥匙串）**授权。桥接程序需要这些权限控制 App 并在本机读取加密回复；setup 不会替你授予权限。
2. 若 T3 Code 尚未启动，请启动或重启它，选择 **Gemini** Provider，在自己的测试工作区发送一条提示词。
3. 如果 setup 报告问题，运行 `gemini-task-acp doctor`，并按下方指引排查。

**安装前请确认：**桥接程序支持 macOS 14+，通过 npm 安装需要 Node.js 18+；本机 Gemini.app 仍需满足其自身的硬件、系统和账号要求，且使用期间屏幕必须解锁。参见[使用要求及局限性](#requirements)或[详细接入说明](#setup-reference)。

![gemini-task-acp 将 Gemini.app 桥接到 T3 Code 等 ACP 客户端](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/hero.jpg)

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
## 详细接入说明

### 1. 安装

推荐全局安装；仅在无法使用全局安装时才回退到 `npx`（详见下方）。

<details>
<summary><code>npx</code> 回退与钥匙串授权</summary>

仅当 T3 Code 找不到全局安装且不方便填写绝对路径时，才使用 `npx -y gemini-task-acp`。`npx` 可能解析或缓存不同的包构建；由于发布包采用 ad-hoc 签名，二进制哈希变化会再次触发 macOS 钥匙串授权。钥匙串条目名为 `Gemini Keys`，而 macOS 授权弹窗标题为 `Gemini Safe Storage`；使用稳定的全局安装时，请在弹窗中选择 **「始终允许」**。

</details>

### 2. 接入 T3 Code

<details>
<summary>setup 会改动什么、如何升级</summary>

（`gemini-task-acp setup t3` 仍作为静默别名保留。）该命令会注册一个实例 ID 为 `gemini`、显示名称为 `Gemini` 的本地 ACP 实例（`--dry-run` 只预览、不写入）。它会自动解析 `gemini-task-acp` 的绝对路径，并在重复运行时保留已有的 `environment` / `commandArgs` / `displayName`；若 T3 安装使用自定义目录或端口，可设置 `T3CODE_HOME`（默认 `~/.t3`）或 `T3_PORT`（默认 `3773`）。若 T3 Code 正在运行（需 Node 22+ 与 `t3` CLI），命令会通过 T3 的本地 RPC 更新配置，并自动重启/重新探测该 Provider，让新版本立即生效；若 T3 Code 未运行，则会先备份再原子写入 `~/.t3/userdata/settings.json`（之后请启动或重启 T3）。配置完成后还会自动执行一次严格只读的 `doctor --json` 快速体检（以非交互方式检查钥匙串，不会弹窗），直接输出精简的就绪状态与下一步修复命令。在交互式终端中，若数据库可读且钥匙串尚未授权，`setup` 还会显式触发钥匙串授权（超时 120 秒）。

从 v0.3.1 升级时，旧脚本可在过渡期内继续使用 `setup t3` 及其 `--instance-id`、`--command-path`、`--no-restart`、`--no-check` 等参数。新集成请使用 `setup`。交互授权成功后，setup 会区分解密验证成功、尚无助手回复可验证和解密失败。只读的 `doctor` 仅检查钥匙串访问状态，不验证回复解密。

要移除这样创建的自定义实例，请先运行 `gemini-task-acp uninstall t3 --instance-id <id> --dry-run`，核对目标后再去掉 `--dry-run`。如果可执行文件改过名，还需传入与原配置完全一致的 `--command-path <path>`。

在交互式终端中运行且本次 setup 会启动或重启 Provider 时，`setup` 还会为 T3 启动器写入一次性的辅助功能请求；由 T3 启动的 Provider 会消费该请求，并以 T3 自己的责任进程身份向 macOS 请求辅助功能弹窗。详见[首次授权并验证](#3-首次授权并验证)。

ACP v1 没有「有更新可用」的推送通知，因此用 `npm update -g gemini-task-acp` 升级后，请重新运行 `gemini-task-acp setup`（或在 T3 中切换/重启该 Provider），让 T3 加载新二进制并读取更新后的版本。

</details>

<details>
<summary>或在 UI 中手动配置</summary>

在 T3 Code 中添加一次本地 ACP 命令，表单内容应与下图一致：

![T3 Code 0.1.17 本地 ACP 命令三步配置](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/t3-setup-flow.png)

1. 打开 **设置 → 智能体提供方 → 添加提供方 → 显示更多 → 本地 ACP 命令**。
2. 在 **可执行文件**（旧版 T3 Code 可能显示为 **Command**）中填入 `gemini-task-acp`；若桌面版 T3 找不到该命令，请运行 `which gemini-task-acp` 并填入输出中的绝对路径。全局安装时 **参数** 留空（仅 `npx` 回退时分行填入 `-y` 和 `gemini-task-acp`）。**变量**（可选）仅在需要时添加环境变量——图中 `GEMINI_TASK_ACP_DELETE_ON_CLOSE` = `off` 仅作示例，不需要可不填。点击 **下一步**。
3. **标签**和 **实例 ID** 可以按自己的喜好随便填写，不必和截图里的 `Gemini Task ACP` / `acpRegistry_gemini_task_acp` 一模一样（例如写成 `Gemini` 或任意易辨认的名称都可以；实例 ID 会随标签自动生成，也可以按需微调）。点击 **添加实例** 保存并启用。

以下是与 `setup` 默认实例 ID 和标签等价的 `providerInstances` 条目（位于 `~/.t3/userdata/settings.json`）；如需手工编辑该文件，请先退出 T3 Code，以免修改被覆盖。`environment` 是数组，不是对象映射：

```json
{
  "providerInstances": {
    "gemini": {
      "driver": "acpRegistry",
      "displayName": "Gemini",
      "enabled": true,
      "config": {
        "agentId": "gemini-task-acp",
        "source": "local",
        "commandPath": "gemini-task-acp"
      },
      "environment": [
        { "name": "GEMINI_TASK_ACP_DELETE_ON_CLOSE", "sensitive": false, "value": "off" }
      ]
    }
  }
}
```

如果从桌面启动的 T3 Code 找不到该命令，请将 `commandPath` 设为 `which gemini-task-acp` 输出的绝对路径（例如 `"/opt/homebrew/bin/gemini-task-acp"`）。使用 `npx` 回退时，将 `commandPath` 设为 `"npx"`，并在 `config` 下添加 `"commandArgs": ["-y", "gemini-task-acp"]`。

</details>

### 3. 首次授权并验证

首次接入时，macOS 可能需要为 T3 启动器授予辅助功能权限，并授权钥匙串以读取本机加密的 Gemini 回复。完成授权后用 `gemini-task-acp doctor` 验证。下方展开可查看权限原理和弹窗未出现时的排查方法。

<details>
<summary>权限原理与详细排查</summary>

1. **辅助功能（AX）：** macOS 将辅助功能权限归因到**责任进程**，而不是 `gemini-task-acp` 本身。对于由 T3 Code 启动的 Provider，责任进程是 T3 启动器（`<baseDir>/runtime/launcher/t3`，通常为 `~/.t3/runtime/launcher/t3`）。在交互式终端中，`gemini-task-acp setup` 会在本次 setup 将启动/重启 Provider 时（或在 file 模式下为下一次 T3 启动）写入一次性的短期请求标记。该标记会写入 T3 启动的 Provider 实际使用的状态目录：优先取 Provider 的 T3 环境中的 `GEMINI_TASK_ACP_STATE_DIR`，否则使用 `<provider HOME>/.config/gemini-task-acp`（终端自身的 `GEMINI_TASK_ACP_STATE_DIR` 不会被 T3 继承，会被忽略并给出警告）。T3 启动的 `gemini-task-acp` 进程会校验预期启动器是否位于自己的祖先进程链中，用 `renameat` 将请求原子 claim 到唯一的按消费者命名的文件（校验后由消费者立即删除），并在 ACP 传输开始服务前**同步**调用 macOS 的弹窗 API；该 API 本身不会阻塞，因此在 `serve()` 之前完成可确保短命的 T3 探测进程不会丢失请求。它从不授予辅助功能权限、不轮询、也不修改 TCC。非交互/CI 运行不会写入标记，也不会弹窗。
   - 如果出现弹窗，请在 **系统设置 → 隐私与安全性 → 辅助功能** 中启用 **T3** 条目——而不是 `gemini-task-acp`、`Gemini` 或你的终端。若 setup 报告已请求弹窗但权限仍未授予，它会打印指引，并在交互式终端中通过 `open` 打开该设置面板（只打开面板，绝不点击或修改开关）。若 `open` 失败，请按上面的手动路径操作。
   - 如果没有出现弹窗，可能存在过期或不匹配的 **T3** / `t3` 辅助功能条目（例如来自之前 ad-hoc 签名的构建或官方 T3）。请退出 T3，打开 **系统设置 → 隐私与安全性 → 辅助功能**，用减号删除旧的 T3/`t3` 条目（这可能影响官方 T3 的既有授权），重新启动 T3，然后重新运行 `gemini-task-acp setup`，再启用新的 T3 条目。若没有 T3 条目，可用加号添加启动器路径，或等待下一次 T3 启动时投递的请求。
   - `setup` **从不**重置 TCC；如需清理旧记录，请按上述步骤在系统设置中手动移除。
   - `gemini-task-acp doctor` 在你的终端中运行，因此其 `accessibilityTrusted` 字段只反映终端/shell 进程的辅助功能范围，不代表 T3 的 Provider。请以 `setup` 的辅助功能指引判断 T3 启动器的授权状态。
   - `setup` 的输出包含只读的启动器签名摘要（identifier、team ID 或 `ad-hoc`、短 CDHash；绝不输出证书颁发机构名称）。ad-hoc 签名的自定义 T3 启动器在每次重新构建/更新后代码身份都会改变，可能导致授权失效。如需稳定授权，请使用固定的 Apple Development 身份和唯一稳定的 identifier 为外部自定义 T3 启动器签名；参见 [CONTRIBUTING.md](https://github.com/carleft/gemini-task-acp/blob/main/CONTRIBUTING.md#local-code-signing-reducing-keychain-prompts-on-rebuild)。本仓库自身的签名只影响钥匙串弹窗，不影响辅助功能。
2. **钥匙串：** 在交互式终端中，`gemini-task-acp setup` 会请求访问钥匙串条目 `Gemini Keys`（macOS 弹窗标题为 `Gemini Safe Storage`）。请使用登录密码或触控 ID 验证，并选择 **「始终允许」**。若授权被拒绝、失败或超时，请在交互式终端重新运行 `gemini-task-acp setup`。
3. **验证：**
   ```sh
   gemini-task-acp doctor
   ```
   确认 `doctor` 报告就绪（或 `doctor --json` 显示 `"ready": true`）。`doctor` 完全只读，不会写入配置、不会弹出钥匙串或辅助功能提示；其辅助功能一行仅针对终端/shell 进程，T3 的 Provider 使用 T3 启动器的授权。

</details>

### 4. 其他 ACP 客户端

Zed、Neovim 与 JetBrains 使用同一个 `gemini-task-acp` 命令。在 Zed 的 `settings.json` 中加入：

```json
{
  "agent_servers": {
    "gemini-task-acp": {
      "command": "gemini-task-acp"
    }
  }
}
```

非 T3 客户端会自动使用 `GenericClientAdapter`。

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
- 将 macOS **辅助功能（AX）**权限授予启动 `gemini-task-acp` 的**责任进程**（对于 T3 Code，即其启动器 `~/.t3/runtime/launcher/t3`），而非二进制本身。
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
