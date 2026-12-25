# gemini-task-acp 优化与演进路线图

> 整理日期：2026-12-25（基于 `main` @ `68cf8b0` / PR #34 合并后状态）
> 用途：沉淀当前已达成的产品与工程共识，避免后续开发偏航或遗忘待办。

---

## 0. 总体战略：先 A 后 B，克制功能膨胀

- **目标 A（当前阶段 — 封板收口）**：让 `gemini-task-acp` 成为一个**稳定、低维护、线上可快速排障、无明显上手卡点**的 `Gemini.app` ACP 桥接器。完成选定的稳定性与体验收口项后，**划定功能冻结线**，转入“只修 Bug + 跟进 `Gemini.app` 版本适配”的稳态维护模式。
- **目标 B（后续阶段 — 另起独立项目）**：把没有 Google 改版风险、吃更大生态红利的能力抽离成独立开源项目（如跨平台通用 `acp-inspector`、纯只读 `Gemini.app` 本地知识库导出工具），而不是继续把 `gemini-task-acp` 堆成巨无霸。

---

## 1. 总览清单

| 编号 | 状态 | 优先级 | 主题 | 核心价值 | 主要涉及位置 |
| --- | --- | --- | --- | --- | --- |
| R1 | ✅ 已完成 | — | 公开仓库瘦身与工程收口（PR #29） | 剥离 1.2 万行私有分析器、统一 T3 RPC、清理旧环境变量与过时配置文档 | `packaging/npm/bin/t3-rpc.js`、`Makefile`、`docs/configuration.md` |
| O1 | ✅ 已完成 | **P1** | 轮外错误持久化落盘（`bridge.log`，PR #30） | 补齐启动/Keychain/AX/锁/`session/new` 失败的日志盲区 | `Sources/GeminiTaskACPKit/Support/BridgeLogStore.swift`、`StderrLog.swift` |
| O2 | 🟡 主体完成 | **P1** | 一键脱敏诊断包（`bugreport` / `doctor --bundle`，PR #31） | 公开仓采集端与模板已完成；待补本机私有 `acp_inspector --bundle` | `Sources/GeminiTaskACPKit/CLI/BugreportCommand.swift`、`.github/ISSUE_TEMPLATE/bug_report.md` |
| O3 | ✅ 已完成 | **P1** | `Gemini.app` 版本漂移检测与结构指纹（PR #31 + PR #33） | 基线比对、`probe-db` 未知 proto field、AX 布尔指纹及运行期关键失败漂移提示已全部上线 | `Sources/GeminiTaskACPKit/Core/GeminiCompatibilityBaseline.swift`、`Core/GeminiRuntimeDriftHint.swift`、`ACP/TurnFailureAnnotator.swift` |
| U1 | ⏸️ 按需延期 | **P2** | 签名与 Keychain 重授权方案定型 | 自签证书因无 `TeamIdentifier` 无法绕过 Keychain `partition_id`，普通用户仅在升级版本时需重确认一次；暂不投入 $99/年开发者账号，保留 `release.yml` 按需启用 | `.github/workflows/release.yml`、`scripts/codesign-local.sh`、`README*.md` |
| U2 | ✅ 已完成 | **P2** | `setup t3` → 只读快速体检“一条龙”引导 | `setup-t3.js` 结束后自动调用只读 `doctor --json`（支持 `--no-check`，强制关闭 Keychain 交互）并输出 4–6 行就绪/修复指引 | `packaging/npm/bin/setup-t3.js`、`scripts/test_setup_t3.mjs` |
| U3 | ✅ 已完成 | **P2** | 非中/英系统语言的预期管理与 `AXIdentifier` 收敛 | `doctor` 自动检测 `Gemini.app` 生效界面语言并在非 EN/`zh-Hans` 时告警；高频菜单/侧栏/回复控件收敛到语言无关快捷键与 `AXIdentifier`；README 写清边界 | `Sources/GeminiTaskACPKit/Core/GeminiUILanguage.swift`、`Driver/GeminiUICatalog.swift`、`README*.md` |
| E1 | ✅ 已完成 | **P3** | `FocusGuard` 前台 PID 探测去子进程化（PR #33） | 优先通过 `AXUIElementCreateSystemWide()` 取前台 PID，失败回退 `lsappinfo`，减少每次焦点保护两次 `fork/exec` | `Sources/GeminiTaskACPKit/Driver/FocusGuard.swift` |
| E2 | ✅ 已完成 | **P3** | `scripts/test_acp_live.py`（6.7k 行）拆分/瘦身（PR #33） | 已按职责拆分为 `scripts/live_e2e/`（10 个无环模块），保留 `scripts/test_acp_live.py` 作为轻量 CLI 入口 | `scripts/test_acp_live.py`、`scripts/live_e2e/` |
| S1 | ⬜ 里程碑 | **P4** | 划定 `gemini-task-acp` 功能冻结线，启动目标 B | 防止脆弱基座吞噬长期精力，转向无保质期生态工具 | 新独立仓库 |

