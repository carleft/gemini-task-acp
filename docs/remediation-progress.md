# gemini-task-acp 整改进度

**当前状态：P0.1–P0.8（PR #62，`35e5b75`）、P1.1–P1.4 及总审 B1–B9（PR #63，`440a338`）、P2.1–P2.3（PR #64，`3f1a335`）、P3.1/P3.2 离线取证与优化（PR #65，`8f7e4b8`）均已合入 `main`；已完成 `main @ 8f7e4b8` 英文 UI 实机 T1–T6 回归（run `9ba4a9`：T1–T4/T6 PASS，T5 因未弹出授权卡记 `未测`）。** 下方历史交接仅反映当时状态。

## 接手说明

> 请按本文实施当前批次。先核实问题，补回归测试，再做最小修改并验证。更新本文，汇报结果和剩余风险，完成本批后等我确认再继续。

1. 先读 [AGENTS.md](../AGENTS.md) 和[项目文档索引](README.md)，按项目契约查阅必读文档。检查当前分支、提交和未提交改动，保留他人的工作。
2. 阅读路线图的 [L9 总体判断](review-roadmap.md#总体判断)、[分批实施顺序](review-roadmap.md#分批实施顺序)和[防止再次膨胀](review-roadmap.md#防止再次膨胀)。首次接手时核对 L1–L7 已确认的边界，再按批次查 L8 的反例和验证缺口。路线图保留评审时的证据，实施进度只在本文更新。
3. 对照当前源码区分已复现缺陷、待验证风险和设计建议。若问题已修复或证据不成立，记录验证依据。若需改变已确认的边界、产品行为或兼容性，先说明取舍并取得确认，按契约更新 [decisions.md](decisions.md)。
4. 一次只处理一个可独立验证、可回退的工作项。优先消除重复判断，分开做功能修复和大范围重构。共享实现须能减少判断点或降低验证成本。保留必要的安全检查、兼容路径和时序测试。
5. 覆盖正常、异常和证据不足的路径，按项目契约同步文档并验证。实机验收跟随对应批次，涉及真实会话、授权或删除时先确认操作范围。未经授权不提交、不推送、不创建 PR、不发布。

## 批次清单

编号按 L9 各阶段的条目顺序排列。验收以路线图中的具体条件为准。需要拆分时，在对应批次下记录剩余工作。

| 批次 | 工作项 | 评审依据 | 状态 |
| --- | --- | --- | --- |
| P0.1 | 测试隔离与注册 | L8.8 | 已完成（Pro 补审通过：0 P0 / 0 P1） |
| P0.2 | 文件归属与隐私 | L8.2、L8.5–7 | 已完成（Pro 复审通过：0 P0 / 0 P1 / 0 P2） |
| P0.3 | 聊天与账号归属 | L8.3 | 已完成（Pro 复审通过：0 P0 / 0 P1 / 2 P2） |
| P0.4 | 授权与二次弹窗 | L8.4–5 | 已完成（Pro 复审通过：0 P0 / 0 P1 / 0 P2） |
| P0.5 | 删除与恢复竞争 | L8.3–5、L8.7 | 已完成（Pro 定向终验通过） |
| P0.6 | 发送、取消与停止 | L8.4–5 | 已完成（Pro 第四轮复核通过） |
| P0.7 | 附件与剪贴板 | L8.4–6 | 已完成（Pro 第五轮复核通过：0 P0 / 0 P1 / 3 P2） |
| P0.8 | 失败与部分结果 | L8.2–5 | 已完成（Pro 终验通过：0 P0 / 0 P1 / 0 P2） |
| P1.1 | 恢复与交付 | L5、L8.3–5 | 已完成（`987d3cc`，含 `Backup can’t be completed` 修复；Opus 复审后关闭剩余 P1，待实机验证） |
| P1.2 | 输入输出保真 | L8.2–6 | 已完成（`d7d6cb9`；Neon 复审后关闭 `P1-5`/`P1-8`） |
| P1.3 | 配置与资源 | L8.2、L8.4–5、L8.9 | 已完成（`212ed59`、`bb48b90`；Neon 审查的 1 P0 / 4 P1 / 4 P2 已修复） |
| P1.4 | 安装与发布可靠性 | L8.7–8 | 已完成（`83955fa` + 本提交；Neon 审查的 3 P1 / 3 P2 已修复） |
| P2.1 | 合并重复判断，拆分编排职责 | L8.4–6、L8.9 | 已完成（`8057fcb`；Neon 审查 1 P1/1 P2 已修） |
| P2.2 | 客户端分层与失效路径清理 | L8.6、L8.9 | 已完成（`e68f310`；Neon 审查 **PASS**，0 P0 / 0 P1） |
| P2.3 | 复用测试夹具，缩短等待 | L8.8–9 | 已完成（本提交；Neon 审查 **PASS**，0 P0 / 0 P1 / 0 P2） |
| P3.1 | 依据版本实测复审兼容逻辑 | L6、L8.6–9 | 离线与英文实机 T1–T6（`9ba4a9`）已完成（`t3 v0.1.18+custom.3` 确认仍须保留图片特例）；授权卡、`zh-Hans`、独立模型切换及专项 E2E 待测 |
| P3.2 | 依据运行和构建测量决定优化 | L8.8–9 | 离线基线已完成（更新 `run_unit_shards.py` 权重、修复 `--self-test` 临时目录残留）；运行期长稳基线待实机 |

## P0.1 首批验收

先读 [L8.8 测试可信度](review-roadmap.md#测试可信度)。隔离真实驱动入口前，避免运行可能触及真实 Gemini 的全量测试。先用合成数据和可观测的替身验证隔离。

- [x] 检查 [TimeoutDiagnosticsTests.swift](../Tests/geminiTaskACPTests/TimeoutDiagnosticsTests.swift#L2441) 的真实提交入口。保留“清除旧诊断快照”的断言，并证明默认测试对真实 Gemini、用户数据和钥匙串的外部调用为零。
- [x] 检查 [测试入口](../Tests/main.swift) 和 [CI 环境](../scripts/ci.sh)。隔离用户目录、临时目录、账号、数据库、偏好、日志及追踪路径，禁用自动唤醒，核对退出清理。
- [x] 核对实际注册路径。补齐 [TurnPipelineTests](../Tests/geminiTaskACPTests/TurnPipelineTests.swift#L825) 的两项授权阻塞用例和 [ToolCallImageTests](../Tests/geminiTaskACPTests/ToolCallImageTests.swift#L2790) 的三项后台复制用例。确认 `testToolCallStableIDUpgradeAcrossPolls` 仅执行一次。
- [x] 隔离后运行 `make test`，记录新增用例的执行证据和全量结果。改动涉及 `GeminiAXDriver.swift`，`make restart` 统一安排在 P0 全部完成后执行并核实探针结果。

## 实施记录

每批结束时更新页首续接位置和清单状态，在此追加简短记录。遇到阻塞时写明已完成部分和恢复条件。区分离线通过、实机通过和未验证的项目。

- **实机回归 run `9ba4a9` · 2027-01-02**　将本地签名身份切换为自签名 `GeminiTaskACP Local Signing` 后完成 `make restart`（`probe Success (5162ms)`，T3 当前仍指向全局 `0.5.1`）及 `doctor --json`（`811ms`，`keychain: authorized`，`storeReadable: true`，`geminiVersion: 1.159.5.1849`，`geminiUILanguage: en` via `ax`）。在终端授予辅助功能权限后执行 `python3 scripts/test_acp_live.py --strict-permission --strict-cancel-mid-answer --json`（总耗时 `111.718s`）：**T1–T4、T6 全 PASS**（`traceAnswerExactMatch=true`、`reflows=0`，T6 `cancelPhase=mid_answer`、`cancelAnswerChars=345`），**T5** 完成任务且 `sandboxFlagCreated=true` 但 `permissionCount=0`，按矩阵规则继续记 `未测`。已补录 [gemini-compatibility.md](gemini-compatibility.md#live-run-2027-01-02-english)。未在本批复测：独立模型切换 `A → B → restore`、真实授权/二次弹窗（P0.4）、删除弹窗（P0.5）、折叠侧栏/Stop 竞态（P0.6）、附件控件/剪贴板（P0.7）、真实宿主断连（P0.8）及 `Backup can’t be completed` 提醒卡。

- **P3.1–P3.2 离线取证与优化 · 2027-01-02**　在 `main`（`3f1a335`，已合入 PR #64；已清理远端 `fix/p1-remediation` / `fix/p2-remediation`）上切出 `fix/p3-remediation`：
  - **P3.1 兼容取证**：核实本机 `t3 v0.1.18+custom.3` 运行时 `acpContentBlockDisplayText` 仍将 `{"type": "image"}` 压平为 `[ACP image (mimeType)]` 并剥离 `data:` URI，因此继续保留 `T3CodeTurnPresenter` 图片特例（已同步 [gemini-db-schema.md](gemini-db-schema.md#L778)）；确认 `ProductVersionOverride` / `GEMINI_TASK_ACP_VERSION_OVERRIDE` 在 `Sources/` 零引用，已从 `scripts/build-release.sh` 与 `CONTRIBUTING.md` 移除（保留临时副本重写 `Product.version`）；`.github/workflows/release.yml` 补齐 Node wrapper 测试、离线 `npm install --offline` 版本烟测并将 `concurrency` 改为按规范化版本号互斥（`release-v<version>`）。`setup t3` / `uninstall t3` 过渡参数按决策 13 保留，待公告/迁移确认后再退出。
  - **P3.2 离线基线与优化**：实测三项守卫（DAG `1.24s`、design `0.85s`、test `4.82s`）、`make test` `15.94s`（`workers=5`）、`test_acp_mock.py` `11.80s`、`render-packaging.py --self-test` `3.14s`、`test_acp_live.py --self-test` `3.02s`、`test_uninstall_t3.mjs` `4.51s`、`test_setup_t3.mjs` `131.35s`（产物 `4.2M / 8.5M / 17M`）。按实测更新 `scripts/run_unit_shards.py` `WEIGHTS`（补入 `P12Remediation`、`AXProcessLock`、`PermissionCancel`、`P14Remediation`、`P06Isolation`、`AXSelfHeal` 并修正 `AcpServer`/`ToolCallImage`）；修复 `scripts/live_e2e/self_test.py` 通过时残留 `/private/tmp/gemini-acp-e2e/*`（`before=6 after=6`）。
  - **验证与阻塞**：`release.yml` YAML、`build-release.sh --dry-run`、`test_acp_live.py --self-test`（6/6 零残留）及 `make test`（47/47，15.86s，新权重首波启动全部重套件）通过。实机 `make restart` / Live E2E 被本机签名证书阻塞：`GEMINI_TASK_ACP_CODESIGN_IDENTITY` 指向的 `Apple Development: 8618911370232 (36LTC737XD)`（`C7A4A4ED...`）已撤销（`CSSMERR_TP_CERT_REVOKED`），`codesign` 替换签名失败并使 `.build/gemini-task-acp` 退出码 `137`，macOS Gatekeeper 亦会将被撤销证书签名的旧二进制弹出“已阻止恶意软件并移到废纸篓”。未擅自切换自签名身份（避免 `partition_id` 退化导致 Keychain 重复弹窗）。

- **P2.1–P2.3 实施与 Pro 审查 · 2027-01-02**　在 `fix/p1-remediation`（`952d9b0`，PR #63）之上堆叠切出 `fix/p2-remediation`，经 Lite 盘点（`P2-inventory.md`）后按批完成：
  - **P2.1（`8057fcb`）**：统一 `AcpServer` 空闲/延迟关闭的 `closeDecision`（保留租约转移、响应时机、释放调度与 sweep 顺序分离）；抽取 `TurnSubmissionCoordinator.beginTraceAndRecordIngress` 消除 4 处重复 trace/ingress；将 `RecoverTurnCommand.swift:78` `var groupIDs` 改为 `let` 消除最后一条编译器警告。经 Neon 审查发现 `finalizeCloseSession` 中 `acquireCloseSiblingLeases` 早于 `closeRecoveryOutcome`/`.unreadable` 校验及未使用 `CloseTargetSnapshot.tracked`，已直接修正并通过 `make test`（47/47，16.23s）。注：`DecodedToolCallMerger` 与 `TurnEngine` 工具身份解析存在 4 处语义差异（`open` 门控、上限截断、ID 改写、`trackedToolCalls[execution] == nil`），按“功能与重构分离”原则暂不强行合并。
  - **P2.2（`e68f310`）**：删除 19 个确认零调用死符号及 write-only `ThoughtStream.hasEmittedAny` 与死 `AcpPresentedEvent.permissionRequest`（保留仍在 `AcpServer.swift:604,620` 调用的 `TurnExecutor.emit`、`TurnEvent.permissionRequired`，以及仍被 18 处单测覆盖的 `selectNewChatUUID`/`captureAXRequirement`）；将 `SessionIdentity.swift` 中的委派线程规则收口至 `Adapters/ClientAdapter.swift`（保留 `Storage` 持久化兼容枚举）；同步 L8.9 文档漂移（`architecture.md`、`gemini-db-schema.md`、`README.md`/`README.zh-CN.md`/`setup.zh-CN.md`、`ci.md`、PR 模板）。经 Neon 审查 **PASS（0 P0 / 0 P1 / 1 P2）**，已顺手修正双语 README 第 94 行 `<stateDir>/media/`（生成图）与 `<stateDir>/tmp-input/`（临时输入图）措辞。
  - **P2.3（本提交）**：仅改 3 个测试文件（零 `Sources/` 改动，红线 3 不变）：① 移除 `ChatHistoryCleanupTests.swift` 两处无实际 EOF 预算语义的 `usleep(1_100_000)`（`9.80s → 7.51s`）；② `AcpServerTests.swift` `FrozenDriver.Freeze` 矩阵超时与睡眠曾尝试收紧为 `0.12s / 0.18s`，在 `local-ci` Run #64/#65（`workers=5` LaunchAgent 并发负载）下出现 `holds > 1` 与 `.truncatedComplete`（`answerLen=22`，需连续 5 次完成观察）超时抖动，已回退为 `0.25s / 0.30s` 并为 `.truncatedComplete` 留出 `1.0s` 余量；③ `DBReplySourceTests.swift` 引入测试专用 `WritableSQLite` 复用写连接并在重命名站点前 checkpoint/关闭（`5.97s → 5.75s`；总计 `16.23s → 15.63s`）。经 Neon 审查 **PASS（0 P0 / 0 P1 / 0 P2）**。

- **P1.1–P1.4 实施与审查收口 · 2027-01-02**　在 `main`（`35e5b75`，已合入 PR #62；PR #61 已说明并关闭）上切出 `fix/p1-remediation` 分支，按批完成 P1：
  - **P1.1（`987d3cc`，含并行会话的 `Backup can’t be completed` 修复）**：原子 `PendingTurnIsolationStore` sidecar（`flock`、排序 SHA-256 摘要、`fstatat`+`renameat` 无 `unlink` 替换、空清理校验、启动/准入重放与解除）、显式 `recover-turn` CAS CLI、`TurnEngine.markFailed` 抑制陈旧富输出、决策 §14 看门狗暂停计时（含阻塞 `session/request_permission` 期间暂停）、决策 §18 结果矩阵（区分用户取消与 `permission-deadline`）、stdin EOF 有界等待且 `onOutputClosed` 不自等、`JsonRpcTransport` `EINTR`/64 MiB/缺 `method` 加固、`session/set_mode` 初始化守卫。经 Opus 5.6 High 两轮审查（首审 2 P0 / 7 P1 → 复审 0 P0 / 1 P1），剩余 P1 及 `run_stall_recovery` mock 已全部修复，44/44 单测与 mock 通过，固定签名 `make restart` 成功（5157ms）。
  - **P1.2（`d7d6cb9`）**：`T3CodeAdapter` 前置/后置未知段落与 `runtime_info` 保真及前向 `</user_request>` 歧义拒压、`ClientAdapter` 弱推断会话级隔离（不改进程全局）与注入环境透传、决策 §19（`>= 5` 完整短前缀提升、持久化修订提示与尾锚前实质改写检测、思考步骤顺序与历史一致）、`DecodedArtifactMerger` 同名完整文档分离与去围栏惩罚、`DecodedToolCallMerger` 边界化分类与截断透传、运行时 `GEMINI_TASK_ACP_STATE_DIR` 与活跃回合防淘汰、`BaseTurnPresenter`/`T3CodeTurnPresenter` 重复标题思考/未交付图片/代码围栏/统一 URL 转义、`AcpCodec` `resource` 保留 text/URI 并上报未处理 blob。经 Opus 首审与 Neon 复审（7/9 P1 关闭），剩余 `P1-5`/`P1-8` 已修复，45/45 单测与 mock 通过。
  - **P1.3（`212ed59`、`bb48b90`）**：统一配置来源/无效输入/生效值解析、`UserConfig` 64 KiB 写前校验、`BoundedTime` 覆盖超时与时间戳边界（修复小数 `Date()` 与 `Double(Int.max)`）、`TurnLog` 跨实例/跨进程 `last-turn.log` `(st_dev, st_ino)` 隔离、`AXProcessLock` 锁后截止/取消复核、`PathCanonicalizer` 严格 `.ambiguous` 并接入调用点、`GCChatsCommand` 注册表五态分类、`SessionStore` 全链路 `SecureFileSupport` 与 `mtime` 指纹/加载状态修复。经 Neon 审查（1 P0 / 4 P1 / 4 P2），已全部修复，46/46 单测与 mock 通过。
  - **P1.4（`83955fa` + 本提交）**：共享 `packaging/npm/bin/settings-file.js`（并入 `render-packaging.py` 校验）实现读写 hash/stat 并发冲突检测、硬链接与 macOS 系统软链边界处理、有界锁重试、`0600` 备份、目录 `fsync` 与回滚；`t3-rpc.js`/`setup-t3.js`/`uninstall-t3.js`/`restart-gemini-task-acp.mjs` 实现探针归属诚实报告、精确 session ID 撤销、`execFileSync` 超时、注入 `env` 透传、纯空格 `T3CODE_HOME` 拒错与 `projectSettingsOverrides` 清理检查；Swift CLI 统一先验参后初始化（`--mock --acp`、`probe-db --help`/`--pk`/`--chat`、`gc-chats`）。经 Neon 审查（0 P0 / 3 P1 / 3 P2），已全部修复（46/46 Swift 单测 + 88/88 Node 测试通过）。
  - **总审 B1–B9 收口（Astra 总审 + 两轮复审 + Neon 终审）**：在 `752554d` 上经 GPT-6.3 Astra High 总审发现 `B1–B9`（0 P0 / 9 P1 / 13 P2 / 1 P3），依次修复并复审收掉 `B4`、`B6`（协作锁及 `lstatSync` 清理）、`B9`（含已确认 Stop 回归）、`B7`（`"t3"`/`t3AdapterID` 移入 `Adapters/ClientAdapter.swift` 且增强 `check_design_guards.py`）、`B1`（GC 阻塞核验后复检 sidecar、排队关闭转交/校验 sibling 组与 tracked UUID）、`B2`（锁内先读 sidecar 再读注册表、保留冲突标记、解除路径 fail-closed）、`B3`（错误宽限/重试/held 重置短前缀计数、完整正文判定、§19 说明）、`B5`（发布标志与 flat identity 解包、回滚暂存后二次复验归属）、`B8`（禁止 generation 0 无绑定写入共享及覆盖的 `last-turn.log`），清理 `SessionStore.swift:182` 未使用变量警告，并将 4 处直写 `TurnLog` 旧测试夹具补齐 `begin(...)`。
  - **验证与局限**：终版 `make test` 47/47 套件（16.03s）+ 三项守卫 + ACP mock + `git diff --check` 全绿；固定签名 `make restart` 与 `bash scripts/ci.sh` 待本次提交后执行；所有 P1 变更均未复跑真实 `Gemini.app` Live E2E。

- **CI 与实机 T1–T6 首轮验证修复 · 2027-01-01**　① `bash scripts/ci.sh` 捕获 `SetupConfigAndDoctorTests` 在 `/private/var/...` 下受 Foundation `deletingLastPathComponent()` 剥离 `/private` 影响（4 项断言失败），已改用 `PathCanonicalizer.canonical(_:)` 修复并提交 `09e23d8`，`bash scripts/ci.sh` 全量通过（43/43 套件、打包自检、78/78 Node 测试、离线 npm 安装校验）。② 实机 `scripts/test_acp_live.py --cases all` 首轮 0/6 在发送前失败于 `-32603 Attachment chip scan incomplete`；根因为 `Gemini.app` `1.159.5.1849` New Task 树 `hop3 AXHostingView → hop2 AXScrollArea` 被 `ComposerAttachmentScanner` 误判为附件条（`inScroll=true`）。已由 `composerAttachmentScanTarget` 在 `hopLevel == 3` 时精确绑定 `hop2` 为 `composerContainerScroll`（限定 `depth == 1` 且 `CFEqual` 匹配），并固定到 `SubmitInputAttachmentContext.pinnedComposerScroll` 复核；嵌套附件条、`Remove`、`AXBusyIndicator` 与读故障仍严格 fail-closed，补充 `testNewChatScrollContainerAllowsOrdinaryControlsAndFailsClosedOnNestedStrip`。③ 实机 T6 连续 3 次返回 `STOP_UNCONFIRMED`（诊断日志确认 `axPressed=1 state=active elapsedMs=3447 budgetMs=3000`，且 `probe-db` 核实对话已落盘为 `wasStopped=true / abortReason=user_stopped / completionSignal=stopped`）；已将 `confirmBudget` 由 `3.0s` 调整为 `min(8.0, RuntimeConfig.axLockTimeout())`（不持 `ax-ui.lock`，超时仍严格隔离）并保留无正文 `stop_turn` 元数据日志。修复后实机结果：T1 PASS、T2 重跑 PASS（首轮 `1089==1089` exact match，模型多输出 1 个围栏）、T3 PASS、T4 PASS、T5 PASS、T6 PASS（`confirmedTerminal` 430ms）。未实机专项覆盖：真实授权卡与二次弹窗、真实删除弹窗、折叠侧栏展开、附件图片输入与并发剪贴板、真实宿主断连。

- **P0 跨批次总审与收口 · 2027-01-01**　经 `gemini/Neon` 对 `0a46743..287db88`（10 个提交）做只读总审（`P0-overall-review.md`）：**CONDITIONAL GO（0 P0 / 1 P1 / 2 P2）**。十条设计红线、8 层 DAG、P0.3×P0.4×P0.8（阻断危险授权）与 P0.6×P0.7×P0.8（按后不回滚附件且保留 `MAYBE_SENT`）及 P0.5×P0.6（GC 保护与 `resume` 无死锁）均已闭环。唯一新发现跨批次 P1（`P1-CROSS-1`：`finishResultEvidenceTurn` 与 `ended` 报 `GEMINI_TURN_OUTCOME_UNKNOWN` 时未尝试 Stop 且未登记 `unsettledTurn`）已在 `TurnExecutor.swift` 与 `TurnIsolationCoordinator.swift` 修复并补齐回归断言（`.unknown` 调用 `stopIfNeeded`、附带 `stopConfirmed: false` 且登记 `.stopUnconfirmed`）。离线 `make test` 43/43 套件、三项静态守卫、ACP mock、`git diff --check` 全部通过（16.22s）；固定签名 `make restart` 返回 ACP probe Success（5156ms）。2 项新发现跨批次 P2 留待后续批次（`SessionStore` 统一接入 `SecureFileSupport` → P1.3；`TurnEngine.markFailed` 对齐抑制陈旧追问/富媒体 → P1.1/P1.2）。所有 P0.4–P0.8 真实 `Gemini.app` 实机 E2E 均尚未执行。

- **P0.8 失败与部分结果 · 2027-01-01**　新增无正文 `TurnResultEvidence`（`.none`/`.retrying`/`.failed`/`.unknown`）与 `missingGeneratedImage`（仅 `f19.f1.f21` 明确错误，排除 `pending`），经 `DBTurnResultEvaluator` 贯穿解码/行缓存/合并/协调/观察；`f32`/`f9=delivered` 不能推翻 `f9.f3` 不可重试失败、`f41=2..5` 或失败目标，`f41=3+f29=1` 与可重试 `f9+f41=3` 均为 `.failed`，未知/损坏/截断/无恢复依据冲突报 `.unknown`，原始 `f9` 错误消息不出解码层，`StopConversationCoordinator.isDBTerminal` 拒绝 `.unknown`/`.retrying` 误解隔离。`TurnEngine.finishFailure` 强制刷新未发尾部（空失败帧回落 `answer.authoritative`、不重播前缀）、屏蔽追问/文档/来源与新授权、将未闭合工具闭合为 `failed`、发唯一 `turnEnded` 并以 `hasEnded` 防重入；`nextPhase` 保持 `.settling`；`TurnTerminalOutcome.fromFinishBecause` 收紧成功白名单并保留受控分支兼容，未知原因映射 `GEMINI_TURN_OUTCOME_UNKNOWN`。`AcpTransport`/`JsonRpcTransport` 返回逐帧 `FrameWriteResult`、首写前忽略 `SIGPIPE`、处理 `EINTR`/短写、失败后永久关闭并在锁外唤醒全部反向请求与 `onOutputClosed`，`onWritten` 仅在 `.complete` 后触发；`TurnEventEmitter`/`TurnTraceRecorder`/`TurnPermissionFlow` 仅在完整写出后更新计数（含 `imageChunks`/`toolCallChunks`/`richMediaChunks`）/reflows/`acp_send`，移除 `permission_response` 误记。详见[决策 17](decisions.md#17-separate-turn-result-evidence-from-content-enforce-strict-terminal-outcomes-and-count-only-complete-wire-writes-p08)。
- **验证与审查**　首审（`P0.8-review.md`）发现 3 项 P0、2 项 P1、2 项 P2；修复点击前复读结果证据透传、`TurnControl.markOutputClosed()` 优先于 `control.isCancelled()`、严格按 `.complete` 计数计算 `hasPartialOutput`、断连准入竞态、`f52` 快捷结束顺序及 2 项 P2-1 边界项。复审（`P0.8-rereview.md`）确认 0 P0，余 2 项 P1 遗漏断连出口（`TurnSubmissionCoordinator` 提交成功后、`TurnPermissionFlow` 锁屏等待/重试路径）及 1 项 P2 单测建议。已全部修复并补齐 3 项回归测试，经 `gemini/Neon` 终验 **PASS（0 P0 / 0 P1 / 0 P2）**（`P0.8-final-check.md`）。离线 `make test` 43/43 套件、三项静态守卫（DAG 146 文件、设计 147 文件、测试 43 套件）、ACP mock、`git diff --check` 全部通过（15.87s）；固定签名 `make restart` 返回 ACP probe Success（5153ms）。尚未实测真实宿主断连与客户端部分结果呈现。

- **P0.7 附件与剪贴板 · 2027-01-01**　输入区检查覆盖纯文本、附件顺序、剪贴板代次和发送前的元素身份。未确认归属的目录选择保持原样，中止提交。剪贴板不支持跨应用原子比较交换。Live 已移除原图 Copy，按同库地址交付可核实的内联图片和 HTTPS 链接，链接可能要求登录。详见[决策 16](decisions.md#16-verify-attachment-ownership-and-disable-unverified-original-image-copying)。
- **验证与审查**　首轮完整复核发现 3 项 P0、5 项 P1；第二、三轮修复选根、同链接多图、菜单退出、纯图确认、未登记附件误删及持久化后会话复核。第四轮确认三个 P0 原例已阻断，余 3 项 P1（单层 `AXGroup` 包裹时间线、行缓存跨 `Z_OPT` 丢弃新版完整内联图、失败退出与缓存端到端回归）。第五轮复修已补齐单层 `AXGroup` + 页脚行校验、行缓存非空字节刷新、共用登记/回滚逻辑及端到端三态回归，经 `gemini/Neon` 独立复审 **PASS（0 P0 / 0 P1 / 3 P2）**。3 项非阻塞 P2 记于 `P0.7-review5.md`（直接子 `AXScrollBar` 保守拦截、新版非空字节无条件覆盖、用例未串联加密 SQLite `UPDATE Z_OPT`）。离线 `make test` 42/42、三项静态守卫、ACP mock、`git diff --check` 通过，固定签名 `make restart` 返回 ACP probe Success（5145ms）。尚未实测宿主菜单归属、附件控件、并发剪贴板和链接显示。P0.8 需覆盖解码时已缺失的生成图片及部分交付结果。

- **P0.6 发送、取消与停止 · 2027-01-01**　发送按钮至多按一次，取消后不补按。空聊天不能单独证明归属。发送前记录库身份和游标，停止前核对目标与新增用户行，含密文尚未落盘的记录。未确认时隔离同一聊天的关联会话，其他聊天仍能执行。详见[决策 15](decisions.md#15-single-send-press-no-automatic-try-again-p06-sendcancel)。
- **首审与修复**　首审列出 5 项 P0、5 项 P1。已补用户行超时、换库、混合双选、迟到终态、跨进程租约、重载补绑、管道取消与 GC 回归。第二轮复审又列出 5 项 P0、2 项 P1。已补授权失败隔离、按前游标、同轮配对、观察时换库、缺失标识、按后取消归属及 Continue 点击前取消检查，第三轮确认其中 4 项，剩余 3 项已补精确用户行解密、跨聊天无密文候选判重和侧栏列表范围校验，第四轮复核确认这三项反例均已关闭。尚未实机验证折叠侧栏及 Stop 时序。磁盘持续不可写且进程退出时仍可能丢失内存隔离证据。

- **维护与验证**　统一 Stop 认领和未决回合登记，移除二次发送与自动重试点击。新增会话标记及关联租约管理。离线 `make test` 42/42、ACP mock、`git diff --check` 通过，固定签名 `make restart` 返回 ACP probe Success。尚待实测侧栏结构和数据库关联时序。

- **P0.5 删除与恢复竞争 · 2026-12-31**　固定窗口与本地 UUID，按关联组租约和数据库快照校验删除资格。显式年龄覆盖已关闭及待删记录。第一击前持久化尝试，明确未点击才条件回滚，结果不明时保留证据并禁止重复删除。恢复须核验原绑定。删除定位跳过无法证明窗口归属的全局搜索与菜单。
- **验证**　恢复第二轮实施中丢失的回归测试和清理保护后，三项守卫、39/39 单元套件和 ACP mock 通过。Pro 最后 21 个离线用例通过，正常路径两击各一次，确认前新增活跃关联时确认零次。未验证真实宿主的窗口层级、焦点和落库延迟。未决记录可能需人工核实，旧二进制不识别尝试标记，避免混跑。重启留到 P0 收尾。

- **P0.3 审查修复 · 2026-12-30**　修复 Pro 补审的 F1–F10（含轻量 F11）：`PersistentChatStore.withReaderWithGeneration` 修复 `NSLock` 双解与无锁清 `reader`，`initialPath` 在打开前赋值避免瞬时 `SQLITE_BUSY` 误报 `storeChanged`；`ChatStoreSidebarQuery.resolveUniqueMatch` 改为首个非空层级即返回、拒绝歧义回落；`f19`/`f19.f1`/`f13`/`f24` 透传 `maxNestedFields` 与 `truncated` 并在截断时丢弃残缺卡片；`FolderAuthResolver`/`ModelCatalog` 优先显式 `alias` 且 `alias == nil` 不再合并多账号书签；新聊天超时检查改为新鲜 `+0.35s` deadline；`readLatestAssistantSnapshot`/`latestModelName` 改用单快照与代次缓存，图片索引透传 `expectedStorePath` 并在解码后复核代次；`.noNewRow` 保留 `controlPlaneTruncated`、已停止+截断放行收敛、完成+截断显式报错；`unparsedConsentAfterLastCard` 遇后续有效卡重置，`decodeF13Consent=false` 仍清旧 `f24`；补齐回归单测。经 Pro 复审 PASS（0 P0 / 0 P1 / 2 P2 / 1 P3，记于 `P0.3-rereview.md`，待后续批次或 Astra 终审顺带收口）。
- **验证**　三项静态守卫通过；`make test` 38/38 + ACP mock 通过。
- **历史交接**　按用户要求暂停于 P0.4 之后；恢复后按 `P0.5-plan.md` → `P0.8-plan.md` 实施，全部 P0 完成后由 `codex/gpt-6.3-astra` 整体 review。

- **P0.2 审查修复 · 2026-12-30**　修复 Pro 补审的 5 P1 / 4 P2 及轻量 P3：归一化 `PromptInputImageStore.baseDirectory` 与 `cleanup`；`AXProcessLock.inspectStatus()` 将 `ENOTDIR`/符号链接报为 `"error"`；修复 `SecureFileSupport`/`AXProcessLock` 在 `fstat` 成功后返回残留 `errno` 的缺陷（统一 `EINVAL`）；`setup-t3.js`/`uninstall-t3.js` 补齐 `O_NONBLOCK` 并在 `readFileSync(fd)` 前校验 `fst.isFile()`/`fst.uid`/大小；`ModelPickerCache.loadRawEntry` 启用 `requireSingleLink: true`；`TurnTrace.begin` 先校验 `lastDir`/`last-trace.jsonl` 再创建归档，失败清理零字节文件并归一化 `TRACE_DIR`；`BridgeLogStore.rotateIfNeededLocked` 校验属主与单链接；修正 3 个空转测试并补齐 `TurnTrace`/媒体/AX/npm `0600` 备份与符号链接回归。经 Pro 复审 PASS（0 P0 / 0 P1 / 0 P2，3 项非阻塞 P3 记于 `P0.2-rereview.md`）。
- **验证**　三项静态守卫通过；`node --test scripts/test_setup_t3.mjs scripts/test_uninstall_t3.mjs` 78/78 通过；`make test` 38/38 + ACP mock 通过。
- **历史交接**　下一步修复 P0.3 的 Pro 补审项（3 P0 / 4 P1 / 3 P2）并复审。

- **P0.4 · 2026-12-30**　根因：单次授权可落入长期允许；卡片匹配允许模糊/重复命令丢行与 `/tmp/A B` 误匹配 `/tmp/A`；二次弹窗缺少目标核对且 `.cannotComplete` 可高频重试、取消检查早于查找；`axErr=-25204` 可重试 12 次且活动高水位初始为 `0`；`A -> nil/B -> A` 闪断可重复询问与点击；`turnLog` 写入原始 `approval.dedupKey`。修复：拆分 `expandedScopeAllowLabels`（含锁前与 `allowLabel == nil` 阻断）；保留反引号与 `warningText`；保持命令前导缩进、收紧 `folderTarget`/词边界与 pre-label 排除；提取 `SecondaryDialogRunner`（单次按键上限、动作前取消复核、空文本返回 `.unexpectedDialogUntouched`）；`.uncertain` 零重试并记录初始活动计数；`AttemptedApprovalRecord` 覆盖 `A -> nil/B -> A`；移除原始 `dedupKey` 日志。同步更新 `docs/gemini-ui-catalog.md`。
- **维护成本**　授权范围、卡片匹配、二次弹窗与点击台账边界清晰；删除死分支并保留 `pressDecisionSheet` 兼容命名。经 Pro 两轮审查，0 P0 / 0 P1 / 0 P2 遗留（3 项非阻塞 P3 记于 `P0.4-rereview.md`）。
- **验证**　三项静态守卫通过；`make test` 38/38 + ACP mock 通过（16.54s，含 `TimeoutDiagnostics` 与 `AXSelfHeal` ~0.26s）。未执行实机与 `make restart`（待本轮收尾统一执行）。
- **历史交接**　下一步依次修复 P0.2 与 P0.3 的 Pro 补审项并复审。

- **P0.3 · 2026-12-30**　根因：多库账号不明时按名称猜选；`PersistentChatStore` 缓存路径且重试可跨库；新聊天超时回退选歧义候选；侧栏单查与批查优先级不一致；`ConversationImageIndex` 两次取 reader 跨快照混合；重复 `sessionId` 单查取首条；授权卡原地更新被末项选错、未知 `f13`/`f24` 未清旧卡、控制面截断未上报、`heldOrPending` 致命错误可携带旧授权。修复：`AccountResolver` 多库无别名 fail-closed，协同 P0.2 在别名为空时跳过删盘缓存；`PersistentChatStore` 默认实时解析、`expectedPath` 校验与 `withReadSnapshot` 单快照事务；`TurnBaseline`/`GeminiStoreSnapshot` 固定 `storePath`；`ChatStoreSidebarQuery` 统一 `resolveUniqueMatch`；`NewChatBindingSupport` 去除歧义回退；`SessionStore` 隔离重复 `sessionId`；`deduplicatedActionCards` 移至末尾、非空未解析 `f13`/`f24` 清旧卡、`parseNested` 与树/块上限上报 `controlPlaneTruncated`、`heldOrPending` 在致命错误清空 `approval`。同步更新 `docs/gemini-db-schema.md`。
- **维护成本**　统一账号、侧栏、新聊天、会话 ID、卡片去重和快照一致性规则。改动 41 个既有文件（+1160/-339 行），覆盖 Core/Storage/Driver/ACP、10 组测试与数据库手册。
- **验证**　三项静态守卫通过；`make test` 38/38 + ACP mock 通过（~16.6s）。未执行实机与 `make restart`。
- **历史交接**　下一步实施 P0.4（授权与二次弹窗）；`armBaseline` 失败中止留待 P0.6，部分结果掩盖失败留待 P0.8。

- **P0.2 · 2026-12-30**　根因：单文件 `GEMINI_TASK_ACP_LOG` 会将 `turns/`、`traces/`、`bridge.log` 重定向至共享目录；既有目录权限被强制收紧为 `0700`；日志/追踪/媒体/缓存清理及 `ax-ui.lock`/`gc.lock` 缺少属主、单链接和命名校验；`bugreport` 可打包外部日志并静默覆盖已有 `.zip`；JS 备份未保证 `0600` 排他创建。修复：新增 `Support/SecureFileSupport.swift` 统一归属与排他发布原语；解耦单文件日志覆盖；保护既有目录权限（缺失仍建 `0700`，拒绝组/其他可写目录）；`DocumentArtifactStore`/`GeneratedImageMediaStore` 动态跟随 `HOME`/`STATE_DIR` 并做内容哈希校验；`ModelPickerCache` 按版本与账号失效且拒绝目录/链接；`bugreport` 过滤受管归档并排他写出 `.zip`；JS `setup-accessibility`/`setup-t3`/`uninstall-t3` 拒绝链接/可写目录并用 `O_CREAT|O_EXCL|O_NOFOLLOW` `0600` 创建备份。
- **维护成本**　新增 `SecureFileSupport.swift` 供 6 层复用，未新增配置开关或持久化格式。改动 20 个既有文件（+909/-424 行），新增 `SecureFileSupport.swift` 与 `P0FileOwnershipRegressionTests.swift`（15 项回归）。
- **验证**　三项静态守卫通过（DAG 134 文件、设计 135 文件、测试 38 组 42 文件 0 违规）；11 组定向单测通过；`node --test scripts/test_setup_t3.mjs scripts/test_uninstall_t3.mjs` 74/74 通过；`make test` 38/38 + ACP mock 通过（16.64s）。未执行实机与 `make restart`。
- **历史交接**　P0.3 将同步收紧 `invalidatePickerCache` 在 `accountAlias` 为空时不再删盘；`setup-t3.js`/`uninstall-t3.js` 的 `0600` 备份与符号链接用例及 `fst.isFile()` 校验顺序记入 P0 汇总复核前检查项。下一步实施 P0.3（聊天与账号归属）。

- **P0.1 · 2026-12-30**　根因：`TimeoutDiagnosticsTests` L2441 直连 `LiveGeminiAXDriver().submit(...)`；`Tests/main.swift`、`scripts/ci.sh`、`scripts/test_acp_mock.py` 沙盒隔离不全且缺少 `atexit` 清理；5 个测试漏注册、1 个重复注册。修复：在 `GeminiAXDriver.submit` 新增无状态 `performSubmit:` 注入点并改写快照清理单测为零外部调用断言；补齐沙盒环境变量与 `atexit` 清理（保持 `T3CODE_HOME` 与 `LOG`/`LOG_DIR`/`TRACE_DIR` 未设置以兼容覆盖测试）；补齐 5 个漏跑用例、去除重复调用，并新增 `scripts/check_test_guards.py` 接入 `Makefile` `check-guards`。
- **维护成本**　消除手工漏跑与重复注册盲区，未新增生产持久化状态或额外配置开关。改动 9 个既有文件（+274/-40 行）并新增 `scripts/check_test_guards.py`。
- **验证**　`check_architecture_dag.py`、`check_design_guards.py`、`check_test_guards.py`（37 组 0 违规）全部通过；`make test-suite SUITE=TimeoutDiagnostics,SetupConfigAndDoctor,TurnPipeline,ToolCallImage`（4/37）通过；`TMPDIR` 探针验证 `--list`/正常/错误退出后零残留；脏环境变量下 `test_acp_mock.py` 通过；`make test` 全量 37/37 组单测 + ACP mock 通过（16.57s）。未执行实机与 `make restart`（待 P0 全部完成后统一执行）。
- **历史交接**　下一步实施 P0.2（文件归属与隐私）。

- **批次与日期**　根因、反例、解决方案和影响文件。
- **维护成本**　消除的重复、必要的新复杂度、文件及行数增减。
- **验证**　执行命令、结果、未覆盖场景和剩余风险。
- **交接**　新发现、已确认的决策链接、待确认事项和下一步。
