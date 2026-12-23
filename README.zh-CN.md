<div align="center">

# gemini-task-acp

[English](README.md) | [简体中文](README.zh-CN.md)

**把本机已登录的 Gemini.app（Task 模式）接到任意 ACP 客户端。**

零依赖的 macOS ACP v1 stdio 服务器：只读解密 `ChatInfo2.store` 获取助手回复，通过辅助功能（AX）在已登录的 Gemini.app 上发送 prompt、停止与审批。

[![npm](https://img.shields.io/npm/v/gemini-task-acp?style=flat-square)](https://www.npmjs.com/package/gemini-task-acp)
[![CI](https://github.com/carleft/gemini-task-acp/actions/workflows/ci.yml/badge.svg)](https://github.com/carleft/gemini-task-acp/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![Swift 5](https://img.shields.io/badge/Swift-5-F05138?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![ACP v1](https://img.shields.io/badge/ACP-v1-0969da?style=flat-square)](https://agentclientprotocol.com)
[![Zero Deps](https://img.shields.io/badge/deps-zero-2ea44f?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![JSON-RPC 2.0](https://img.shields.io/badge/JSON--RPC-2.0-6e40c9?style=flat-square)](https://github.com/carleft/gemini-task-acp)

```sh
npm i -g gemini-task-acp
# 或
brew install carleft/tap/gemini-task-acp
```

[安装](#install) · [前置条件](#requirements) · [架构](#architecture) · [接入](#clients) · [命令](#commands) · [环境变量](#env) · [测试](#testing) · [排查](#troubleshooting)

</div>

> [!NOTE]
> **非官方项目声明：** `gemini-task-acp` 是独立开源项目，与 Google 没有任何关联、背书或赞助关系。Gemini 是 Google LLC 的商标，本项目的名称仅用于描述与本机已安装的 `Gemini.app` 的互操作性。MIT 许可证不授予任何商标权。本项目仅在本机驱动用户自己已安装并登录的 `Gemini.app`。

`gemini-task-acp` 是一个零第三方依赖的 macOS 原生 **ACP v1 (Agent Client Protocol)** stdio server。Zed、T3 Code、Neovim、JetBrains，或自己写的 CLI，都可以把它当作 ACP agent 拉起。

- **单个 Swift 二进制。** `swiftc` 直接链接系统框架 `Cocoa`、`ApplicationServices`、`Security`、`LocalAuthentication` 和 `libsqlite3`。
- **纯 DB 回复路径。** 助手正文与 thought 一律来自只读 `ChatInfo2.store` + 内存 AES-256-GCM 解密（仅解析 `key_id == 2` / USER_DATA）。Accessibility (AX) 只负责发 prompt、扫描停止/审批控制面并点击允许或停止，不读窗口正文。
- **隐私边界。** 只读 SQLite（`mode=ro`，`PRAGMA query_only = ON`）；读取 `Gemini Keys` blob 到内存后仅解析 `key_id == 2`（不提取/不使用 `key_id == 1` 凭据），内存缓冲使用 `memset_s` 清零；默认不把解密内容写入日志、`doctor --check-decrypt` 或 `probe-db`；无网络、MITM 或注入。注意该路径依赖 Gemini.app 私有本地存储格式，Gemini 更新后可能失效。
- **权限原样转发。** Gemini 弹出审批卡片时，`AcpSessionServer`（`TurnExecutor.swift`）向客户端发送 `session/request_permission`（`allow_once` / `reject_once`），由客户端决定允许或拒绝。
- **可替换的 `ClientAdapter`。** 默认 `GenericClientAdapter`。识别到 T3 Code 时改用 `T3CodeClientAdapter`，也可用环境变量显式指定。

协议走 stdin/stdout 的 JSON-RPC 2.0（每行一帧，带 `"jsonrpc": "2.0"`）。日志写 stderr 和 turn log，不占用 stdout。本进程不负责拉起 Gemini，也不实现 ACP `authenticate`：`authMethods` 为空，登录状态沿用 Gemini.app。

<a id="requirements"></a>
## 前置条件

> [!IMPORTANT]
> 需要 macOS 14 (Sonoma) 或更新、已登录且正在运行的 `/Applications/Gemini.app`，以及宿主应用的辅助功能权限。先跑 `gemini-task-acp doctor`，确认报告里的「就绪」为「是」。

- **各安装方式的前置条件：** npm / npx / pnpm 需要 Node.js 18+；Homebrew 除 macOS 14+ 外无额外依赖；从源码构建需要 Xcode Command Line Tools（`swiftc`），`make test` 另需 Python 3 与 Node.js 18+（仅本地 T3 的 `make restart` 需要 Node.js 22+）。
- 发布二进制的 deployment target 是 14.0。
- Gemini.app 的 bundle id 是 `com.google.GeminiMacOS`。Launch Services 能按 bundle id 找到时优先用那一份。
- 运行本二进制的宿主（终端、Zed、T3 Code、Node）已获得辅助功能权限：系统设置 → 隐私与安全性 → 辅助功能。勾选的是启动本进程的那个应用。
- 所有工作区默认放行，无需先在 Gemini 里关联文件夹。首轮 prompt 会注入 `[Working Directory: <cwd>]`；需要访问目录时由 Gemini 弹出原生权限卡片，经 ACP `session/request_permission` 交给客户端授权。`GEMINI_TASK_ACP_SCRATCH_DIRS` 与 T3 的 scratch 目录仅用于跳过首轮工作目录前缀，见下文。
- 文本输出里的「就绪」为「是」，或 `--json` 里的 `ready` / `ok` 为 `true`，才表示辅助功能、Gemini、主窗口、锁屏、显示器、`ChatInfo2.store` 都通过，且 `geminiSignedIn != false`（`null` 表示未探测到登录状态，不阻塞 `ready`）。默认 `doctor` 未就绪时退出码仍是 0，以报告字段为准；`--check-decrypt` 失败时退出码为 `1`；`--json` 编码失败或未知参数时分别为 `1` / `2`。

<a id="install"></a>
## 安装与升级

### npm

需要 Node.js 18+。npm 包**自包含** macOS universal（`arm64` + `x64`）原生二进制（`vendor/gemini-task-acp`），**没有 `postinstall` 钩子或额外网络下载**，支持 `npm`、`npx` 和 `pnpm` 直接使用。命令本身是轻量 Node 包装，拉起包内 `vendor/gemini-task-acp` 并原样继承 stdio，ACP 帧仍在 stdin/stdout：

```sh
npm i -g gemini-task-acp
gemini-task-acp --version
gemini-task-acp doctor --json

npx -y gemini-task-acp --version   # 不全局安装，一次性检查
npm update -g gemini-task-acp
```

`npx` 首次运行会下载包（npm 提示走 stderr，stdout 仍保持 ACP JSON-RPC）。直接跑 `npx gemini-task-acp` 会启动 stdio 服务，在终端里看起来像卡住——用 `--version` 或 `doctor` 做冒烟检查。

npm 包声明 `"os": ["darwin"]` 与 `"cpu": ["arm64", "x64"]`，非 macOS 平台安装会被包管理器拒绝；若绕过限制，包装脚本在非 darwin 上会以退出码 `1` 退出。设置环境变量 `GEMINI_TASK_ACP_BIN` 可覆盖包内二进制路径，指向本地自编二进制。

### Homebrew

```sh
brew install carleft/tap/gemini-task-acp
gemini-task-acp --version
brew upgrade gemini-task-acp
```

Homebrew formula 从公开的 GitHub Release 下载 `gemini-task-acp-v<version>-darwin-universal.tar.gz`，要求 macOS 14 (Sonoma) 或更新。tap 位于 `carleft/homebrew-tap`，由发布工作流在稳定版发布时更新；如果 tap 暂时还不可达，请先用 npm 或从源码构建。

### 从源码

仓库没有 SwiftPM 依赖，`Makefile` 用 `swiftc` 编译：

```sh
git clone https://github.com/carleft/gemini-task-acp.git
cd gemini-task-acp
make
make test
```

`make` 生成 `.build/gemini-task-acp`（按当前宿主机 macOS 目标编译，适合本机开发使用；若需构建固定 `-target *-apple-macosx14.0` 的 universal 发布归档，请参见 [CONTRIBUTING.md](CONTRIBUTING.md#release-maintenance) 中的 `scripts/build-release.sh`）。设置 `GEMINI_TASK_ACP_CODESIGN_IDENTITY` 或 `make CODESIGN_IDENTITY=…` 时，`make` 会在编译后调用 `scripts/codesign-local.sh` 用本地 Code Signing 证书签名，减少 Keychain ACL 反复弹窗（见 [Keychain 与本地重编译](#keychain-codesign)）。`make test` 先完成本地签名并编译测试二进制，再依次运行 `scripts/check_architecture_dag.py` 分层依赖检查、`scripts/check_design_guards.py` 设计红线检查、Swift 单元测试和 `scripts/test_acp_mock.py` mock ACP 协议对拍。`make restart` 编译后通过 `scripts/restart-gemini-task-acp.mjs` 重启 T3 的 `acpRegistry_acp` provider 并确认 ACP probe 成功（重启脚本需要 Node.js 22+）。`make clean` 删除 `.build/`。把 `.build/gemini-task-acp` 放到 `PATH` 后即可给客户端使用。

### 首次运行

1. **辅助功能权限（授权给宿主应用）：** 打开「系统设置 → 隐私与安全性 → 辅助功能」，勾选**启动 `gemini-task-acp` 的宿主应用**，而不是 `gemini-task-acp` 二进制本身。例如：在 **T3 Code** 里接入时勾选 `T3 Code`；在 **终端 / iTerm2** 里手动运行 `doctor` 或调试时勾选对应的终端应用；在 **Zed** 里接入时勾选 `Zed`。
2. **Keychain 授权：** 首次读取 `Gemini Safe Storage`（`Gemini Keys`）时 macOS 会弹出 Keychain 授权框，选择 **「始终允许」**，同一版本后续不再重复打断。
3. **验证环境：**
   ```sh
   gemini-task-acp doctor
   gemini-task-acp doctor --check-decrypt
   ```
   确认 `doctor` 报告里的「就绪」为「是」，且 `--check-decrypt` 返回退出码 `0`。

<details>
<summary><strong>本地 <code>.tgz</code> 内测（维护者）</strong></summary>

无需公开发布即可打包并安装自包含的 npm 测试包（内置 universal 原生二进制，默认 ad-hoc 签名以贴近外部用户环境）：

```sh
make npm-pack                              # 默认生成 dist/gemini-task-acp-0.0.0-dev.1.tgz
npm i -g ./dist/gemini-task-acp-0.0.0-dev.1.tgz
```

可通过 `NPM_VERSION=<semver>` 指定测试版本号（不修改源码里的 `Product.version`）。

</details>

发布维护（签名、公证、npm、Homebrew tap）见 [CONTRIBUTING.md](CONTRIBUTING.md#release-maintenance)。

<a id="architecture"></a>
## 架构

```mermaid
flowchart LR
    client["ACP client"] -->|"session/prompt"| exec["TurnExecutor"]
    exec --> eng["TurnEngine"]
    exec --> pres["TurnPresenter"]
    storeLayer["Store / Decode"] -->|"WAL wake + decrypt"| eng
    storeLayer -->|"mode=ro"| chatStore["ChatInfo2.store"]
    storeLayer -->|"key_id=2"| kc["Keychain Gemini Keys"]
    ax["AX control plane"] -->|"prompt / stop / approval"| app["Gemini.app"]
    exec --> ax
    eng -->|"thought / answer deltas"| pres
    pres -->|"session/update"| client
    ax -->|"tool card"| perm["request_permission"]
    perm --> client
```

### 分层与回合管线

`Sources/GeminiTaskACPKit/` 按单向依赖分 8 层：`Support → Core → Storage → Driver → Media → Adapters → ACP → CLI`。`scripts/check_architecture_dag.py` 以精确白名单在 `make test` 中强制校验，新增文件必须先确定所属层。每一轮 `session/prompt` 由 `ACP/TurnExecutor` 编排：`Storage` 只读解密最新助手行 → `ACP/TurnEngine`（配合 `Core/StreamingDiffEngine`）完成客户端无关的思考去重、DB settle 与按行缓冲流式输出（零 reflow）→ `Adapters/*TurnPresenter` 映射为 `session/update` → AX 控制面负责发 prompt、停止与授权。

**解密边界：** `SQLITE_OPEN_READONLY` + `?mode=ro`，`PRAGMA query_only = ON`；Keychain `Gemini Safe Storage` / `Gemini Keys` 整块读入内存，仅解析 **`key_id == 2`（USER_DATA）**、不使用 `key_id == 1`（credentials），用后以 `memset_s` 清零。该路径依赖 Gemini.app 私有本地格式，Gemini 更新后可能失效。稳定窗口由 `GEMINI_TASK_ACP_DB_SETTLE`（默认 2s）与 `GEMINI_TASK_ACP_DB_COMPLETE_SETTLE`（默认 0.15s）控制。

完整的层职责、回合状态机与设计取舍见 [`docs/architecture.md`](docs/architecture.md) 与 [`docs/decisions.md`](docs/decisions.md)。

### 五层日志与 TurnTrace

元数据 turn 日志（`last-turn.log` / `turns/`）按固定前缀分层，**不含解密正文**：

| 前缀 | 典型事件 |
| --- | --- |
| `[db]` | `baseline`、`db_change` |
| `[engine]` | `begin`、`phase_change`、`diff_decision`、`confirm_read`、`reconcile_pending`、`end` |
| `[presenter]` | `presenter_emit`、`presenter_drop` |
| `[acp]` | `send_prompt`、`acp_send`、`permission_req`、`permission_res` |
| `[ax]` | `observe`、`click` |

可选内容追踪（`GEMINI_TASK_ACP_TRACE_CONTENT=1` 或 `<logDir>/trace-content.enabled`）写入 `last-trace.jsonl` / `traces/*.jsonl`。除 `turn_begin`、`observation_change`、`diff_decision`、`acp_send` 外，新版 schema 增加 **`engine_event`**（阶段/失败/权限）与 **`presenter_decision`**（emit/drop 及 reason）。

`AcpSessionServer` 在 `initialize` 之后处理 `session/new`、`session/prompt`、`session/resume`、`session/list`、`session/set_title`、`session/set_config_option`、`session/close`、模型切换和 `session/cancel`；`session/set_mode` 忽略并原样回显。`session/load` 关闭（`loadSession: false`），已有会话用 `session/resume`。会话记录写入 `SessionStore` 的 `sessions.json`，通过 `sessions.lock` 的 POSIX `flock` 串行化并在锁内合并写回。`session/close` 默认仅释放 driver 并标记待删（`GEMINI_TASK_ACP_DELETE_ON_CLOSE=off`，零 AX、零焦点抢占），由用户显式运行 `gemini-task-acp gc-chats --apply` 统一清理；`delegated` / `all` 可显式开启自动删除（会短暂抢焦点）。同一时刻只有一个 turn 占用 Gemini 前台窗口。完整生命周期与 `gc-chats` 规则见 [`docs/architecture.md`](docs/architecture.md)。

审批卡片的中英文文案录在 [`docs/gemini-ui-catalog.md`](docs/gemini-ui-catalog.md)，运行时匹配在 `GeminiUICatalog`。

<a id="clients"></a>
## 接入指南

客户端把本程序当作 ACP agent 拉起，stdio 即协议。无参数和 `acp` 子命令都会启动服务。

### 通用 ACP / Zed

Zed、Neovim、JetBrains 以及其他报了明确非 T3 名字的客户端使用 `GenericClientAdapter`。这个 adapter 不打开 `~/.t3`，不把 T3 的 XML 当成 prompt 信封（不解析/剥离 `<user_request>`）。即使进程继承了 `T3CODE_HOME` 或 `T3CODE_THREAD_ID`，已经报出名字的非 T3 客户端仍停在 generic。

通用配置项放在各客户端的 ACP agent 定义里：Zed 在 `settings.json` 的 `agent_servers` 下，Neovim 在所用 ACP 插件的 agent server 定义中，JetBrains 在 ACP agent 配置里。最小配置：

```json
{
  "command": "gemini-task-acp"
}
```

Zed 示例（`settings.json`）：

```json
{
  "agent_servers": {
    "gemini-task-acp": {
      "command": "gemini-task-acp"
    }
  }
}
```

Neovim 与 JetBrains 在各自的 ACP agent 定义里使用同样的 `command` / `args` 字段，具体键名以所用插件文档为准。T3 Code 是主要测试客户端；如果其他客户端表现不同，欢迎提 issue。

未全局安装时：

```json
{
  "command": "npx",
  "args": ["-y", "gemini-task-acp"]
}
```

所有工作区默认放行：不再要求 cwd 落在 Gemini 已关联的父目录下，也不会自动点击文件夹菜单。generic 会话首轮会在 prompt 前注入 `[Working Directory: <cwd>]`；需要访问目录时由 Gemini 弹出原生权限卡片，并通过 ACP `session/request_permission` 交给客户端授权。

唯一例外是 cwd 等于或位于 `GEMINI_TASK_ACP_SCRATCH_DIRS`（冒号分隔）中的某一项：这类 scratch 会话首轮不注入 `[Working Directory: ...]`。

### T3 Code

客户端名或标题匹配 `t3 code` / `t3code` / `t3-code` / `t3_code`，或单独的 `t3` 时，自动使用 `T3CodeClientAdapter`。`chat3`、`git3` 不算。未具名客户端若带有 `T3CODE_THREAD_ID` 或 `T3CODE_HOME`，同样走 T3 adapter。强制指定：

```sh
GEMINI_TASK_ACP_CLIENT_ADAPTER=t3 gemini-task-acp
```

`generic` 与 `t3` 之外的值会被忽略。

T3 adapter 在 generic 行为之外自动加上：

- **scratch 即 folderless。** `<T3CODE_HOME>/scratch` 及其子目录（默认 `~/.t3/scratch`）首轮不注入 `[Working Directory: ...]`；`~/.t3` 下的其他路径仍是正式工作区，首轮会注入工作目录前缀。
- **`<user_request>` 摘要。** 本地会话标题取该标签内的正文，而不是整段编排提示。
- **T3 提示词精细裁剪。** 默认（`GEMINI_TASK_ACP_T3_PROMPT_MODE=compact`）仅对顶层 T3 信封执行裁剪：保留 `<t3_code_instructions>` 中的 `## T3 Code interaction mode: ...` 段落、完整保留 `<user_request>` 正文、仅保留 `<runtime_info>` 中的绝对路径多媒体/文件链接渲染规则，并剥离不可用工具说明与 `<pull_request_linking>`。设为 `raw` 可原样透传。

<a id="commands"></a>
## 命令

`--help` / `-h` 可出现在参数中的任意位置。`--mock` 会先被剥掉，再分发其余参数。

| 调用 | 作用 |
| --- | --- |
| `gemini-task-acp` | 启动 ACP v1 stdio 服务 |
| `gemini-task-acp acp` | 同上 |
| `--mock` | 与上面两种启动方式组合。不碰 Gemini，供协议测试 |
| `gemini-task-acp doctor [--json] [--check-decrypt]` | 检查辅助功能、Gemini.app、登录、锁屏、显示器休眠、账号、`ChatInfo2.store`、已授权目录、当前模型与 `sessions.json` 只读清理统计（可回收空壳、DB 已消失仅需清记录、DB 仍存在的已关闭/过期待清理子任务对话数；只读 DB 不可读时降级并明确标注未校验）。默认不访问 Keychain。`--check-decrypt` 会读取密钥并试解密最新助手行，**只输出元数据**（字符数、`comp=` 等，无正文）。`--json` 同字段；`--check-decrypt` 失败时退出码 `1` |
| `gemini-task-acp probe-db [flags]` | 只读采样 `ChatInfo2.store` 最新助手行的解密元数据时间线（`pk`、`chars`、`comp=`、`thChars=` 等），**不输出正文** |
| `gemini-task-acp gc-chats [--apply] [--delegated-only\|--all] [--older-than <seconds>] [--json]` | 清理 `sessions.json` 中的过期空壳记录与孤儿 Gemini 对话。默认 dry-run 只预览不修改；默认 `--delegated-only` 仅清理空壳与显式标记的子任务对话，跳过主对话与升级前未标记的历史记录；带 `closedAt` 的已关闭待删记录不受 `--older-than` 限制，`--all` 可一并清理主对话与未标记历史记录。`--apply` 执行清理；`--help` / `-h` 打印帮助并退出 `0`。建议无活跃任务时执行 `--apply` |
| `gemini-task-acp --version` / `-v` | 打印 `gemini-task-acp <version>` |
| `gemini-task-acp --help` / `-h` | 打印用法 |

`probe-db` 与 `gc-chats` 退出码：`0` 成功，`1` 执行/读库/删除失败，`2` 参数错误。未知子命令退出 `2`。

<details>
<summary><strong>probe-db flags</strong></summary>

| Flag | 作用 |
| --- | --- |
| `--json` | 机器可读报告（含 `keystore` 与 `samples`） |
| `--watch` | 按间隔重复采样。未给 `--samples` 时采 8 次 |
| `--samples N` | 采样次数，1–60。非 watch 时默认 1 |
| `--interval-ms N` | 采样间隔，默认 250，允许 50–5000 |
| `--chat <uuid>` | 指定 `ZCHATUUID`；省略时用当前活跃会话 |
| `--no-interaction` | 禁止交互式 Keychain 弹窗（等同运行时 `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0`） |

</details>

<a id="env"></a>
## 环境变量

空字符串视为未设置。

<details>
<summary><strong>完整环境变量表</strong></summary>

| 变量 | 默认 | 作用 |
| --- | --- | --- |
| `GEMINI_TASK_ACP_CLIENT_ADAPTER` | 按客户端自动选择 | `generic` 或 `t3`。其他值忽略 |
| `GEMINI_TASK_ACP_T3_PROMPT_MODE` | `compact` | T3 客户端 prompt 裁剪模式：`compact`（默认，精细裁剪 T3 信封中的不可用工具与冗余自述，保留交互模式、用户正文与路径渲染规则）或 `raw`（原样透传）。未知值回退为 `compact` |
| `GEMINI_TASK_ACP_SCRATCH_DIRS` | 空 | 冒号分隔的目录。cwd 等于或位于其中时，generic adapter 把该会话视为 scratch，首轮不注入 `[Working Directory: ...]` |
| `GEMINI_TASK_ACP_MODELS` | 空（动态发现） | 逗号分隔的模型列表，显式覆盖动态模型列表（未设置时不再内置写死模型名，改由当前观测模型 + DB 最近助手模型 + Gemini plist `seenNewModelBadgeIDs` 动态汇总）。当前可切换模型排在第一位；模型列表不通过点击 UI 探测 |
| `GEMINI_TASK_ACP_DB_SETTLE` | `2.0` | DB 内容稳定多久后 flush（秒）。非法或非正数回到 2 |
| `GEMINI_TASK_ACP_DB_COMPLETE_SETTLE` | `0.15` | proto 报告 complete/stopped 后的 settle（秒）。非法或非正数回到 0.15 |
| `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION` | 开 | `0` / `false` / `no` 禁止交互式 Keychain 授权（headless / CI 探针用） |
| `GEMINI_TASK_ACP_TURN_TIMEOUT` | 不限 | 整轮超时秒数。未设置、非数字或 ≤ 0 表示不封顶 |
| `GEMINI_TASK_ACP_ERROR_GRACE` | `15` | 观察错误持续这么多秒后结束本轮。`0` 表示第一次错误采样就失败。负数或非法值回到 15 秒 |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE` | `off` | `session/close` 自动删除策略：`off`（默认，仅释放并将非空子任务对话标记待删，交由 `gc-chats --apply` 清理，零焦点抢占）；`delegated` / `all` 为 opt-in 自动删除（分别仅删子任务或所有有 `chatUUID` 的对话，会触发 Gemini 删除确认弹窗短暂抢焦点）。未知值告警并回退为 `off` |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT` | `12` | `session/close` 删除对话与 DB 消失确认超时秒数，范围 `1...30`（默认 `12`） |
| `GEMINI_TASK_ACP_GC_MIN_AGE` | `3600` | `gc-chats` 与 `doctor` 判定记录过期的默认最小年龄秒数（非负，默认 `3600`；带 `closedAt` 的已关闭待删记录不受此限制） |
| `GEMINI_TASK_ACP_STATE_DIR` | `~/.config/gemini-task-acp` | `sessions.json` 所在目录 |
| `GEMINI_TASK_ACP_LOG_DIR` | `~/.config/gemini-task-acp` | turn 日志目录：写入 `last-turn.log` 与 `turns/` 下按时间戳归档的每轮日志，保留最近 30 份。仅元数据，不写 prompt 正文 |
| `GEMINI_TASK_ACP_LOG` | `（见 LOG_DIR）/last-turn.log` | 覆盖 `last-turn.log` 路径；未设 `LOG_DIR` 时从其父目录推导日志目录。每轮开始时截断 `last-turn.log`，单文件最多 200 行。不写 stdout |
| `GEMINI_TASK_ACP_TRACE_CONTENT` | 关 | `1` / `true` / `on` 开启 `TurnTrace` 内容 JSONL；也可放置 `<LOG_DIR>/trace-content.enabled` |
| `GEMINI_TASK_ACP_TRACE_DIR` | `<LOG_DIR>/traces` | 覆盖 trace 归档目录 |
| `GEMINI_TASK_ACP_CODESIGN_IDENTITY` | 空 | 本地 `make` 完成后用于 `scripts/codesign-local.sh` 的签名身份名。与 `CODESIGN_IDENTITY` 等价，`GEMINI_TASK_ACP_*` 优先 |
| `CODESIGN_IDENTITY` | 空 | `Makefile` 接受的同上变量（未设置 `GEMINI_TASK_ACP_CODESIGN_IDENTITY` 时的回退） |
| `GEMINI_TASK_ACP_CHAT_STORE` | `~/Library/Caches/com.google.GeminiMacOS/Gemini/<alias>/ChatInfo2.store` | 直接指定只读的 `ChatInfo2.store` |
| `GEMINI_TASK_ACP_USER_ALIAS` | 优先读 `account_config`，否则缓存目录里含 `ChatInfo2.store` 的 `user1`（其次排序最前的目录），都没有时回退 `user1` | Gemini 账号别名 |
| `GEMINI_TASK_ACP_ACCOUNT_CONFIG` | `~/Library/Application Support/com.google.GeminiMacOS/account_config` | 账号配置路径。活跃别名是其中的 protobuf field 4 |
| `GEMINI_TASK_ACP_PLIST` | `~/Library/Preferences/com.google.GeminiMacOS.plist` | 已关联文件夹 bookmark 所在 plist |

T3 客户端还会读这两个变量（使用 `T3CODE_` 前缀）：

| 变量 | 作用 |
| --- | --- |
| `T3CODE_HOME` | T3 数据根。scratch 在其下的 `scratch/`。未设置时用 `~/.t3` |
| `T3CODE_THREAD_ID` | 当前线程 id。未具名客户端可用它识别 T3 adapter；`params` / `_meta` / `mcpServers` 里的 `threadId` 同样用于识别 |

</details>

<a id="testing"></a>
## 测试

### `make test`（CI 安全）

`make test` 先完成本地签名并编译 `.build/gemini-task-acp-tests`，再依次运行：`scripts/check_architecture_dag.py` 分层依赖检查 → `scripts/check_design_guards.py` 设计红线检查 → Swift 单元测试 → `scripts/test_acp_mock.py` mock ACP 协议对拍。检查与测试**不访问 Keychain、不启动 Gemini.app**，适合 CI 与日常回归。

### Live E2E：`scripts/test_acp_live.py`

需要本机已构建的 `.build/gemini-task-acp`、运行中的 Gemini.app 与 Keychain 授权。串行跑 **T1–T6** 六个用例：

| 用例 | 名称 |
| --- | --- |
| T1 | 短回复 + 快速 settle |
| T2 | 富 Markdown 流式 |
| T3 | 多轮 follow-up |
| T4 | thought 流式 |
| T5 | 权限审批 |
| T6 | 取消并恢复 |

每次运行在 `/tmp/gemini-acp-e2e/<时间戳>-<runId>/` 归档 `run.log`、`rpc-trace.jsonl`、`stderr.log`、`summary.json`、`replay-trace.json` 与 `turn-logs/`。离线自检（内置 mock server、不碰 Gemini）：

```sh
python3 scripts/test_acp_live.py --self-test
```

<a id="keychain-codesign"></a>
<a id="troubleshooting"></a>
## 排查

> [!TIP]
> 先看上一轮日志 `~/.config/gemini-task-acp/last-turn.log`（或 `GEMINI_TASK_ACP_LOG` / `GEMINI_TASK_ACP_LOG_DIR` 下的 `turns/` 归档），再跑 `gemini-task-acp doctor --json`。日志只记元数据（`rawPromptLen`、`promptLen`、`promptMode`、`replySource`、`dbSettle`、`diff_decision` 等，**无解密正文**）。其中 `rawPromptLen` 是客户端原始 prompt 的字符数，`promptLen` 是 `preparePrompt` 之后、且不含 `[Working Directory: ...]` 前缀的长度，`promptMode` 记录当轮所用 adapter 的裁剪模式（`compact` / `raw` / `passthrough`）。`stderr` 会输出启动信息与 `session/set_mode`；ACP 客户端的 `stdout` 始终保持纯 JSON-RPC。

```sh
gemini-task-acp doctor --json
gemini-task-acp doctor --check-decrypt
```

JSON 字段包括 `ok`、`ready`、`accessibilityTrusted`、`geminiInstalled`、`geminiRunning`、`mainWindow`、`geminiSignedIn`、`screenLocked`、`displayAsleep`、`alias`、`aliasSource`、`storePath`、`storeReadable`、`storeError`、`connectedFolders`、`model`、`replySourceMode`（恒为 `db`）、`notes`，以及可选的 `decryptCheck`。`ready` 要求辅助功能、Gemini、主窗口、锁屏、显示器、`ChatInfo2.store` 都通过，且 `geminiSignedIn != false`。

### Keychain 与本地重编译

首次解密需 macOS 弹出 **Keychain** 访问 `Gemini Safe Storage`（`Gemini Keys`）。建议在对话框选 **「始终允许」**，避免每个 turn 都打断。

二进制路径或签名在变时会重新触发 ACL——常见场景包括 Homebrew Cellar 升级、`npx` / `pnpm` 换新 vendor、或仅 ad-hoc 签名的 `make` 重编译（每次 `cdhash` 不同）。

macOS Keychain 会同时检查 **Designated Requirement** 和 **Partition ID**。自签证书只能稳定 DR，`TeamIdentifier=not set` 时 Partition ID 仍会退回每次变化的 `cdhash`；Xcode 提供的 **Apple Development** 证书（免费 Apple ID 也可以）带有稳定 `teamid:`，才能真正避免每次重编译都弹窗：

```sh
security find-identity -v -p codesigning   # 找到 "Apple Development: ..." 身份名
export GEMINI_TASK_ACP_CODESIGN_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)"
make
# 或: make CODESIGN_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)"

scripts/codesign-local.sh --check         # 查看签名与 DR
```

`make`、`make test` 和 `make restart` 都会在运行前检查签名；只要 `CODESIGN_IDENTITY` / `GEMINI_TASK_ACP_CODESIGN_IDENTITY` 非空，就会自动补签为指定身份。未设置时退回 ad-hoc 并打印警告，此时每次重编译仍会重新触发 Keychain 授权。首次用新身份运行时点一次「始终允许」即可。

ACP 回合在等待用户授权 Keychain 时，会通过 `session/update` 的 `agent_message_chunk` 发出一条「正在等待你授予 Keychain 访问权限」提示；授权或拒绝后会追加对应结果，避免看起来像卡死。

无交互环境（探针 / CI）可设 `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` 或 `probe-db --no-interaction`；此时需已用「始终允许」授过权。

### Gatekeeper 与未公证构建

建议通过 **npm** 或 **Homebrew** 安装，而不是用浏览器手动下载未公证的归档（浏览器下载的文件会带 `com.apple.quarantine` 隔离属性）。

在未使用 Apple Developer ID 签名与公证的情况下，发布包里的二进制采用 ad-hoc 签名：每个新版本的二进制哈希（`cdhash`）不同，因此升级到新版本后 Keychain 会重新弹一次访问授权；在同一版本上点击一次 **「始终允许」** 后，该版本后续不再弹窗。

如果手动从浏览器下载了发布归档，首次运行前先清除隔离属性：`xattr -d com.apple.quarantine gemini-task-acp`。

### 辅助功能授权与升级

> [!NOTE]
> macOS 的 TCC 辅助功能权限绑定的是**启动 `gemini-task-acp` 的宿主应用**（例如 T3 Code、终端、Zed），而不是 `gemini-task-acp` 二进制本身。升级 `gemini-task-acp`（如 `npm update`、`brew upgrade` 或重新编译）**不会**让宿主应用的辅助功能权限失效；升级影响的是上文提到的 **Keychain ACL**。只有在宿主应用自身重装/更新签名，或更换了另一个宿主启动时，才需要在「系统设置 → 隐私与安全性 → 辅助功能」里重新确认对应宿主应用的勾选状态。

<details>
<summary><strong>锁屏、休眠、未登录</strong></summary>

`doctor` 会报告锁屏和显示器休眠。锁屏时 WindowServer 不把主窗口交给辅助功能；显示器休眠时主窗口暂时不可读。Gemini 停在登录窗口时，报告写「未登录」：先在 Gemini.app 里登录。本程序不会替你打开 Gemini。

</details>

## 隐私与数据处理

- 无遥测、无网络请求、无注入。服务器只读访问 `ChatInfo2.store`（`mode=ro`，`PRAGMA query_only = ON`），只解析 `Gemini Keys` Keychain 条目中的 `key_id == 2`（USER_DATA），并用 `memset_s` 清零内存缓冲。
- 本地状态只有 `~/.config/gemini-task-acp/sessions.json` 和只含元数据的 turn log（`last-turn.log`、`turns/`）；默认不把解密正文写入日志。
- 显式开启的内容追踪（`GEMINI_TASK_ACP_TRACE_CONTENT=1` 或 `trace-content.enabled`）会把解密正文写入 `last-trace.jsonl` / `traces/*.jsonl`；仅用于本地调试，切勿分享这些文件。
- prompt 通过本机 Gemini.app 发送到 Google 的 Gemini 服务，使用你自己的账号并受其条款约束；本项目不代理、不存储这些内容。
- 会读取 `~/Library/Preferences/com.google.GeminiMacOS.plist` 与 `account_config` 中的别名和已连接目录元数据。

## 已知限制

- 仅支持 macOS 14+（不支持 Linux / Windows）；需要已安装、运行中且已登录的 `/Applications/Gemini.app`，本进程不会拉起 Gemini。
- 同一时间只能有一个前台回合；锁屏或显示器休眠会阻塞辅助功能；`session/close` 默认 `off`（需手动执行 `gemini-task-acp gc-chats --apply` 清理）。
- 依赖 Gemini.app 的私有本地存储格式和界面文案，Gemini 更新后可能失效。
- 未实现 ACP `authenticate`；`session/load` 已禁用（请用 `session/resume`）。
- 若未配置 Apple Developer ID 签名与公证密钥，发布二进制为 ad-hoc 签名：每次升级都会重新触发 Keychain 授权，建议优先用 npm 或 Homebrew 安装，避免浏览器下载触发隔离提示。

## 参与贡献

欢迎贡献。请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md)、[AGENTS.md](AGENTS.md) 和[文档索引](docs/README.md)。

## 安全

漏洞请按 [SECURITY.md](SECURITY.md) 通过 GitHub Security Advisories 私下报告。不要在公开 issue 中粘贴聊天内容、prompt、解密回复或未脱敏日志。

## 卸载

```sh
npm uninstall -g gemini-task-acp    # 或：brew uninstall gemini-task-acp
rm -rf ~/.config/gemini-task-acp    # 会话记录与本地 turn log
```

## 许可证

本项目采用 [MIT License](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)，`Copyright (c) 2026 Carl Zuo`。