---

## 2. 已完成基线（PR #29–#31，截至 commit `9d66463`）

### PR #29（`bb5fcd5`）：公开仓库瘦身与工程收口

已合并到 `main`，净减约 11,870 行，公开仓库的“日志采集 vs 维护者分析”边界已正式切开：

- [x] **剥离维护者专用日志分析器**：`scripts/acp_inspector.py`（11,918 行）已校验 SHA-256 备份至本机私有目录并从公开仓库移除；`Makefile` 的 `trace-on` / `trace-off` / `trace-clear` 已改为轻量安全 shell（拒绝符号链接、收紧 `0700`/`0600` 权限）。
- [x] **统一 T3 WebSocket RPC 实现**：抽取 `packaging/npm/bin/t3-rpc.js` 供 `setup-t3.js` 与 `scripts/restart-gemini-task-acp.mjs` 共用；`make restart` 改为自动识别校验后的 `gemini-task-acp` 实例（优先 `gemini` → 旧 `acpRegistry_acp` → 唯一匹配），并补齐 3 组端到端 mock RPC 测试。
- [x] **清理历史环境变量前缀**：全仓移除已退役的 `GEMDEX_*` 与 `GEMINI_APP_RUN_*`（代码、测试、文档归零）。
- [x] **修正配置文档漂移**：同步更新 `docs/configuration.md` 中的模型发现机制（与 PR #28 一致），补充 `model-picker-cache.json`，并将 26 个环境变量分层为“常用（9 项）”与“高级折叠（17 项）”。

### PR #30（`3206ea8`）：O1 轮外元数据日志落盘与观测加固

- [x] **新增 `BridgeLogStore`（`bridge.log`）**：所有 `StderrLog` 轮外诊断按 256 KB 轮转（保留 128 KB）落盘至 `<stateDir>/bridge.log`（`0o700`/`0o600`、`O_NOFOLLOW`），支持 `GEMINI_TASK_ACP_BRIDGE_LOG` 配置或关闭；同步加固 `TurnLog` 并发/权限边界与 `SessionStore` 读取同步，并补齐单元测试。

### PR #31（`9d66463`）：O2 脱敏诊断包与 O3 版本漂移/结构指纹

- [x] **一键脱敏诊断包（`bugreport` / `doctor --bundle`）**：新增 `BugreportCommand` 与 `PathRedactor`，支持输出 `.zip` 或目录（打包 `doctor --json`、`bridge.log`、`last-turn.log` 及最近 N 轮 `turns/*.log`），强制排除 `traces/`、`sessions.json`、媒体、Keychain 与正文，并同步简化 `.github/ISSUE_TEMPLATE/bug_report.md`。
- [x] **版本基线与结构指纹**：新增 `GeminiCompatibilityBaseline`（已验证区间 `1.159.4.1815...1.159.5.1849`）、`CodeSignatureProbe`、`AXLockStatus`、`AXControlFingerprint` 布尔摘要以及 `probe-db` / 解密链路中的未知 protobuf field 编号上报，并补齐 `BugreportAndDriftTests`。

