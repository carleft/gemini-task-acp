# gemini-task-acp 整改进度

**当前批次为 P0.2，P0.1 已完成。** 评审基线为 `0099afb`（v0.5.1），整改分支为 `fix/p0-remediation`（基于 `docs/remediation-plan` `0a46743`）。按用户授权连续完成 P0.1–P0.8 后执行整体复核与 `make restart`。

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
| P0.1 | 测试隔离与注册 | L8.8 | 已完成（离线通过，`make restart` 待 P0 汇总执行） |
| P0.2 | 文件归属与隐私 | L8.2、L8.5–7 | 待开始 |
| P0.3 | 聊天与账号归属 | L8.3 | 待开始 |
| P0.4 | 授权与二次弹窗 | L8.4–5 | 待开始 |
| P0.5 | 删除与恢复竞争 | L8.3–5、L8.7 | 待开始 |
| P0.6 | 发送、取消与停止 | L8.4–5 | 待开始 |
| P0.7 | 附件与剪贴板 | L8.4–6 | 待开始 |
| P0.8 | 失败与部分结果 | L8.2–5 | 待开始 |
| P1.1 | 恢复与交付 | L5、L8.3–5 | 待开始 |
| P1.2 | 输入输出保真 | L8.2–6 | 待开始 |
| P1.3 | 配置与资源 | L8.2、L8.4–5、L8.9 | 待开始 |
| P1.4 | 安装与发布可靠性 | L8.7–8 | 待开始 |
| P2.1 | 合并重复判断，拆分编排职责 | L8.4–6、L8.9 | 待开始 |
| P2.2 | 客户端分层与失效路径清理 | L8.6、L8.9 | 待开始 |
| P2.3 | 复用测试夹具，缩短等待 | L8.8–9 | 待开始 |
| P3.1 | 依据版本实测复审兼容逻辑 | L6、L8.6–9 | 待取证 |
| P3.2 | 依据运行和构建测量决定优化 | L8.8–9 | 待取证 |

## P0.1 首批验收

先读 [L8.8 测试可信度](review-roadmap.md#测试可信度)。隔离真实驱动入口前，避免运行可能触及真实 Gemini 的全量测试。先用合成数据和可观测的替身验证隔离。

- [x] 检查 [TimeoutDiagnosticsTests.swift](../Tests/geminiTaskACPTests/TimeoutDiagnosticsTests.swift#L2441) 的真实提交入口。保留“清除旧诊断快照”的断言，并证明默认测试对真实 Gemini、用户数据和钥匙串的外部调用为零。
- [x] 检查 [测试入口](../Tests/main.swift) 和 [CI 环境](../scripts/ci.sh)。隔离用户目录、临时目录、账号、数据库、偏好、日志及追踪路径，禁用自动唤醒，核对退出清理。
- [x] 核对实际注册路径。补齐 [TurnPipelineTests](../Tests/geminiTaskACPTests/TurnPipelineTests.swift#L825) 的两项授权阻塞用例和 [ToolCallImageTests](../Tests/geminiTaskACPTests/ToolCallImageTests.swift#L2790) 的三项后台复制用例。确认 `testToolCallStableIDUpgradeAcrossPolls` 仅执行一次。
- [x] 隔离后运行 `make test`，记录新增用例的执行证据和全量结果。改动涉及 `GeminiAXDriver.swift`，`make restart` 统一安排在 P0 全部完成后执行并核实探针结果。

## 实施记录

每批结束时更新页首续接位置和清单状态，在此追加简短记录。遇到阻塞时写明已完成部分和恢复条件。区分离线通过、实机通过和未验证的项目。

- **P0.1 · 2026-12-30**　根因：`TimeoutDiagnosticsTests` L2441 直连 `LiveGeminiAXDriver().submit(...)`；`Tests/main.swift`、`scripts/ci.sh`、`scripts/test_acp_mock.py` 沙盒隔离不全且缺少 `atexit` 清理；5 个测试漏注册、1 个重复注册。修复：在 `GeminiAXDriver.submit` 新增无状态 `performSubmit:` 注入点并改写快照清理单测为零外部调用断言；补齐沙盒环境变量与 `atexit` 清理（保持 `T3CODE_HOME` 与 `LOG`/`LOG_DIR`/`TRACE_DIR` 未设置以兼容覆盖测试）；补齐 5 个漏跑用例、去除重复调用，并新增 `scripts/check_test_guards.py` 接入 `Makefile` `check-guards`。
- **维护成本**　消除手工漏跑与重复注册盲区，未新增生产持久化状态或额外配置开关。改动 9 个既有文件（+274/-40 行）并新增 `scripts/check_test_guards.py`。
- **验证**　`check_architecture_dag.py`、`check_design_guards.py`、`check_test_guards.py`（37 组 0 违规）全部通过；`make test-suite SUITE=TimeoutDiagnostics,SetupConfigAndDoctor,TurnPipeline,ToolCallImage`（4/37）通过；`TMPDIR` 探针验证 `--list`/正常/错误退出后零残留；脏环境变量下 `test_acp_mock.py` 通过；`make test` 全量 37/37 组单测 + ACP mock 通过（16.57s）。未执行实机与 `make restart`（待 P0 全部完成后统一执行）。
- **交接**　下一步实施 P0.2（文件归属与隐私）。

- **批次与日期**　根因、反例、解决方案和影响文件。
- **维护成本**　消除的重复、必要的新复杂度、文件及行数增减。
- **验证**　执行命令、结果、未覆盖场景和剩余风险。
- **交接**　新发现、已确认的决策链接、待确认事项和下一步。
