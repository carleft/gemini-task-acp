<div align="center">

# gemini-task-acp

**把本机已登录的 Gemini.app（Task 模式）接到任意 ACP 客户端。**

Zero-dependency macOS ACP v1 stdio server: hybrid read-only `ChatInfo2.store` decryption plus Accessibility control for the signed-in Gemini.app.

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![Swift 5](https://img.shields.io/badge/Swift-5-F05138?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![ACP v1](https://img.shields.io/badge/ACP-v1-0969da?style=flat-square)](https://agentclientprotocol.com)
[![Zero Deps](https://img.shields.io/badge/deps-zero-2ea44f?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![JSON-RPC 2.0](https://img.shields.io/badge/JSON--RPC-2.0-6e40c9?style=flat-square)](https://github.com/carleft/gemini-task-acp)

```sh
git clone https://github.com/carleft/gemini-task-acp.git
cd gemini-task-acp && make
```

[安装](#install) · [前置条件](#requirements) · [架构](#architecture) · [接入](#clients) · [命令](#commands) · [环境变量](#env) · [测试](#testing) · [排查](#troubleshooting)

</div>

`gemini-task-acp` 是一个零第三方依赖的 macOS 原生 **ACP v1 (Agent Client Protocol)** stdio server。Zed、T3 Code、Neovim、JetBrains，或自己写的 CLI，都可以把它当作 ACP agent 拉起。

- **单个 Swift 二进制。** `swiftc` 直接链接系统框架 `Cocoa`、`ApplicationServices`、`Security`、`LocalAuthentication` 和 `libsqlite3`。
- **混合回复读取。** 默认优先只读 `ChatInfo2.store` + 内存 AES-256-GCM 解密（`key_id == 2` / USER_DATA only）拿 Markdown 与 thought；Accessibility (AX) 负责发 prompt、审批/停止控制面，并在 DB 不可用时回退读正文。T3 状态库同样只读打开。
- **隐私边界。** 只读 SQLite（`mode=ro`，`PRAGMA query_only = ON`）；不读 OAuth/refresh token（`key_id == 1`）；不解密内容写入日志、`doctor --check-decrypt` 或 `probe-db`；无网络、MITM 或注入。
- **权限原样转发。** Gemini 弹出审批卡片时，`AcpSessionServer`（`TurnExecutor.swift`）向客户端发送 `session/request_permission`（`allow_once` / `reject_once`），由客户端决定允许或拒绝。
- **可替换的 `ClientAdapter`。** 默认 `GenericClientAdapter`。识别到 T3 Code 时改用 `T3CodeClientAdapter`，也可用环境变量显式指定。

协议走 stdin/stdout 的 JSON-RPC 2.0（每行一帧，带 `"jsonrpc": "2.0"`）。日志写 stderr 和 turn log，不占用 stdout。本进程不负责拉起 Gemini，也不实现 ACP `authenticate`：`authMethods` 为空，登录状态沿用 Gemini.app。

<a id="requirements"></a>
## 前置条件

> [!IMPORTANT]
> 需要 macOS 14 (Sonoma) 或更新、已登录且正在运行的 `/Applications/Gemini.app`，以及宿主应用的辅助功能权限。先跑 `gemini-task-acp doctor`，确认报告里的「就绪」为「是」。

- 发布二进制的 deployment target 是 14.0。
- Gemini.app 的 bundle id 是 `com.google.GeminiMacOS`。Launch Services 能按 bundle id 找到时优先用那一份。
- 运行本二进制的宿主（终端、Zed、T3 Code、Node）已获得辅助功能权限：系统设置 → 隐私与安全性 → 辅助功能。勾选的是启动本进程的那个应用。
- 工作目录已在 Gemini 里关联：Gemini 设置 → 任务 → 关联的文件夹。这些 bookmark 读自 `~/Library/Preferences/com.google.GeminiMacOS.plist`。没有关联目录时，把 `GEMINI_TASK_ACP_ALLOW_FOLDERLESS=1` 打开，允许 cwd 不在已授权父目录下的会话；T3 的 scratch 目录另有规则，见下文。
- 文本输出里的「就绪」为「是」，或 `--json` 里的 `ready` / `ok` 为 `true`，才表示辅助功能、Gemini、主窗口、锁屏、显示器、`ChatInfo2.store` 都通过，且 `geminiSignedIn != false`（`null` 表示未探测到登录状态，不阻塞 `ready`）。默认 `doctor` 未就绪时退出码仍是 0，以报告字段为准；`--check-decrypt` 失败时退出码为 `1`；`--json` 编码失败或未知参数时分别为 `1` / `2`。

<a id="install"></a>
## 安装与升级

当前可用的安装路径是从源码构建。npm 与 Homebrew 的包装已经写在仓库里，会从 GitHub Releases 取 `gemini-task-acp-v<version>-darwin-universal.tar.gz`；在出现第一份 Release 之前，请用源码产物。

### 从源码

仓库没有 SwiftPM 依赖，`Makefile` 用 `swiftc` 编译：

```sh
git clone https://github.com/carleft/gemini-task-acp.git
cd gemini-task-acp
make
make test
```

`make` 生成 `.build/gemini-task-acp`（按当前宿主机 macOS 目标编译，适合本机开发使用；若需构建固定 `-target *-apple-macosx14.0` 的 universal 发布归档，请使用下文的 `scripts/build-release.sh`）。设置 `GEMINI_TASK_ACP_CODESIGN_IDENTITY` 或 `make CODESIGN_IDENTITY=…` 时，`make` 会在编译后调用 `scripts/codesign-local.sh` 用本地 Code Signing 证书签名，减少 Keychain ACL 反复弹窗（见 [Keychain 与本地重编译](#keychain-codesign)）。`make test` 再编测试二进制并跑 `scripts/test_acp_mock.py`。`make clean` 删除 `.build/`。把 `.build/gemini-task-acp` 放到 `PATH` 后即可给客户端使用。

### npm

需要 Node.js 18+。`postinstall` 下载上述 tarball，优先用包内 `geminiTaskAcp.sha256` 做 SHA256 校验（`timingSafeEqual`）；包里没有 digest 时再拉取同名 `.sha256`。校验失败则安装失败。命令本身是 Node 包装，再拉起 `vendor/gemini-task-acp`，stdio 原样继承，ACP 帧仍在 stdin/stdout。

```sh
npm i -g gemini-task-acp
npx gemini-task-acp
npm update -g gemini-task-acp
```

npm 包的 `package.json` 声明 `"os": ["darwin"]`，在非 macOS 上安装会被 npm 拒绝；若绕过该限制，包装脚本在非 darwin 运行时会以退出码 `1` 退出。postinstall 在非 darwin 平台也会跳过下载。

<details>
<summary><strong>npm 包装与安装期变量</strong></summary>

| 变量 | 作用 |
| --- | --- |
| `GEMINI_TASK_ACP_BIN` | 指向本地原生二进制，跳过 `vendor/` 里的那一份 |
| `GEMINI_TASK_ACP_SKIP_DOWNLOAD` | 设为 `1` 时 postinstall 不下载 |
| `GEMINI_TASK_ACP_RELEASE_BASE_URL` | 覆盖 GitHub release 目录（不含文件名）。明文 `http` 只接受显式 loopback |

</details>

### Homebrew

```sh
brew install carleft/tap/gemini-task-acp
brew upgrade gemini-task-acp
```

`carleft/tap` 仅在维护者配置了 `HOMEBREW_TAP_REPO` 时可用。tap 未配置时，可直接用 GitHub Release 附件里的 `gemini-task-acp.rb` formula 安装。

Formula 要求 macOS Sonoma 或更新。装好后按 caveats 给辅助功能授权，再跑 `gemini-task-acp doctor`。

<details>
<summary><strong>发布维护（签名、公证、npm、Homebrew tap）</strong></summary>

维护者发版不手改 `Product.version`。`scripts/build-release.sh` 把源码复制到临时目录后改写版本再编译，不改 `Sources/`，也不写 `.build/`：

```sh
scripts/build-release.sh --version <semver> [--arch arm64|x86_64|universal] \
  [--out-dir dist] [--sign-identity <id>] [--keychain <path>] [--dry-run]
```

默认 `--arch universal`、`--out-dir dist`。`GEMINI_TASK_ACP_MACOS_TARGET` 覆盖 deployment target（默认 `14.0`）。产物是 `dist/gemini-task-acp-v<version>-darwin-<arch>.tar.gz` 和同名 `.sha256`。

`scripts/render-packaging.py --version <semver> --sha256 <digest> --out <dir>` 渲染 npm 包和 Homebrew formula。GitHub Actions（[`.github/workflows/release.yml`](.github/workflows/release.yml)）在 `v*` tag 或手动 `workflow_dispatch` 时跑测试、调用上述脚本、发布 GitHub Release。签名、公证、npm、Homebrew tap 都是可选 secret；缺了仍会发布未签名的 Release，并跳过对应步骤：

- 签名：`APPLE_DEVELOPER_ID_CERT_P12`、`APPLE_DEVELOPER_ID_CERT_PASSWORD`，可选 `APPLE_SIGNING_IDENTITY`
- 公证：`APPLE_NOTARY_KEY` + `APPLE_NOTARY_KEY_ID` + `APPLE_NOTARY_ISSUER_ID`，或 `APPLE_NOTARY_APPLE_ID` + `APPLE_NOTARY_PASSWORD` + `APPLE_NOTARY_TEAM_ID`
- npm：`NPM_TOKEN`。正式版用 `latest`，SemVer prerelease 用 dist-tag `next`
- Homebrew：`HOMEBREW_TAP_TOKEN` 与 `HOMEBREW_TAP_REPO`。只有稳定版会推 formula；渲染后的 `gemini-task-acp.rb` 总会作为 Release 附件上传

</details>

<a id="architecture"></a>
## 架构

```mermaid
flowchart LR
    client["ACP client"] -->|"session/prompt"| server["ACP stdio server"]
    server --> dbpath["DB decrypt path"]
    server --> ax["AX control plane"]
    dbpath -->|"mode=ro"| store["ChatInfo2.store"]
    dbpath -->|"USER_DATA key_id=2"| kc["Keychain Gemini Keys"]
    ax -->|"prompt / click"| app["Gemini.app"]
    dbpath -->|"Markdown + thoughts"| server
    ax -->|"fallback text"| server
    ax -->|"stop / approval"| app
    ax -->|"tool card"| perm["request_permission"]
    perm --> client
```

### 回复怎么读

`GEMINI_TASK_ACP_REPLY_SOURCE` 控制主路径（默认 `auto`：能解密就走 DB，否则 AX）：

| 模式 | 行为 |
| --- | --- |
| `auto` | 优先只读 DB 解密；Keychain/解密失败时回退 AX 读窗口正文 |
| `db` | 强制 DB；失败则 turn 报错 |
| `ax` | 纯 AX，与早期版本相同 |

**DB 路径：** 以 `SQLITE_OPEN_READONLY` + `?mode=ro` 打开 `ChatInfo2.store`，并执行 `PRAGMA query_only = ON`。从 Keychain 服务 `Gemini Safe Storage` / 账户 `Gemini Keys` 读取 keystore blob，解析后**只加载 `key_id == 2`（USER_DATA）** 的 AES-256-GCM 密钥；**从不使用 `key_id == 1`（credentials）**。在内存中解密最新助手行的 protobuf 载荷，得到原始 Markdown、thought 字符统计，以及 proto 完成信号（例如 `comp=complete`）。DB 侧周期性 flush（约 0.7–2s），由 `GEMINI_TASK_ACP_DB_SETTLE`（默认 2s）控制；检测到 complete/stopped 时用 `GEMINI_TASK_ACP_DB_COMPLETE_SETTLE`（默认 0.15s）快速收尾。

**AX 路径：** 发送用户 prompt、扫描停止按钮 / Copy response / 审批与等待状态、点击允许或停止，并在 DB 不可用时承担正文读取。权限卡片仍经 `session/request_permission` 转给客户端。

**流式稳定：** `AcpSessionServer` 对合并后的助手正文使用 **24 字符 streaming tail holdback**（`turn` log 里记为 `tailHoldback=24`），暂缓末尾输出以避免 Gemini 流式改写 Markdown 尾部（列表、未闭合围栏等）造成 reflow；遇到暂停、审批、完成或 stop 消失等信号时立即 flush holdback。

`AcpSessionServer` 在 `initialize` 之后处理 `session/new`、`session/prompt`、`session/resume`、`session/list`、`session/set_title`、`session/set_config_option`、`session/close`、模型切换和 `session/cancel`；`session/set_mode` 忽略并原样回显。`session/load` 关闭（`loadSession: false`），已有会话用 `session/resume`。会话表写在 `SessionStore` 的 `sessions.json`。同一时刻只有一个 turn 占用 Gemini 的前台窗口。

侧栏标题由 `TitleCoordinator` 决定。T3 adapter 会只读监听线程标题；其他客户端用 prompt 摘要加前缀（`[Zed] `、`[JetBrains] `、`[Nvim] `、`[ACP] `，或客户端短名）。审批卡片的中英文文案录在 [`docs/gemini-ui-catalog.md`](docs/gemini-ui-catalog.md)，运行时匹配在 `GeminiUICatalog`。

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

未全局安装时：

```json
{
  "command": "npx",
  "args": ["-y", "gemini-task-acp"]
}
```

需要 folderless 会话或自定义侧栏前缀时，加上 `env`：

```json
{
  "command": "gemini-task-acp",
  "env": {
    "GEMINI_TASK_ACP_ALLOW_FOLDERLESS": "1",
    "GEMINI_TASK_ACP_TITLE_PREFIX": "[Gemini] "
  }
}
```

侧栏前缀按 `clientInfo` 选择：Zed 为 `[Zed] `，JetBrains / IntelliJ 为 `[JetBrains] `，Neovim / nvim 为 `[Nvim] `，其他实名客户端用其短名，未具名客户端用 `[ACP] `。`GEMINI_TASK_ACP_TITLE_PREFIX` 可以改掉或关掉。

没有关联文件夹时，generic 会话默认要求 cwd 落在某个已授权父目录下。下面两种情况可以不点文件夹菜单：

- `GEMINI_TASK_ACP_ALLOW_FOLDERLESS` 为 `1`、`true`、`yes` 或 `on`，且 cwd 没有任何已授权祖先
- cwd 等于或位于 `GEMINI_TASK_ACP_SCRATCH_DIRS`（冒号分隔）中的某一项

### T3 Code

客户端名或标题匹配 `t3 code` / `t3code` / `t3-code` / `t3_code`，或单独的 `t3` 时，自动使用 `T3CodeClientAdapter`。`chat3`、`git3` 不算。未具名客户端若带有 `T3CODE_THREAD_ID`、`T3CODE_HOME` 或 `GEMINI_TASK_ACP_T3_STATE_DB`，同样走 T3 adapter。强制指定：

```sh
GEMINI_TASK_ACP_CLIENT_ADAPTER=t3 gemini-task-acp
```

`generic` 与 `t3` 之外的值会被忽略。

T3 adapter 在 generic 行为之外自动加上：

- **只读标题同步。** 监听 `~/.t3/userdata/statev2.sqlite`（`T3CODE_HOME` 改根目录，`GEMINI_TASK_ACP_T3_STATE_DB` 改文件）。只读该会话捕获到的 thread id，不写 `~/.t3`。
- **scratch 即 folderless。** `<T3CODE_HOME>/scratch` 及其子目录（默认 `~/.t3/scratch`）不要求关联文件夹。`~/.t3` 下的其他路径仍是正式工作区，需要授权。
- **`<user_request>` 摘要。** 侧栏回退标题取该标签内的正文，而不是整段编排提示。同时识别 `<t3_code_instructions>` 等 T3 信封，避免把系统提示当成用户标题。默认前缀是 `[T3] `。

<a id="commands"></a>
## 命令

`--help` / `-h` 可出现在参数中的任意位置。`--mock` 会先被剥掉，再分发其余参数。

| 调用 | 作用 |
| --- | --- |
| `gemini-task-acp` | 启动 ACP v1 stdio 服务 |
| `gemini-task-acp acp` | 同上 |
| `--mock` | 与上面两种启动方式组合。不碰 Gemini，供协议测试 |
| `gemini-task-acp doctor [--json] [--check-decrypt]` | 检查辅助功能、Gemini.app、登录、锁屏、显示器休眠、账号、`ChatInfo2.store`、已授权目录、当前模型与 `replySourceMode`。默认不访问 Keychain。`--check-decrypt` 会读取密钥并试解密最新助手行，**只输出元数据**（字符数、`comp=` 等，无正文）。`--json` 同字段；`--check-decrypt` 失败时退出码 `1` |
| `gemini-task-acp probe-db [flags]` | 只读采样 `ChatInfo2.store` 最新助手行的解密元数据时间线（`pk`、`chars`、`comp=`、`thChars=` 等），**不输出正文**。默认不读 AX |
| `gemini-task-acp probe-ax [flags]` | 读取当前窗口里最新一条助手正文，并把侧栏 `AXIdentifier` 与 `ChatInfo2.store` 的 `ZCHATUUID`、`ZROBINCONVERSATIONID` 对照。默认只读：不新建会话、不点「文件夹」、不抬升窗口 |
| `gemini-task-acp --version` / `-v` | 打印 `gemini-task-acp <version>` |
| `gemini-task-acp --help` / `-h` | 打印用法 |

`probe-db` 退出码：`0` 采样成功，`1` Keychain/解密/数据库失败，`2` 参数错误。

`probe-ax` 退出码：`0` 读到了窗口，`2` 参数错误，`10` 没有辅助功能权限，`11` Gemini 没开或没有主窗口。未知子命令同样退出 `2`。

<details>
<summary><strong>probe-db flags</strong></summary>

| Flag | 作用 |
| --- | --- |
| `--json` | 机器可读报告（含 `keystore` 与 `samples`） |
| `--watch` | 按间隔重复采样。未给 `--samples` 时采 8 次 |
| `--samples N` | 采样次数，1–60。非 watch 时默认 1 |
| `--interval-ms N` | 采样间隔，默认 250，允许 50–5000 |
| `--chat <uuid>` | 指定 `ZCHATUUID`；省略时用当前活跃会话 |
| `--with-ax` | 采样时附带 AX 的 stop / Copy response 可见性（较慢） |
| `--no-interaction` | 禁止交互式 Keychain 弹窗（等同运行时 `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0`） |

</details>

<details>
<summary><strong>probe-ax flags</strong></summary>

| Flag | 作用 |
| --- | --- |
| `--json` | 机器可读报告 |
| `--full` | 输出更完整的正文 |
| `--outline` | 附带 AX 树大纲（只对第一帧） |
| `--copy` | 对最新一条执行 Copy response，读完后恢复原剪贴板 |
| `--copy-rich` | 对当前窗口里代码最多的那一条 Copy response，用来核对围栏和缩进 |
| `--watch` | 按间隔重复采样，观察流式前缀差分。未给 `--samples` 时采 8 次 |
| `--samples N` | 采样次数，1–60。非 watch 时只采 1 次 |
| `--interval-ms N` | 采样间隔，默认 250，允许 50–5000 |

</details>

<a id="env"></a>
## 环境变量

除 `GEMINI_TASK_ACP_TITLE_PREFIX` 外，空字符串视为未设置（`GEMINI_TASK_ACP_TITLE_PREFIX` 设为空或纯空白时显式关闭侧栏重命名）。下表里写了旧名的，`GEMINI_TASK_ACP_*` 优先，旧名仅作回退。

<details>
<summary><strong>完整环境变量表</strong></summary>

| 变量 | 默认 | 作用 |
| --- | --- | --- |
| `GEMINI_TASK_ACP_CLIENT_ADAPTER` | 按客户端自动选择 | `generic` 或 `t3`。其他值忽略 |
| `GEMINI_TASK_ACP_ALLOW_FOLDERLESS` | 关 | `1` / `true` / `yes` / `on` 时，generic adapter 允许没有已授权祖先的 cwd |
| `GEMINI_TASK_ACP_SCRATCH_DIRS` | 空 | 冒号分隔的目录。cwd 等于或位于其中时，generic adapter 把该会话视为 folderless |
| `GEMINI_TASK_ACP_TITLE_PREFIX` | 按客户端自动加前缀 | 非空则原样用作前缀（包括没有尾部空格）。设为空或纯空白则关闭侧栏重命名 |
| `GEMINI_TASK_ACP_PREWARM` | 开 | 空闲时预热空白任务。`0` / `false` / `off` / `no` 关闭 |
| `GEMINI_TASK_ACP_MODELS` | 探针结果，否则 `Neon,Hydrogen` | 逗号分隔的模型列表，同时替换探针结果和内置列表。当前模型仍排在第一位 |
| `GEMINI_TASK_ACP_REPLY_SOURCE` | `auto` | 助手正文来源：`auto` / `db` / `ax`（大小写不敏感）。旧名 `GEMDEX_REPLY_SOURCE` |
| `GEMINI_TASK_ACP_DB_SETTLE` | `2.0` | DB 内容稳定多久后 flush（秒）。非法或非正数回到 2。旧名 `GEMDEX_DB_SETTLE` |
| `GEMINI_TASK_ACP_DB_COMPLETE_SETTLE` | `0.15` | proto 报告 complete/stopped 后的 settle（秒）。非法或非正数回到 0.15 |
| `GEMINI_TASK_ACP_DB_THOUGHTS` | 开 | `0` / `false` / `no` / `off` 关闭 DB thought 流；其他值保持开启 |
| `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION` | 开 | `0` / `false` / `no` 禁止交互式 Keychain 授权（headless / CI 探针用） |
| `GEMINI_TASK_ACP_TURN_TIMEOUT` | 不限 | 整轮超时秒数。未设置、非数字或 ≤ 0 表示不封顶。旧名 `GEMDEX_TURN_TIMEOUT` |
| `GEMINI_TASK_ACP_ERROR_GRACE` | `15` | 观察错误持续这么多秒后结束本轮。`0` 表示第一次错误采样就失败。负数或非法值回到 15 秒。旧名 `GEMDEX_ERROR_GRACE` |
| `GEMINI_TASK_ACP_STATE_DIR` | `~/.config/gemini-task-acp` | `sessions.json` 所在目录。旧名 `GEMDEX_STATE_DIR` |
| `GEMINI_TASK_ACP_LOG_DIR` | `~/.config/gemini-task-acp` | turn 日志目录：写入 `last-turn.log` 与 `turns/` 下按时间戳归档的每轮日志，保留最近 30 份。仅元数据，不写 prompt 正文 |
| `GEMINI_TASK_ACP_LOG` | `（见 LOG_DIR）/last-turn.log` | 覆盖 `last-turn.log` 路径；未设 `LOG_DIR` 时从其父目录推导日志目录。每轮开始时截断 `last-turn.log`，单文件最多 200 行。不写 stdout |
| `GEMINI_TASK_ACP_CODESIGN_IDENTITY` | 空 | 本地 `make` 完成后用于 `scripts/codesign-local.sh` 的签名身份名。与 `CODESIGN_IDENTITY` 等价，`GEMINI_TASK_ACP_*` 优先 |
| `CODESIGN_IDENTITY` | 空 | `Makefile` 接受的同上变量（未设置 `GEMINI_TASK_ACP_CODESIGN_IDENTITY` 时的回退） |
| `GEMINI_TASK_ACP_CHAT_STORE` | `~/Library/Caches/com.google.GeminiMacOS/Gemini/<alias>/ChatInfo2.store` | 直接指定只读的 `ChatInfo2.store`。旧名 `GEMDEX_CHAT_STORE` |
| `GEMINI_TASK_ACP_USER_ALIAS` | 优先读 `account_config`，否则缓存目录里含 `ChatInfo2.store` 的 `user1`（其次排序最前的目录），都没有时回退 `user1` | Gemini 账号别名。旧名 `GEMDEX_USER_ALIAS`、`GEMINI_APP_RUN_USER_ALIAS` |
| `GEMINI_TASK_ACP_ACCOUNT_CONFIG` | `~/Library/Application Support/com.google.GeminiMacOS/account_config` | 账号配置路径。活跃别名是其中的 protobuf field 4。旧名 `GEMDEX_ACCOUNT_CONFIG` |
| `GEMINI_TASK_ACP_PLIST` | `~/Library/Preferences/com.google.GeminiMacOS.plist` | 已关联文件夹 bookmark 所在 plist。旧名 `GEMDEX_PLIST`、`GEMINI_APP_RUN_PLIST` |
| `GEMINI_TASK_ACP_T3_STATE_DB` | `$T3CODE_HOME/userdata/statev2.sqlite`，否则 `~/.t3/userdata/statev2.sqlite` | T3 adapter 只读的线程标题库 |

T3 客户端还会读这两个变量（使用 `T3CODE_` 前缀）：

| 变量 | 作用 |
| --- | --- |
| `T3CODE_HOME` | T3 数据根。scratch 在其下的 `scratch/`，状态库在 `userdata/statev2.sqlite`。未设置时用 `~/.t3` |
| `T3CODE_THREAD_ID` | 当前线程 id。在 `session/new` 时捕获；`params` / `_meta` / `mcpServers` 里显式的 `threadId` 在 `session/new` 与 `session/resume` 都会捕获，只补空缺、不覆盖已有值，也不会改写历史非 T3 会话 |

</details>

<a id="testing"></a>
## 测试

### `make test`（CI 安全）

`make test` 编译 `.build/gemini-task-acp-tests`，跑 Swift 单元测试，再执行 `scripts/test_acp_mock.py` 做 mock ACP 协议对拍。**不访问 Keychain、不启动 Gemini.app**，适合 CI 与日常回归。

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
> 先看上一轮日志 `~/.config/gemini-task-acp/last-turn.log`（或 `GEMINI_TASK_ACP_LOG` / `GEMINI_TASK_ACP_LOG_DIR` 下的 `turns/` 归档），再跑 `gemini-task-acp doctor --json`。日志只记元数据（`promptLen`、`replySource`、`dbSettle`、`diff_event` 等，**无解密正文**）。`stderr` 会输出启动信息、`session/set_mode`、节流的 `observe` 采样和重命名诊断；ACP 客户端的 `stdout` 始终保持纯 JSON-RPC。

```sh
gemini-task-acp doctor --json
gemini-task-acp doctor --check-decrypt
```

JSON 字段包括 `ok`、`ready`、`accessibilityTrusted`、`geminiInstalled`、`geminiRunning`、`mainWindow`、`geminiSignedIn`、`screenLocked`、`displayAsleep`、`alias`、`aliasSource`、`storePath`、`storeReadable`、`storeError`、`connectedFolders`、`model`、`replySourceMode`、`notes`，以及可选的 `decryptCheck`。`ready` 要求辅助功能、Gemini、主窗口、锁屏、显示器、`ChatInfo2.store` 都通过，且 `geminiSignedIn != false`。

### Keychain 与本地重编译

首次解密需 macOS 弹出 **Keychain** 访问 `Gemini Safe Storage`（`Gemini Keys`）。建议在对话框选 **「始终允许」**，避免每个 turn 都打断。

二进制路径或签名在变时会重新触发 ACL——常见场景包括 Homebrew Cellar 升级、`npx` / `pnpm` 换新 vendor、或未签名的 ad-hoc `make` 重编译（每次 `cdhash` 不同）。

本地开发可固定签名身份，让 Designated Requirement 指向证书主体而不是 `cdhash`：

```sh
scripts/codesign-local.sh --setup-guide   # 一次性创建自签 Code Signing 证书
export GEMINI_TASK_ACP_CODESIGN_IDENTITY=gemini-task-acp-local
make
# 或: make CODESIGN_IDENTITY=gemini-task-acp-local

scripts/codesign-local.sh --check         # 查看签名与 DR
```

无交互环境（探针 / CI）可设 `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` 或 `probe-db --no-interaction`；此时需已用「始终允许」授过权。

### Gatekeeper 与隔离属性

`com.apple.quarantine` 主要影响从浏览器手动下载的归档（或未经公证的 Release）；npm 通过 Node `https.get` 下载的二进制通常不带该属性，可用 `xattr` 确认。若原生文件带有隔离属性，去掉它：

```sh
xattr -dr com.apple.quarantine /path/to/gemini-task-acp
```

Homebrew 与 `make` 的产物就是这个原生文件。npm 的 `gemini-task-acp` 命令是 Node 包装，隔离属性在包装包里的 `vendor/gemini-task-acp` 上。已签名并公证的 Release 通常不需要这一步。

### 辅助功能在升级后失效

> [!WARNING]
> 辅助功能授权跟二进制的签名绑定。覆盖安装、`npm update` 或换一份未签名构建之后，系统设置里可能要重新勾选宿主应用：系统设置 → 隐私与安全性 → 辅助功能。勾的是启动本进程的那个应用（终端、Zed、T3 Code 或 Node）。

<details>
<summary><strong>锁屏、休眠、未登录</strong></summary>

`doctor` 会报告锁屏和显示器休眠。锁屏时 WindowServer 不把主窗口交给辅助功能；显示器休眠时主窗口暂时不可读。Gemini 停在登录窗口时，报告写「未登录」：先在 Gemini.app 里登录。本程序不会替你打开 Gemini。

</details>