---

## 3. P1 — 线上运维与“抗 Google 改版”（公开仓主体已完成）

这一组直接决定**别人遇到问题扔给你日志后，你能不能 5 分钟定因**，以及 **Google 更新后你能不能 10 分钟修完适配**。公开仓库侧已于 PR #30 / #31 落地，仅保留少量收尾项。

### O1. 轮外错误持久化落盘（`bridge.log`）— ✅ 已完成（PR #30）

- **已落地**：`Sources/GeminiTaskACPKit/Support/BridgeLogStore.swift` + `StderrLog.swift` 接入固定上限轮转落盘（默认 256 KB 触发、保留 128 KB，`0o700`/`0o600`、`O_NOFOLLOW`，支持 `GEMINI_TASK_ACP_BRIDGE_LOG` 控制），严格仅写脱敏元数据，已通过 `BridgeLogTests` 与设计守卫。

### O2. 一键脱敏诊断包（`bugreport` / `doctor --bundle`）— 🟡 主体完成（PR #31）

- **已落地（公开仓库采集端）**：
  - [x] 新增 `gemini-task-acp bugreport` 与 `doctor --bundle`（`BugreportCommand.swift` + `PathRedactor.swift`），一键生成纯元数据脱敏 `.zip` 或目录（含 `doctor --json`、`bridge.log`、`last-turn.log` 与最近 N 轮 `turns/*.log`），终端明确打印包含/排除清单，强制排除 `traces/`、`last-trace.jsonl`、`sessions.json`、媒体、Keychain 与正文。
  - [x] 同步简化 `.github/ISSUE_TEMPLATE/bug_report.md`，引导用户直接运行 `gemini-task-acp bugreport` 并拖入 `.zip`。
- **剩余收尾（私有工具侧，不在公开仓）**：
  - [ ] 为你本机私有目录中的 `acp_inspector.py` 补一个 `--bundle <zip/dir>` 入口——自动禁用本机 `~/.t3/userdata/logs/provider` 关联（防串日志），同屏展示对方环境快照 + `bridge.log` + 多轮 `TurnLog` 时间线诊断。

### O3. `Gemini.app` 版本漂移检测与结构指纹 — ✅ 已完成（PR #31 + 运行期提示）

- **已落地**：
  - [x] 维护已验证兼容区间（`GeminiCompatibilityBaseline.swift`，当前 `1.159.4.1815...1.159.5.1849`），在 `doctor` 和 `bugreport` 中输出显式版本漂移 `WARN`（不阻断正常运行）。
  - [x] 在 `probe-db` / `doctor --check-decrypt` / 诊断包中附带脱敏结构指纹：未知 protobuf field 编号列表 + 关键 AX 控件存在性布尔摘要（`AXControlFingerprint`）。
  - [x] 在对话运行期的关键失败路径（AX 控件找不到 / 提交失败、DB/解密观察异常、回合超时、权限卡点击失败，排除 Keychain 拒绝/不可用、锁屏/未登录/无辅助功能权限、AX 进程锁错误等本地环境错误）自动附带中英文版本漂移提示、`errorData.geminiVersionDrift` 及元数据日志 `version_drift_hint`（`GeminiRuntimeDriftHint.swift` + `TurnFailureAnnotator.swift`）。

---

## 4. P2 — 首次上手与日常体验摩擦

这一组决定陌生开源用户的**留存率**（避免在 Keychain 弹窗和权限步骤直接卸载）。

### U1. 签名与 Keychain 重授权方案定型 — ⏸️ 按需延期

- **实测结论与取舍**：macOS Keychain 对 `Gemini Safe Storage` 校验 `partition_id` 时仅向 Apple 签发且带真实 `TeamIdentifier` 的证书分配 `teamid:<TEAMID>`；本地自签证书仍回退到 `cdhash`，而要求普通 npm 用户安装完整 Xcode 生成免费个人证书并每次升级后重签的门槛远高于“升级时点一次始终允许”。日常使用与重启均不重弹，因此暂不折腾方案 B，并在中英文 README 写清预期；后续若决定启用 Apple Developer ID，直接往 `.github/workflows/release.yml` 补 secrets 即可一步切到方案 A。

### U2. 打通 `setup t3` → 只读快速体检“一条龙”引导 — ✅ 已完成

- **已落地**：
  - [x] `packaging/npm/bin/setup-t3.js` 在 `file` 模式与 `rpc` 模式（关闭 WebSocket 并吊销临时 token 后）自动执行只读 `doctor --json`（8s 超时、强制 `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0`、绝不触碰 Keychain），将状态压缩为 4–6 行 `[ok]`/`[warn]`/`[!!]`/`[next]` 指引，支持 `--no-check` 与失败静默回退。
  - [x] `scripts/test_setup_t3.mjs` 补齐 27/27 端到端隔离单测并同步更新 `README.md` / `README.zh-CN.md`。

### U3. 非中/英系统语言的预期管理与 `AXIdentifier` 收敛 — ✅ 已完成

- **已落地**：
  - [x] 新增 `Sources/GeminiTaskACPKit/Core/GeminiUILanguage.swift`，按 `AXPreferredLanguage` → `com.google.GeminiMacOS` 专属 `AppleLanguages`（`CurrentHost` → `AnyHost`）→ 系统偏好结合 `Contents/Resources/*.lproj` 检测 `Gemini.app` 生效界面语言，在 `doctor` / `doctor --json` 中输出并在非 EN / `zh-Hans` 时给出 `WARN` 与 `defaults write com.google.GeminiMacOS AppleLanguages -array en` 命令。
  - [x] 高频控件收敛：`isSidebarCollapsed` 去除 `AXOutline` 的英文 `"Sidebar"` 描述依赖；新增 `axFindTopLevelMenuItem`（跳过 Apple 菜单与子菜单），为 `New Chat`（`⇧⌘O`）、`Next Model`（`⇧⌘]`）、`Toggle Sidebar`（`⌃⌘S`）补齐语言无关快捷键匹配；`isAssistantTurnRow` 优先按 `AXIdentifier` 匹配点赞/点踩控件。
  - [x] 更新 `docs/gemini-ui-catalog.md`、`README.md`、`README.zh-CN.md` 及 `EnvironmentReportVersionTests` / `GeminiUICatalogBilingualTests`。

---

## 5. P3 — 可选工程减债（按需顺手做，不阻塞封板）

> 这组不影响外部核心功能，属于“有空或正好改到该文件时顺手收掉”的工程卫生项。

### E1. `FocusGuard` 前台 PID 探测去子进程化 — ✅ 已完成

- **历史上下文（勿踩旧坑）**：commit `cde6b76` 刻意放弃了 `NSWorkspace.shared.frontmostApplication`，因为无 AppKit RunLoop 驱动的 headless CLI 进程读到的 `NSWorkspace` 缓存会过期。
- **已落地**：[FocusGuard.swift](file:///Users/carlzuo/Projects/AI/gemini-task-acp/Sources/GeminiTaskACPKit/Driver/FocusGuard.swift) 新增 `axFrontmostPID()` 与 `isRegularApplicationPID(_:)`（优先通过 `AXUIElementCreateSystemWide()` → `kAXFocusedApplicationAttribute` → `AXUIElementGetPid` 零子进程获取实时常规应用前台 PID，过滤 Spotlight/Raycast/菜单栏弹层等非 `.regular` 应用且不修改全局 AX 超时），失败或非 `.regular` 时自动回退至 `lsappinfoFrontPID()`，并补齐 `FocusGuardTests` 注入单测。

### E2. `scripts/test_acp_live.py`（6,753 行）模块化拆分 — ✅ 已完成

- **已落地**：将原 6,753 行单文件按职责拆分为零循环依赖、纯标准库的 `scripts/live_e2e/` 包（`context.py`、`markdown.py`、`trace.py`、`client.py`、`cases.py`、`runner.py`、`mock_server.py`、`self_test.py`、`cli.py`、`__init__.py`），保留 `scripts/test_acp_live.py`（34 行）作为可执行 CLI 入口与向后兼容门面，已通过全量 `symtable` 检查及 `--self-test` 6/6 用例验证。

### E3. 千行核心 Swift 文件“只拆不增”原则

- 当前超过 1,000 行的核心文件：`AcpServer.swift`（1,219 行）、`GeminiAXDriver+ToolCard.swift`（1,096 行）、`ChatMessageProto+MessageTree.swift`（1,010 行）。
- 原则：**不为了拆文件而专门做大重构**；仅在后续因 P1/P2 需求改动到对应模块时，顺手把新增逻辑抽成同层小类型，防止继续膨胀。

---

## 6. P4 — 战略边界与目标 B 孵化

### S1. 给 `gemini-task-acp` 划定“功能冻结线”

当 **P1（O1–O3）** 与你决定保留的 **P2（U1–U3）** 完成后：
- `gemini-task-acp` 正式进入 **稳态维护模式**：不再新增交互花活或客户端专属特性，只做 Bug 修复与 `Gemini.app` 升级适配。
- 将新增开发时间转移到**没有上游私有客户端断腿风险、受众大一个数量级**的目标 B 独立仓库。

### 目标 B 两条高潜力孵化方向

1. **方向 B1（主攻）：跨平台通用 `acp-inspector`（独立新仓）**
   - 定位：ACP 生态的 “Wireshark / MCP Inspector”，不绑定 `gemini-task-acp` 也不绑定 T3 日志。
   - 形态：零侵入 stdio 透明代理 `acp-inspector -- <任意 ACP Server 命令>` + 本地 Web UI。
   - 核心能力：JSON-RPC 双向帧抓包、Turn 瀑布时间线、流式 chunk 合并预览（Thinking / Text / Tool Call / Image）、Permission 握手状态机校验、一键脱敏录制 Mock Fixture 供回归测试。
   - 优势：跨平台、无关厂商，直接吃 T3 Code / Zed / JetBrains / Neovim 接入 ACP 标准的长期生态红利（现有私有 `acp_inspector.py` 可直接提供交互与诊断逻辑原型）。

2. **方向 B2（侧翼）：纯只读 `Gemini.app` 本地知识库导出工具（独立新仓）**
   - 定位：复用已验证成熟的 `Storage/` 只读解密 + Protobuf 解析引擎，做成极简 CLI。
   - 形态：一条命令将本地 `Gemini.app` 历史对话、思考链、生成图片、Canvas 文档无损增量导出为 Markdown / Obsidian Vault / JSON。
   - 优势：**零 Accessibility 权限、零焦点抢占、零剪贴板操作、不挑系统语言、纯只读安全**，潜在用户群远大于 ACP 极客，且社区反馈可反过来第一时间预警 `ChatInfo2.store` schema 变化，反哺目标 A。

---

## 7. 建议推进节奏

1. **已完成（PR #30–#33）**：公开仓的 **O1（`bridge.log`）+ O2（一键脱敏诊断包）+ O3（版本基线、结构指纹与运行期漂移提示）+ E1（FocusGuard AX 探测）+ E2（`live_e2e` 模块化拆分）** 已全部合入 `main`。
2. **已完成（PR #34 已合入 `main` @ `68cf8b0`）**：**U2（`setup t3` 只读体检引导）+ U3（非中英语言检测与语言无关 AX 收敛）** 已合入，**U1** 明确按需延期（保留 `release.yml` 能力）。
3. **下一步（正式封板 → 启动目标 B）**：择机发布 `v0.3.0`，`gemini-task-acp` 切入低维护状态，开新仓孵化通用 `acp-inspector` 或只读导出工具。
