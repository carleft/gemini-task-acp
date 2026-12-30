# gemini-task-acp 全项目评审路线图

## 续接位置

- 2026-12-29 已确认评审范围、基线和九层计划。2026-12-30 完成 L1–L9 评审。L1–L8.4 由 GPT 完成，L8.5–L9 由 Gemini Neon 初审、GPT 复核并重写。
- **评审结束时**　已确认的设计边界继续有效。整改尚未实施。接手实施请从[整改进度](remediation-progress.md)开始。评审结论见 [L9 总体判断](#总体判断)和[分批实施顺序](#分批实施顺序)，按需查 L8 的证据、反例与验证缺口。
- 复核中修正了部分初审结论。新增建议未标为用户已确认，后续设计取舍仍按下方评审与决策规则处理。

## 基线与目标

评审对象为 macOS 上通过 ACP v1 stdio 将已登录的 Gemini.app Task 模式提供给客户端的桥接工具。核心问题是，在保留必要能力和安全保障的前提下，哪些维护成本可以消除，哪些值得长期承担？

| 项目 | 约定 |
| --- | --- |
| 固定基线 | `main` 的 `0099afb2f2404bd5911b32e4125d44b9e8c2a2cf`，与 `v0.5.1` 文件内容一致。确认时工作区干净 |
| 范围 | 整个仓库，含产品行为、源码、测试、脚本、构建、打包、发布、CI、文档及贡献流程 |
| 历史对照 | 按问题选择有代表性的历史版本，追溯增加复杂度的原因及其是否仍然成立。后续提交与基线分开记录 |
| 工作方式 | 按 `review-me` 逐层只读评审。除用户要求保存的评审记录外，不改项目、不重启服务、不操作真实会话。实施修改另行决定 |
| 评审标准 | 以用户价值、改动成本和失败后果衡量设计。区分业务固有复杂度、必要防护与可消除的维护负担 |

## 九层计划

各层均可使用上层已确认结论。下表列出本层新增的材料范围。L1–L7 只审查目标、契约与设计，源码、测试实现、脚本内容、逐行历史和执行细节统一留到 L8。L9 汇总已有证据。

| 层级 | 重点问题 | 允许查阅的材料 | 本层产出 |
| --- | --- | --- | --- |
| L1 产品使命与边界 | 用户为什么需要它？哪些能力属于桥接职责？哪些应交给 Gemini 或客户端？ | 中英文 README、项目契约的范围声明、版本变更记录 | 核心承诺、可选能力、非目标、待确认的功能取舍 |
| L2 用户体验与环境影响 | 安装、授权、首轮使用、排错、升级、卸载是否顺畅？如何避免打断用户操作？ | 用户指南、安装与卸载说明、公开命令说明、排障文档、演示材料 | 用户路径、摩擦点、环境影响及恢复预期 |
| L3 风险与安全目标 | 误发、误授权、误删、泄露、错误报告成功等情况会造成什么后果？无法确认状态时该如何处理？ | 安全与隐私声明、设计红线、相关设计决策、已知限制 | 风险、触发条件、安全状态、必要防护和证据缺口 |
| L4 总体架构 | 八层分工是否合理？数据和控制边界能否隔离变化与故障？抽象是否重复？ | 架构文档、设计决策、目录结构、声明的依赖图与职责约定 | 职责与依赖关系、重叠或缺位、值得保留的隔离边界 |
| L5 核心流程与恢复 | 谁拥有会话和轮次状态？并发、权限等待、取消、超时、持久化失败及重启后如何收敛？ | 流程与并发设计、状态和生命周期约定、错误语义、上层风险清单 | 关键状态转换、真实状态的判据、故障恢复与干扰风险 |
| L6 外部依赖与配置 | Gemini 更新会影响多大范围？客户端差异、历史兼容、特殊处理与配置项是否仍有依据？ | ACP 接口约定、配置参考、UI 目录、数据库格式文档、兼容矩阵 | 依赖与兼容边界、失效策略、配置默认值及退出条件 |
| L7 工程与开源维护 | 测试策略是否覆盖关键风险？构建、CI、发布、文档与贡献流程的成本是否适度？ | CI、贡献与发布文档、测试策略、支持政策、文档索引及维护约定 | 风险与验证方式的对应关系、交付风险、维护负担与隐性知识 |
| L8 全量实现审计 | 实现是否兑现前七层约定？哪些复杂度可删除或合并？哪些性能与可靠性问题有证据？ | 全部源码、测试、脚本、构建与发布配置、历史差异、可用的离线验证及测量结果 | 可定位的发现、反例、影响范围、验证记录、未验证项 |
| L9 全局复盘与精简建议 | 如果今天重新设计会改变什么？哪些地方应保持原样？怎样以较小改动降低长期成本？ | 各层已确认结论、L8 证据、未决问题及用户取舍 | 总体判断、按优先级排列的技术债、精简顺序、验证方法与防止再次膨胀的建议 |

## 跨层检查清单

以下 20 个维度贯穿九层。每层只回答当前材料能支持的问题。

| 维度 | 判断依据 |
| --- | --- |
| 01 产品定位 · 02 简洁性 · 03 架构合理性 · 04 一致性 | 能力是否服务核心场景？是否存在更简单的方案？相同问题是否由多套机制处理？ |
| 05 正确性 · 06 可靠性 · 07 可恢复性 · 08 安全与隐私 | 正常、异常和未知状态能否区分？故障能否隔离？权限、敏感数据、临时资源与用户环境能否妥善处理？ |
| 09 性能与资源效率 · 10 兼容性 | 启动、空闲、轮询、长会话的资源成本如何？外部变化的影响范围和维护期限是否可控？ |
| 11 可维护性 · 12 可读性 · 13 可测试性 · 14 可观测性 | 改一个行为需要理解多少模块？能否独立验证并在不泄露内容的前提下定位故障？ |
| 15 用户体验 · 16 可演进性 | 用户能否理解当前状态和下一步？新需求的适配成本如何？设计决定是否容易撤回？ |
| 17 工程质量 · 18 文档质量 · 19 开源项目健康度 · 20 长期可持续性 | 交付与供应链是否可靠？文档能否保持同步？新贡献者能否独立维护？长期投入是否与价值相称？ |

### 本项目需要持续追问的六个问题

1. **外部变化**。Gemini 的 UI、语言和存储格式变化时，能否识别不兼容、限制影响范围并安全停止？
2. **桥接职责**。通用 ACP 能力、客户端体验和 Gemini 自身职责在哪里分界？个别客户端的需求是否扩大了通用层的维护成本？
3. **用户环境**。焦点、剪贴板、窗口、显示器、权限和其他会话可能受到哪些影响？失败、中断或卸载后如何恢复？
4. **状态真实性**。哪些证据足以报告成功、失败、取消或超时？无法确认真实结果时，是否保留了未知状态？
5. **防御成本**。每个重试、等待、回退和兜底分别应对什么故障？能否消除故障来源？移除防护会重新引入什么风险？
6. **迭代积累的工程债**。查找重复机制、补丁叠加、失效兼容、硬编码、死路径、为测试增加的生产复杂度，以及重复文档和过时检查。结合历史验证原因，避免凭代码风格推断是否由 AI 引入。

## 评审与决策规则

- 每层都审查设计意图、边界取舍、风险控制和结构退化。区分已验证事实、合理推断与证据缺口。缺少失败记录不能证明安全，设计声明不能证明实现正确。
- 新机制应有明确收益、责任归属和退出条件。对保留、删除和重构使用相同标准，比较用户价值、改动波及范围、失败后果、验证成本与可逆性。文件大小、抽象数量、测试数量仅作线索。
- 下层问题先登记到对应层。发现与上层已确认结论冲突时暂停，回到受影响的层重新确认。设计取舍和风险接受由用户决定。
- L8 用代表性改动追踪跨模块、测试和文档的连带成本。区分实测与静态推断，记录离线验证无法覆盖的真实环境风险。
- L9 按架构层次自上而下汇总，层内按风险与维护收益排序。每项给出证据、影响、建议、改动风险与验证方式，标注**保留、简化、合并、删除、待验证**之一。单列不建议重构的部分和原因。

## 分层记录模板

每层完成时追加一条简短记录，更新顶部续接位置。尚未确认的建议不得写成既定决策。

- **层级、日期与状态**　待确认 / 已确认 / 重新讨论
- **已核实的发现**　结论、影响、最短证据引用
- **已确认的决定与取舍**　保留什么、理由、可接受的代价
- **风险与证据缺口**　安全状态、仍需验证的假设、留到哪一层
- **下一步**　待用户确认的事项或已获确认的下一层

## L1 产品使命与边界 · 2026-12-29 · 已确认

**已核实**　项目契约以通用 ACP 为目标，双语首页以 T3 为首选路径，同时列出 Zed、Neovim、JetBrains。Gemini 负责账号、工具、网络与额度。当前公开边界包括本机运行、已登录且未锁屏、单前台回合、只读数据源与 AX 控制。见 [项目范围](../AGENTS.md#project-scope)、[中文首页](../README.zh-CN.md#why-gemini-task)、[英文首页](../README.md#requirements)。

**演进判断**　v0.1.0 已有多模态、委派会话清理与 T3 提示词压缩。v0.4.0 的 README 功能概览列出权限转发、取消和恢复，v0.4.1 起首页突出 T3 快速上手，跨客户端的最低交互承诺较难辨认。v0.5.x 再次涉及清理并发、提示词压缩、授权及提交恢复。可确认这些能力持续产生维护工作，无法据此判断成本超出收益或功能已失效。见 [v0.1.0](../CHANGELOG.md#v010-2026-12-23)、[v0.5.0](../CHANGELOG.md#v050-2026-12-29)、[v0.5.1](../CHANGELOG.md#v051-2026-12-29)。

**用户确认的四项决定**

1. 通用 ACP 桥接为基础，T3 Code 为第一优先级客户端。
2. 保留核心交互与多模态能力，控制外围功能扩张。
3. 自动删除、批量清理、提示词压缩、自动唤醒列为重点审查对象，暂不决定去留。
4. 安全性、忠实性、低干扰和长期可维护性优先于便利性及功能丰富度。

**留待验证**　L2 评估唤醒与接入体验。L3/L5 评估误删、误授权、重复提交和未知状态。L6 核实客户端支持证据与提示词转换边界。L8 核实实际行为、维护成本及可删除项。本层未确认任何删改或风险接受。

## L2 用户体验与环境影响 · 2026-12-29 · 已确认

**范围**　按基线的双语首页、接入指南和手工配置示例走查用户路径。以下行号对应中英文同名文档。未运行产品、变更权限或验证真实客户端。

| 优先级 | 已核实的指引与缺口 | 已确认的评审方向 |
| --- | --- | --- |
| 高 · 首次验证 | [接入指南](setup.zh-CN.md) 33、87、96–103 行用 `doctor` 验证。其 AX 字段只反映终端，钥匙串检查也不验证回复解密 | 分开说明配置完成、环境检查和实际对话成功。以目标客户端发出一条无副作用的测试消息并收到对应回复作为首次接通的依据 |
| 高 · 授权恢复 | [首页](../README.zh-CN.md#troubleshooting) 102–103 行建议无弹窗时移除旧 T3 项，可能影响另一安装。[指南](setup.zh-CN.md) 92–98、107–126 行未给非 T3 用户独立的钥匙串恢复步骤，通用排障指向会配置 T3 的 `setup` | 先确认宿主、启动状态与目标身份，无法辨认时保留原授权。仅对已确认失效的条目考虑移除。非 T3 用户应能独立恢复或获知明确限制 |
| 中 · 安装、升级与退出 | 首页 33–40、64、87–88 行与指南 31–39、48–52、76–83、107–121 行。安装要求与运行中自动刷新条件不同。默认实例、手工 ID、复用 Gemini CLI 和其他客户端的维护路径未逐一对应 | 保留默认两条命令。按原接入方式说明升级、可能重启的对象与撤销步骤，先恢复客户端配置，再按需移除包。共享授权与个人数据不自动清理 |
| 中 · 环境干扰 | 首页 65–69、89 行说明未锁屏时默认可唤醒，语言切换会修改应用偏好。指南 126–129 行未交代语言恢复与卡住后如何判断是否已提交 | 用户决定保留自动唤醒，沿用默认开启、允许关闭、仅限未锁屏显示器的现有约定，兼顾远程和长任务。提供语言偏好的恢复说明，提交结果未知时避免盲目重发 |

**取舍**　优先简化已有流程，尊重用户正在进行的操作，环境改动应可预期、可恢复。保留唤醒能力不代表已证实关闭后哪些操作会失败。

**待验证**　L3 定义授权、取消及数据保留边界。L5 明确排队、空回复与重复提交的判断依据。L6 核实各客户端独立授权和在线升级前提。L8 验证上述行为以及焦点、窗口、剪贴板、模型和会话在正常结束、中断及用户同时操作时的影响。文档缺口不能证明运行时发生误操作。

## L3 风险与安全目标 · 2026-12-29 · 已确认

**用户补充确认**　回复正文只从只读数据库获取。若对话在入库前就未能发起，数据库可能始终没有本轮记录，允许 AX 只读检查界面控件，辅助判断故障。禁止从 AX 读取回复正文或据此判定任务完成。

**范围**　仅核对安全声明、相关设计决策和已知限制。下表按潜在后果排序，不推断发生频率或认定已出现事故。建议保留[设计红线](../AGENTS.md#design-red-lines)中的只读数据库、单一回复来源、AX 仅作控制、禁止外联与注入等约束，以及[架构边界](architecture.md)第 85 行规定的最小密钥访问范围。

| 风险 | 文档证据与触发条件 | 安全目标与候选措施 |
| --- | --- | --- |
| 误授权 | [架构约定](architecture.md) 97–99、131 行。授权依赖卡片识别，锁屏恢复时需重验。卡片未解决且无进展时，默认 4 秒后可返回 `end_turn` 并附提示 | 只对当前会话、当前请求和用户确认的具体动作与范围放行。信息不全、卡片变化、取消或答复过期均不放行。未解决须让调用方能辨认，避免仅靠阅读提示文字 |
| 误发、串话或重复执行 | [架构约定](architecture.md) 92 行仅保障共享状态目录的进程。[决策 11](decisions.md) 87–91 行承认手动切换窗口仍有竞态。[v0.5.1](../CHANGELOG.md#v051-2026-12-29) 引入特定提交失败后的自动重试 | 发送前确认目标和附件，返回内容前确认归属。不同状态目录共用同一窗口须明确协调前提。可能已经提交时先只读核实，不能排除重复执行就停止重发并告知用户 |
| 误删或误以为已删除 | [架构约定](architecture.md) 93、124–125 行。选择自动删除后，待删记录先隐藏，失败可留待重试。批量清理对有 `closedAt` 的记录豁免年龄限制，`--all` 还涵盖主会话与未标记历史 | 保持默认关闭、无效配置回退关闭、批量默认预览。执行时复核目标、归属、活动状态与授权范围。显式年龄条件应覆盖已关闭记录。区分已关闭、待删除和已证实删除，证据不足时保留记录 |
| 取消或超时后任务仍在执行 | [决策 14](decisions.md) 118–124 行明确停止可能失败，队列仍会释放。授权卡未解决也可能正常结束协议回合 | 分开报告桥接结束与 Gemini 实际结果。无法确认停止时说明仍可能运行，保留关联，避免后续任务误停、重复执行或接收旧回复 |
| 隐私承诺过宽 | [中文首页](../README.zh-CN.md#privacy-and-safety)与[英文首页](../README.md#privacy-and-safety)第 79 行的落盘承诺范围不同。[架构约定](architecture.md) 106–108、123 行说明日志、追踪、诊断包与本地标题各有边界。[安全政策](../SECURITY.md#privacy-when-filing-issues)仍要求公开前脱敏 | 默认诊断只含必要元数据，正文追踪主动开启、可停可清。分别说明会话标题、临时输入、交付文件、诊断包和卸载后的留存。核实异常信息、路径和标题是否带入敏感内容 |

**已确认的五项原则**　保留基础安全红线。授权与破坏性操作须有明确依据。允许报告未知，避免误报成功或盲目重试。自动删除保持默认关闭，继续评估去留。统一判断标准，减少无新增证据的重复防护和补偿。具体措施留待验证。

**文档分歧**　[决策 12、13](decisions.md) 98 与 110 行对权限重置参数的描述有新旧冲突，后续按[接入指南](setup.zh-CN.md) 95 行的无自动重置约定核验。

**留待验证**　L4 定位上述判断由哪一层负责。L5 审查迟到授权、提交重试、未确认停止、恢复与后台删除。L6 核实状态目录差异、客户端结果表达与清理参数。L7 核对风险覆盖，真实授权验证须实际出现权限卡，见[兼容性风险](gemini-compatibility.md#risks)。L8 用实现与离线证据验证，单列真实环境缺口。本层未决定删除功能或新增机制。

## L4 总体架构 · 2026-12-29 · 已确认

**结构判断**　基线目录与[项目契约](../AGENTS.md#8-layer-layout-and-dependency-dag)的八个 Swift 职责区吻合。[架构表](architecture.md) 19–41 行与契约一致，Support、Core 为基础，Driver 依赖 Storage，Adapters 可依赖 Media，两支在 ACP 汇合，CLI 位于入口。两支之间没有直接依赖许可。[决策 7](decisions.md) 55–58 行记录旧结构有七对双向依赖，但用单链表示新结构，容易误读。建议保留分支隔离，以允许依赖表为准。尚未查证实际引用或守卫覆盖。

| 重点 | 设计证据与维护风险 | 责任划分与待验证方向 |
| --- | --- | --- |
| 回合结果与授权 | [架构](architecture.md) 62–65、94–100 行将首条记录超时、进展、授权和结束判断分配给多个参与者。[决策 14](decisions.md) 124 行允许停止失败后释放队列，下一次准入的证据要求不清楚 | Storage 提供可核实的记录及读取状态，Driver 核对界面目标、执行动作并报告结果。ACP 内由回合逻辑统一裁定结果，会话逻辑据此决定能否继续。协议编码和展示保留未知状态。保留动作前的就地复核 |
| 关闭与清理 | [架构](architecture.md) 93、123–126 行。关闭请求会启动后台 CLI，手动清理与后台清理共用会话记录和 Gemini 窗口。静态依赖图无法表达这条进程间约定 | 区分入口各自的候选范围，统一最终删除资格和结果判据。Storage 负责记录一致性，Driver 负责核对并操作目标。先核实是否已经共用规则，再决定是否抽取 |
| 并发隔离 | [决策 11、12](decisions.md) 87–91、98 行。窗口和剪贴板由多个进程共用，锁按状态目录分隔，自定义目录可能使同一窗口受不同锁管理 | 区分同一会话的独占权、共享 UI 的互斥和本地记录的写入保护。明确多实例协作前提，不因都有锁就合并，也不把拿到锁当作目标正确的证据 |
| 客户端与交付 | [决策 4、9、12](decisions.md) 31–34、71–74、98 行和[架构](architecture.md) 23–26、62–65、106–108 行。运行时适配、安装注册、媒体交付、诊断留存有不同变化原因 | Adapters 解释客户端差异，向通用逻辑传递明确含义。T3 安装集成留在包装入口。Core 表达数据，Media 管业务文件，正文追踪的唯一性限定在诊断范围。避免把上层策略放进 Support |

**已确认的六项原则**　保留八层和单向依赖，暂不增减层级。分清 ACP 协议、会话和回合职责。统一业务判断归属，保留就地复核。重新评估自动删除等跨模块功能的成本。按实际共享资源划分并发保护。减少单项行为变更需要理解和修改的模块数。

**留待验证**　L5 追踪旧任务未停、授权变更及恢复与删除竞争。L6 核对多实例前提和包装入口。L7 核对文档一致性，包括[中文架构图](assets/architecture.zh-CN.svg)的“会话状态与历史”与[架构](architecture.md) 11 行不回放历史的歧义。L8 用一次授权规则变化、一次清理策略变化和一次客户端格式变化核实实际改动范围，区分必要协作、重复判断和仅转发的抽象。

## L5 核心流程与恢复 · 2026-12-29 · 已确认

**评审依据**　下表行号分别指[架构文档](architecture.md)和[设计决策](decisions.md)。按设计推演中断场景，未验证实现。建议分开追踪会话归属、Gemini 实际执行状态、客户端已收到的结果。进程退出可以释放锁，无法撤销已发出的操作。恢复会话也不承诺回放历史（架构 11、123）。

| 阶段与中断点 | 已有约定 | 恢复原则与待验证条件 |
| --- | --- | --- |
| 准入、排队时取消 | 架构 92、126，决策 88–91。会话独占覆盖排队，等待授权和读取 DB 不占 UI 锁 | 排队取消后即使取得锁也不发送。尚未提交时不停止其他任务。状态读写失败须明确报告 |
| 已点击发送，绑定未保存或进程退出 | 架构 63–64、95、100、126。提交信号、会话绑定和本轮用户记录分别观察，本地记录原子写入 | 只读核对原目标、发送前基线和本轮记录。能唯一归属才续接，确认未提交才自动重发。新聊天缺少可靠绑定时报告未知，禁止猜选最近会话 |
| 已有首行，尚未完成 | 决策 118–122。空行或纯工具行也能满足首次响应检查。最终状态需确认，重复读取不算进展 | 区分开始响应、有效进展、生成完成与交付完成。末次确认读失败也要有等待上限。交付中断不触发重新生成 |
| 授权等待、锁屏、迟到答复 | 架构 97–99，决策 88。取消、关闭、到期或断连能解除等待，解锁后要求新观察。未解决卡片可返回带提示的 `end_turn` | 请求失效后忽略迟到答复，点击前复核当前请求。已点击但未确认时先查结果，不盲目再点。未解决结果应能被调用方识别 |
| 取消、超时与自然完成相遇 | 架构 94–98，决策 122–124。取消路径对 Stop 去重，Stop 失败后队列仍可释放。日志中 `stopResult=1` 也可能表示已自然结束 | 同一请求只结算一次。复用同一聊天前确认旧轮已结束或能可靠隔离迟到结果。证据不足时暂停受影响的操作，允许无关任务继续 |
| 关闭、删除与恢复相遇 | 架构 93、101、124–126，决策 88、92。待删标记先写入，后台进程后启动。恢复先清标记，删除点击与 DB 确认分开 | 未启动清理时保留可核查记录。恢复先取得使用权时旧清理计划失效。若删除可能已点击，先按原聊天 UUID 复核。清标记、侧栏缺行均不足以证明恢复或删除成功 |

**已确认的六项原则**　区分会话、执行和交付。提交未知时先核实，禁止盲目重发。保留分阶段超时，统一有效进展与重置规则。授权过期后不得复用。取消或超时可释放队列，须隔离旧任务。优先简化已有机制，暂不引入新的持久化机制或统一大状态机。

**计时分歧**　架构 95 写退出授权或用户等待后重启静默计时，决策 122 写暂停。L8 核实纯等待是否保留已用时间、重置时有无可核实的新进展。

**留待验证**　L6 检查客户端能否辨认未知、未解决及交付失败。L7 对照中断场景与验证覆盖。L8 优先核验发送后写入失败、取消后迟到授权、反复等待无进展、旧回复跨轮、交付断连以及后台删除前后崩溃。检查终态次数、实际操作次数、重启后的归属与可恢复性。

## L6 外部依赖与配置 · 2026-12-29 · 已确认

**文档缺陷**　[UI 目录](gemini-ui-catalog.md) 396–415 行可保留为界面结构资料。第 797 行把从 AX 读取回答列为自动化步骤，违反[设计红线](../AGENTS.md#design-red-lines)和[决策 1](decisions.md#1-db-only-reply-path)。L8 核实实际数据路径。

**提交异常的验证重点**　[架构](architecture.md) 95 行已有等待用户记录超时后只读检查控件的设计。[v0.5.1](../CHANGELOG.md#v051-2026-12-29) 还引入新聊天失败卡自动重试。L8 核对能否区分未发起、已发起但写入延迟、读取失败和执行中途失败。复核错误卡是否属于本轮。仅凭无新记录或出现“重试”按钮，不能证明本轮从未执行。沿用 L5 的重发条件。

**证据范围**　[兼容矩阵](gemini-compatibility.md) 11–20、73–96、117–121 行的历史通过记录限于 Gemini `1.159.5.1849` 英文界面的发送、流式、取消后新会话恢复及模型切换。两次授权用例均未触发卡片。中文及旧版矩阵项未测。最近一批桥接基线为 `e62f1de`，不能外推到本次基线或所有客户端。另见[首页](../README.zh-CN.md#requirements)的 macOS 14+ 与 UI 目录 25–28 行所录 Gemini `1.159.4.1815` 最低 macOS 15，须区分桥接构建目标和宿主要求。

| 依赖 | 已核实的约定及缺口 | 边界与待验证方向 |
| --- | --- | --- |
| 账号、数据库、模型 | [数据库手册](gemini-db-schema.md) 67–81 行。账号未知时优先 `user1`，再按目录顺序选择。[决策 6](decisions.md) 47–50 行的模型缓存也依赖解析出的别名和应用版本 | 多库无法确认当前账号时不猜选，不复用可疑缓存。区分可见、可切换和实际选中，保留动态发现，切换失败核实是否已恢复 |
| 授权与完成信号 | 数据库手册 490–496、541–563、691–708 行记录两种授权卡。57 条已标记完整的样本中有 8 条目标仍显示运行或阻塞。[UI 目录](gemini-ui-catalog.md) 488、529–531、798 行主要描述 `f24`，允许范围分单次、当前对话、始终 | 兼容以实际语义为准，保留有真实证据的 `f13` 路径。验证请求仍有效且范围精确对应。关键证据冲突时暂停相关动作，可选展示独立降级并说明缺失 |
| ACP 结果与交付 | [架构](architecture.md) 95、97 行的停滞有结构化错误，授权未解决可能只附文字并返回 `end_turn`。数据库手册 759–763 行以 T3 v0.1.17 的图片限制解释特例 | 核实各客户端能否辨认未知、未授权、交付失败。图片兼容按可用能力复验，原生渲染与本地交付均通过后再评估移除 |
| 客户端识别与提示词 | [配置参考](configuration.md) 48–56 行、决策 9 的 71–74 行和[贡献指南](../CONTRIBUTING.md) 154–157 行。匿名或占位客户端可因环境和元数据改用 T3，默认 `compact` 同时存在 `raw` 模式 | 区分显式覆盖、客户端声明和推断。身份推断不足以授权改写内容。仅裁剪确认的外层封装，保留正文、示例、模式与约束，结构不明确时跳过裁剪 |
| 配置与并发 | 配置参考 9–34 行公开两项，贡献指南 153–181 行另列 29 个内部变量，含测试开关。[接入指南](setup.zh-CN.md) 31、51、69 行的可选 `off` 示例一旦写入 Provider，会覆盖持久配置且重跑保留。状态目录还决定锁的位置 | 沿用自动删除关、自动唤醒开。明确目标进程的有效值和来源，示例省略无须固定的覆盖。核对自定义目录下的锁范围，区分运行、诊断和测试用途 |
| 历史兼容 | 决策 13 第 110 行约定旧安装参数仅过渡一个版本，接入指南 33–35 行仍有旧调用和自定义实例卸载说明。第 83 行的 `--acp` 另有复用注册项的用途 | 旧安装参数到期复审，先保证旧实例能迁移和卸载。为有独立用途的特例分别定义退出条件，避免统一删除 |

**已确认的六项原则**　控制私有格式依赖，核心严格验证，增强能力可独立降级。避免无依据的猜测。按证据保留兼容逻辑并明确退出条件。优先保证内容忠实，评估提示词裁剪和模型探测收益。保持两项公开配置，复审内部开关及覆盖。区分声明支持、结构兼容和实际验证。

**留待验证**　L7 核对兼容记录、发布声明和关键场景的验证覆盖。L8 验证多账号与切换、两类授权及权限范围、延迟完成信号、模型探测回滚、客户端结果和内容保真、配置覆盖与旧参数实际支持。文档计数不能证明实现存在冗余，本层未操作真实 Gemini。

## L7 工程质量与项目维护 · 2026-12-29 · 已确认

**范围**　仅核对测试策略、协作模板、CI、发布和支持文档。基线 21 份已跟踪 Markdown 中提取的 109 处相对文档链接及页内引用未发现目标缺失。未查看测试实现、脚本和发布工作流，未运行产品或核对远端设置。以下缺口限于文档证据。

| 重点 | 已核实的约定与缺口 | 评审方向与待验证项 |
| --- | --- | --- |
| 高风险行为 | [兼容矩阵](gemini-compatibility.md) 90–96、117–121 行。T5 未触发授权，T6 只证实取消后新会话可用。[近期变更](../CHANGELOG.md) 9–29 行涉及重试、授权和后台删除。六项[静态检查](architecture.md) 116–119 行也无法单独证明运行时行为 | 保留离线 CI 和独立实机验证。先核实已有用例，优先补能断言发送、授权、删除次数及目标的离线反例。实机记录对应构建、实际 UI 语言和触发的动作，单列同会话恢复 |
| 贡献与日常 CI | [贡献指南](../CONTRIBUTING.md) 11、119 行与 [PR 模板](../.github/PULL_REQUEST_TEMPLATE.md) 5–9 行对验证范围交代不同。[日常 CI](ci.md) 3–22 行规定完整检查使用 Node 22+ 和已提交 HEAD，自动任务连文档变更也全跑，外部 PR 不自动执行 | PR 模板直接引用完整检查，另记针对性验证。保留受信推送限制，明确外部变更经审查后由谁建立受信 PR、在哪个提交查结果。衡量重复运行成本再决定是否保留仅手动可用的文档跳过逻辑 |
| 发布与恢复 | [日常 CI](ci.md) 48 行及[发布说明](../CONTRIBUTING.md#release-maintenance)描述标签和手动触发、通用二进制、可选签名公证、GitHub Release 与 npm。手动触发的版本来源、发布范围及部分成功后的恢复未写清 | 沿用日常验证和发布分离。明确两种触发方式的产物、版本、签名状态和发布目标。核对已发布结果后再处理失败阶段，避免移动标签或重复发布 |
| 诊断与反馈 | [缺陷模板](../.github/ISSUE_TEMPLATE/bug_report.md) 9–38 行建议上传诊断包，原始 `doctor --json` 未脱敏的提醒只在注释里。[贡献指南](../CONTRIBUTING.md) 48 行另列实机测试归档。[支持页](../SUPPORT.md) 7–9 行接受提问，[模板设置](../.github/ISSUE_TEMPLATE/config.yml)禁用空白 Issue，仅有缺陷与功能请求模板 | 公开反馈先收最少复现信息，按需提供人工复核过的脱敏包。区分原始诊断、可分享内容和实机归档。现有缺陷模板可兼容普通咨询 |
| 文档维护 | [文档索引](README.md) 18 行将配置页称为完整环境变量参考，内部清单实际在贡献指南。CI 37–44 行保留一次性迁移说明。L3–L6 已登记旧权限参数、依赖图、AX 正文指引等分歧 | 每类规则只维护一处现行说明，其他文档引用。历史方案标明适用范围与替代决策，已结束的迁移说明退出日常路径 |

**已确认的六项原则**　按故障风险评价测试价值并控制测试自身复杂度。保持日常 CI 和发布分离，核实重复执行和构建成本。明确产物一致性及部分失败后的恢复。每类规则保留唯一权威说明。精简贡献和反馈流程，守住隐私与可信执行边界。工程设施也要接受精简审查。

**留待验证**　重点查提交未入库及重试次数、取消后同会话迟到回复、过期授权、恢复与删除竞争、多账号和日志脱敏。再对照日常 CI 与发布任务、包内二进制和版本、测试隔离与耗时，区分缺失、重复、仅检查表面成功及确有必要的覆盖。仅做获授权的离线验证，真实环境缺口单列。

## L8 全量实现审计 · 分段顺序已确认

每段独立记录证据、风险与未验证项，按序确认。各段优先核对可能造成不可逆后果的路径。

| 阶段 | 范围 |
| --- | --- |
| L8.1 | 全仓规模、文件分布、依赖关系、复杂度及历史增长基线 |
| L8.2 | Core、Support、配置与基础设施 |
| L8.3 | Storage、数据库、解密读取及 Protobuf |
| L8.4 | Driver、AX 操作、模型与提交逻辑 |
| L8.5 | ACP、回合状态机、授权、取消及恢复 |
| L8.6 | Adapters、提示词压缩、Media |
| L8.7 | CLI、会话清理、安装与卸载 |
| L8.8 | 测试、构建、CI、发布脚本及离线验证 |
| L8.9 | 跨模块重复、失效路径、硬编码及总体实现复核 |

### L8.1 全仓实现基线 · 2026-12-29 · 已确认

**初判**　维护压力集中在发送、授权、失败恢复及清理。保留八层分工，优先追踪同一状态由谁决定、谁执行、谁复核。暂不按文件大小拆分或删除防护。未发现需要重开上层设计的证据。

**口径**　按本地 Git 标签的文件树计物理行，含注释和空行。基线与 `v0.5.1` 同树，共 243 个跟踪文件。237 个文本文件共 113,723 行，另有 6 个文档资源。评审记录未计入。Swift 源码含入口和 Mock，测试脚本含 `scripts/test_*` 及 `scripts/live_e2e/`。其余文本包括构建、CI、发布及仓库管理。历史提交按主线与各自第一父提交的差异计次。

| 快照 | Swift 源码 | Swift 测试 | 测试脚本 | npm 入口与安装 | Markdown | 其余文本 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| v0.1.0 | 31,239 | 30,667 | 7,516 | 69 | 2,636 | 14,641 |
| v0.4.1 | 41,475 | 39,705 | 13,092 | 3,132 | 3,280 | 3,181 |
| v0.5.0 | 44,598 | 43,995 | 13,092 | 3,132 | 3,297 | 3,181 |
| v0.5.1 | 46,316 | 44,659 | 13,092 | 3,132 | 3,343 | 3,181 |

**分布**　从 v0.1.0 到基线，Swift 源码增长 48.3%。`bb5fcd5` 删除 11,918 行旧 inspector，会掩盖全仓其他增长。当前 134 个源码文件中位数 248 行，7 个达到千行。八层按文件数和行数分别为 Driver 33 / 14,302，ACP 18 / 8,873，Storage 25 / 7,941，Support 20 / 5,215，Core 20 / 4,526，CLI 7 / 2,818，Adapters 7 / 2,061，Media 3 / 577。入口另计 3 行。

**近期增长**　从 v0.4.1 到基线，36 个源码文件净增 4,841 行，Driver 与 ACP 合计占 70.4%。仅新增 [超时探测](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+TimeoutProbe.swift) 和 [后台进程启动](../Sources/GeminiTaskACPKit/Support/DetachedProcessLauncher.swift) 两个文件，已有文件贡献 75.4% 的净增量。最大文件 [AcpServer](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift) 共 2,062 行，覆盖协议分发、会话、模型、提示、取消和关闭。Driver 的 `LiveGeminiAXDriver` 扩展分布在 15 个文件，须跨文件核对其共享状态。

**函数复杂度线索**　用 `swiftc -frontend -dump-parse` 逐文件统计显式函数和初始化器的首尾跨度，含内部局部声明。v0.1.0、v0.4.1、基线达到 200 行的分别有 6、10、12 个，达到 300 行的有 3、3、7 个。下表数字用于选取复核样本，不能代表独立执行路径数或缺陷数。

| 基线定位 | v0.4.1 → 基线 | 后续验证 |
| --- | ---: | --- |
| [TurnExecutor.runTurn](../Sources/GeminiTaskACPKit/ACP/TurnExecutor.swift) 150–837 行 | 573 → 688 | L8.5 轮询、超时、取消、终态的优先顺序 |
| [submitImpl](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Submit.swift) 6–396 行 | 243 → 391 | L8.4 发送、绑定、失败重试的动作次数及依据 |
| [handleApprovalPoll](../Sources/GeminiTaskACPKit/ACP/TurnPermissionFlow.swift) 174–538 行 | 234 → 365 | L8.5 等待、重新核对授权目标与点击后的收敛 |
| [提交协调器 submit](../Sources/GeminiTaskACPKit/ACP/TurnSubmissionCoordinator.swift) 38–343 行 | 244 → 306 | L8.4–6 区分提交结果、诊断和持久化职责 |
| [消息解码 decode](../Sources/GeminiTaskACPKit/Storage/ChatMessageProto.swift) 109–413 行 | 305 → 305 | L8.3 核对格式风险。自 v0.1.0 跨度稳定，无法据此认定迭代膨胀 |

**改动波及范围**　v0.1.0 后 21 次主线源码变更有 10 次修改提交协调器。v0.4.1 后为 6 次中的 5 次，涉及超时、清理、提示词处理、诊断与重试。核对以下三次代表性变更。共同修改只能定位协作边界，仍需查明是否有重复决策。

- `c57d90c` 授权重新核对及清理并发共改 6 个源码、7 个测试文件。授权子集跨 ACP 与 Driver，另含 CLI 清理，未同步 UI 目录。L8.4 核实匹配规则和文档的具体差异。
- `ba95949` 后台清理和锁改 15 个源码、2 个测试及 2 个文档文件，涉及 ACP、CLI、Driver、Storage、Support。L8.2、L8.5、L8.7 串联验证锁、恢复与最终删除资格。
- `e269bd1` 客户端格式改 4 个源码、2 个测试文件，涉及 Adapters、ACP、Support。适配器本身增 324 删 245 行，净增仅 79 行。ACP 同步接收并记录跳过原因，L8.6 核实通用层是否承担特定客户端决策。

**依赖与测试**　[依赖检查](../scripts/check_architecture_dag.py)通过，扫描 133 个分层文件和 340 个符号，观察到允许的 24 条边中的 23 条，未观察到 CLI 直连 Media。[六项设计守卫](../scripts/check_design_guards.py)覆盖 134 个文件，未报违规。词法检查会跳过字符串插值中的引用，无法证明运行时隔离。按相同去注释与字符串规则，Support 外 35 个文件引用 [RuntimeConfig](../Sources/GeminiTaskACPKit/Support/RuntimeConfig.swift)，其中 9 个只调用字符串清洗。L8.2 区分配置依赖与工具复用。

Swift 测试 41 个文件中有 14 个达到千行。v0.4.1 后净增 4,954 行，其中 [TimeoutDiagnosticsTests](../Tests/geminiTaskACPTests/TimeoutDiagnosticsTests.swift) 占 3,496 行，涵盖超时、授权与重试。13 个测试文件中有 69 处直接声明遵循 `AgentDriver` 的类型或扩展。L8.8 检查重复桩件和故障断言，保留场景差异。本段未运行完整测试、实机或性能测量，尚无运行时结论。

### L8.2 Core、Support、配置与基础设施 · 2026-12-29 · 已确认

**L3 已重新确认 · 日志归档误删**　高优先级缺陷，已在临时目录复现。只将 `GEMINI_TASK_ACP_LOG` 指向共享目录内的 `custom.log`，未传 `LOG_DIR`。预置相邻 `turns/`，内有 30 个无关的 `000_other_01.log` 至 `000_other_30.log`。调用一次 `TurnLog.begin` 后，无关文件只剩 29 个，另有 1 个新归档。预置目录权限由 0755 变为 0700。不需要触发会话删除，也不涉及 Gemini 真实数据。

[TurnLog](../Sources/GeminiTaskACPKit/Support/TurnLog.swift) 36–45、105–128 行将单文件父目录当作归档根。299–304 行与 [BridgeLogStore](../Sources/GeminiTaskACPKit/Support/BridgeLogStore.swift) 249–260 行收紧已有归档目录权限。425–470 行把所有普通 `.log` 文件按名称排序，只保留最后 30 个。[现有测试](../Tests/geminiTaskACPTests/TurnLogTests.swift) 135–183 行验证符号链接及显式分开配置目录的情况。L3 要求破坏性操作有明确依据。已确认仅允许清理能确定属于本项目的归档，无法确认归属时保留文件及原目录权限。单文件覆盖仅影响指定文件。验收应覆盖混合目录、旧版归档、符号链接和正常轮转。

**配置和日志**　以下为基线代码在隔离目录中的离线结果。

- [配置查询](../Sources/GeminiTaskACPKit/CLI/ConfigCommand.swift) 49–75 行和 [UserConfig](../Sources/GeminiTaskACPKit/Support/UserConfig.swift) 300–314 行返回原值。[RuntimeConfig](../Sources/GeminiTaskACPKit/Support/RuntimeConfig.swift) 152–165、205–230 行另行解析。文件关闭唤醒、两个环境变量均为 `typo` 时，查询均显示 `typo`，运行时唤醒为开、自动删除为关。默认策略不变，建议统一解析并区分来源、无效输入与生效值。
- `UserConfig` 128、217–269 行仅在读取限制 64 KiB。合法的 65,519 字节合成配置含长扩展字段，更新删除策略后成功写出 65,548 字节，严格回读失败。写入前应验证最终大小并保留旧文件。
- `RuntimeConfig` 22–47、108–126 行接受 `inf` 作为整轮、错误等待及两项数据库稳定时间。[提交协调器](../Sources/GeminiTaskACPKit/ACP/TurnSubmissionCoordinator.swift) 73–86 行在调用发送前传给 `TurnLog.begin` 的两项稳定时间会经 `TurnLog` 503–505 行直接转成整数。已验证 `inf`、`1e100` 进入整数分支且超出可表示范围，存在崩溃风险。未触发真实发送。同样的范围问题见 [清理年龄](../Sources/GeminiTaskACPKit/CLI/GCChatsCommand.swift) 411、450 行及 [辅助功能结果](../Sources/GeminiTaskACPKit/Support/AccessibilityPromptRequest.swift) 234–263 行。后者接受版本号 1.5 和时间戳 `1e100`，而 [宿主快照](../Sources/GeminiTaskACPKit/Core/EnvironmentReport.swift) 90 行直接转整数。
- 两个独立 `TurnLog` 实例共享路径，第二轮开始后第一轮继续写事件，最新日志混入第一轮事件。已复现交错写入，尚未验证真实跨进程发生频率。

**同一配置的连带影响**　单设 `GEMINI_TASK_ACP_LOG` 也会改变 [BridgeLogStore](../Sources/GeminiTaskACPKit/Support/BridgeLogStore.swift) 36–46 行和 [TurnTrace](../Sources/GeminiTaskACPKit/ACP/TurnTrace.swift) 546–565 行的默认根目录。L8.5、L8.7 核对追踪及诊断包，防止只改一处。Swift 中另见未列入贡献指南的 `GEMINI_TASK_ACP_MOCK_AX_BARRIER`，仅见于 Mock 和对应测试，不扩大公开配置。

**Core 的正确性与保真**

| 重点 | 已复现的行为 | 风险与后续核对 |
| --- | --- | --- |
| 高 · 流式正文 | [StreamingDiff](../Sources/GeminiTaskACPKit/Core/StreamingDiff.swift) 326–408、440–506 行及 [TurnEngine](../Sources/GeminiTaskACPKit/ACP/TurnEngine.swift) 136–166、824–835 行。先发 `Limit: 20` 和两行稳定文本，再将首行改为 `Limit: 10` 并追加结尾。通用和 T3 两种展示器拼接后仍为 20，内部已记为 10，最终均可返回 `end_turn`。纯追加对照一致。[现有测试](../Tests/geminiTaskACPTests/StreamingDiffTests.swift) 839–900 行明确要求重同步时保留旧前文 | 无重复和内容正确是两个独立条件。建议分开记录已发文本与最新数据库文本，实质改写不能静默忽略。L8.5–6 评估追加式客户端如何明确更正，不重发提示词 |
| 持续缩短与思考文本 | 同文件 85–169、331–343 行。上例若最终只剩首行，连续 7 次相同完成样本仍当作瞬时截断并要求对齐。另将思考标题和末行同时更新，生成的后缀拼在新标题上，和内部历史不一致 | L8.5 确认恢复或停滞路径，不据有限轮询推断无限等待。L8.6 核实消息分组。保留短暂抖动保护，区分稳定修订 |
| 高 · 授权信息 | [ApprovalRequest](../Sources/GeminiTaskACPKit/Core/ApprovalRequest.swift) 109–161 行。未整体包裹的命令末尾反引号被移除，描述仍保留原行。只改 `warningText` 生成的请求仍相等。[权限请求](../Sources/GeminiTaskACPKit/ACP/TurnPermissionFlow.swift) 75–88 行使用该结构 | 保留原始动作和警告，显示清洗与身份判定分开。L8.3–5 串联卡片解码、权限请求、再验证与点击。合成 f13 按钮额外字段 12 和无动作字段在 [解码](../Sources/GeminiTaskACPKit/Storage/ChatMessageProto+MessageTree.swift) 169–179、322–344 行不可区分，均落入普通任务语义。未证实该字段在真实版本表示新动作，未证实误授权 |
| 文档版本 | [DecodedArtifactMerger](../Sources/GeminiTaskACPKit/Core/DecodedArtifactMerger.swift) 51–132 行。同标题无 ID 空壳在完整文档前后分别得到两件和一件。同 ID 较长新稿含代码围栏时固定减分 100,000，测试仍保留旧草稿 | 区分同一帧的多种表示与跨帧更新，优先看稳定标识和版本依据。L8.6 查最终交付及 [图片去重](../Sources/GeminiTaskACPKit/Core/DecodedImageMerger.swift) 83–108 行同 URL 不同记录的语义 |
| 工具调用 | [DecodedToolCallMerger](../Sources/GeminiTaskACPKit/Core/DecodedToolCallMerger.swift) 99–146、166–222、295–335 行。1,100 个不同调用共享执行号，输出上限 1,024，别名和归属仍各 1,100。工具 `delete_file` 带 `delete catalog.json` 因命中子串 `cat` 被标成读取 | 控制索引规模并传递截断状态，呈现优先用明确工具名。分类未证明影响授权。L8.5 对照 [TurnEngine](../Sources/GeminiTaskACPKit/ACP/TurnEngine.swift) 437–545 行重复的身份合并规则，保留各自的生命周期 |

**Support 的隔离与恢复**

- [AXProcessLock](../Sources/GeminiTaskACPKit/Support/AXProcessLock.swift) 130–155、214–221、664–671 行只验证文件类型与所有者。隔离测试预置指向同一用户合成文件的硬链接后，获取锁时诊断写入会截断该文件。未见正常路径创建这种链接。复用 [会话租约](../Sources/GeminiTaskACPKit/Support/SessionTurnLease.swift) 166–224 行的单链接与身份检查思路，二者仍分开持锁。另在延迟回调的合成争用中，10 ms 预算在约 48 ms 仍可获锁。L8.4–5 核对动作前的剩余预算及取消复核，未证实过期执行。
- [PathCanonicalizer](../Sources/GeminiTaskACPKit/Support/PathCanonicalizer.swift) 5–34 行。链接指向别处的子目录时，`link/../new` 在目标创建前后解析结果不同。尾随空格路径也可能合并。L8.4–5 追踪工作目录及授权匹配，不用有歧义的规范化结果直接判同。
- 保留会话租约、共享窗口互斥与后台启动隔离。[DetachedProcessLauncher](../Sources/GeminiTaskACPKit/Support/DetachedProcessLauncher.swift) 57–78、124–168 行，临时子进程验证了独立会话、标准流重定向、额外描述符关闭与退出回收。未验证真实后台清理。

**精简方向**　[终态映射](../Sources/GeminiTaskACPKit/Core/TurnTerminalOutcome.swift) 12–35 行对任意未知原因默认返回完成和 `end_turn`，合成调用可复现，尚无实际未知输入证据。建议内部改为穷举原因，保留协议输出。将 [模型菜单文案解析](../Sources/GeminiTaskACPKit/Core/ModelNameNormalizer.swift) 97–138 行与 Driver 选择器一起维护。区分 [兼容版本范围](../Sources/GeminiTaskACPKit/Core/GeminiCompatibilityBaseline.swift) 与实机通过记录。[漂移提示](../Sources/GeminiTaskACPKit/Core/GeminiRuntimeDriftHint.swift) 15–105 行优先使用错误类型，减少对英文句子的依赖。源码与测试搜索只见声明的 `toolCallFallbackID`、`isAmbiguousSharedExecStub`、`parseTicketPID` 及仅写入的 `hasEmittedAny` 列为精简候选。未按文件长度建议拆层。

**验证范围**　临时编译基线源码及测试，分两次运行 11 个相关测试组均通过，涵盖流式差异、Markdown、终态、双语、辅助功能请求、环境版本、配置与诊断、两类日志、授权卡及富媒体。另用合成样例验证上述边界。未跑全套、实机、真实客户端或发布流程。未改运行时代码。

**已确认的六项原则**　内容准确性优先于去重。授权信息完整保留，显示处理不得改变动作语义。配置解析和业务判断保持单一权威来源。特殊评分、阈值及兼容逻辑须有依据。保留必要隔离，精简重复判断和无用状态。测试验证最终交付结果。

### L8.3 Storage、数据库读取与 Protobuf · 2026-12-29 至 30 日 · 已确认

**结论**　优先修复同一目标由不同入口选出不同结果、跨次读取混用数据，以及部分内容掩盖失败。每次操作都要能回答读的是哪个库、哪一轮、哪张卡，以及证据是否完整。保留必要隔离，减少各入口自行猜测和补救。

**已确认的三项高优先级归属缺陷**　基线 `0099afb`。以下为临时编译项目源码、注入虚拟目录或合成记录的结果。未读取真实会话、数据库或钥匙串，未操作 Gemini。没有证据表明真实用户已发生串话、跨账号读取或误授权。

- **L5 新聊天绑定**　[常规与末次探测](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+NewChatBinding.swift) 311–345、600–626 行。常规轮询禁用歧义回退，超时末次检查开启回退且跳过侧栏。[选择逻辑](../Sources/GeminiTaskACPKit/Storage/NewChatBindingSupport.swift) 75–135、287–309 行。发送前最大消息主键为 200，两个新聊天 A、B 分别有同一时间的用户行 201、202，无预热目标或选中证据。仅切换回退标志，结果从无选择变为 B，且 B 被判为有用户行。[提交方](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Submit.swift) 231–274 行据此记录基线、更新选择并返回 UUID。[现有并发用例](../Tests/geminiTaskACPTests/NewChatBindingTests.swift) 516–559 行只覆盖关闭回退。
- **L3 授权卡归属**　合成阻塞消息从解码经过快照合并到 [DBTurnCoordinator](../Sources/GeminiTaskACPKit/Storage/DBTurnCoordinator.swift) 111–125 行。A、B、同 ID 更新后的 A′ 同行时返回 B，分三行返回 A′。[卡片去重](../Sources/GeminiTaskACPKit/Storage/ChatMessageProto.swift) 415–431 行原位替换，后续按末项取卡。另一组旧 f24 后跟无法生成普通授权卡的 f13，同行时旧卡仍成为候选，分两行时无候选。[同行解析](../Sources/GeminiTaskACPKit/Storage/ChatMessageProto+MessageTree.swift) 35–63、161–167 行与[跨行合并](../Sources/GeminiTaskACPKit/Storage/DBReplySnapshotCombiner.swift) 164–187 行规则不一致。[现有测试](../Tests/geminiTaskACPTests/DBConsentCardTests.swift) 1264 行起覆盖跨行情形。尚未查证实际点击前是否另有复核。
- **L6 多账号选择**　[AccountResolver](../Sources/GeminiTaskACPKit/Storage/AccountResolver.swift) 89–123 行在无账号信息时从两个候选库选 `user1`，其不存在时从 `user2`、`user3` 选 `user2`，两次来源均标为 `fallback-preferred-user1`。[持久读取器](../Sources/GeminiTaskACPKit/Storage/WALEventSignal.swift) 22–25、62–86 行默认使用该路径，缓存解析结果 15 秒。L6 已知的文档回退在实现中得到验证。

**已确认的边界**　需要唯一归属证据才能选定目标。多库账号不明时不按名字推定。新聊天超时仍有多个候选时保留“可能已发送，归属未确认”，不绑定、不重发。授权卡存在歧义或最新状态无法解释时不沿用旧卡。允许只读核实，不放宽正文来源约束。

**同一归属原则下的会话文件缺陷**　2026-12-30，使用原 [SessionStore](../Sources/GeminiTaskACPKit/Storage/SessionStore.swift) 与临时依赖桩，未访问真实会话。

- **高 · 同 ID 多条绑定**　220–226、278–287、345–358、449–468、510–520 行。两条记录的会话 ID 相同，聊天分别为 A、B。严格整表读取拒绝，单条读取却按文件顺序取首条。[提交前读取](../Sources/GeminiTaskACPKit/ACP/TurnSubmissionCoordinator.swift) 50 行也用后者。删除首条返回写入成功，保留下来的另一条重新成为严格读取认可的唯一绑定。首条为空壳时也能复现。建议按 ID 隔离冲突，拒绝该 ID 的选取、修改及删除，保留无关记录可用性。尚未发现正常写入会生成重复 ID。
- **删除资格待追踪**　4–24、43–45、569–579 行。Storage 直接识别 T3 线程前缀。合成记录同时带主会话标记与委派前缀时，严格读取通过且委派删除策略返回允许。L8.5–7 核对身份来源和执行前复查。未执行删除。
- **中 · 锁等待**　295–300、326–331、345–350、478–496 行。写入持实例锁阻塞等待文件锁，无超时。另持文件锁约 1.2 秒时，晚 200 毫秒发起的同实例读取仍等约 1 秒，独立实例可读。未证明存在死锁。保留写失败回滚和跨实例合并，补测锁长时间不释放。[现有回归](../Tests/geminiTaskACPTests/BridgeLogTests.swift) 392–513 行。

**已确认的高优先级缺陷 · L3、L5 部分结果掩盖失败**　[字段说明](gemini-db-schema.md) 689–697 行将完成和失败分列。合成已解码消息经[完成判定](../Sources/GeminiTaskACPKit/Storage/ChatMessageProtoModels.swift) 288–329 行、[跨行合并](../Sources/GeminiTaskACPKit/Storage/DBReplySnapshotCombiner.swift) 90–106、129–135 行、[错误传递](../Sources/GeminiTaskACPKit/Storage/DBTurnCoordinator.swift) 99–110 行到[二次确认](../Sources/GeminiTaskACPKit/ACP/TurnEngine.swift) 172–185、920–942 行。保持 f32 完成及 f9 不可重试失败不变，空正文有错误，加入四个字符后错误消失，结果为正常完成、`end_turn`。前行有正文而末行空且失败，或带正文且 f41 为 `responseFailed`、f9 已送达，也可正常结束。图片会走同一抑制错误的条件，仅静态核对。[现有测试](../Tests/geminiTaskACPTests/DBReplySourceTests.swift) 1137–1196 行覆盖两种空正文场景。真实字段组合频率及客户端表现未知。已确认保留已收到的正文或图片，有明确失败依据时报告失败，完成与失败证据冲突且无法裁决时报告未知。回归测试需区分早期失败后已恢复的情况。

**读取窗口**　[消息查询](../Sources/GeminiTaskACPKit/Storage/ChatStoreMessageQuery.swift) 87–119、151–158、178–210 行与[解码入口](../Sources/GeminiTaskACPKit/Storage/ChatMessageDecryptor.swift) 60–82、129–169 行。合成库中 33 条用户行只取第 2–33 条，129 条非空助手行加第 130 条空载荷，列表取第 2–129 条，最新元数据却指向 130。先限量再配对，未报告窗口外仍有记录。需验证跨页和末行尚未写完时的完整性，未证实正常回合丢失内容。

**高优先级 · 读库期间目标发生变化**

- [持久连接](../Sources/GeminiTaskACPKit/Storage/WALEventSignal.swift) 22–86 行。合成库 A、B 均可读，路径提供方改为 B 后立即读仍得 A，强制刷新后才读到 B。默认缓存 15 秒。反过来，在 B 的读取回调抛出非暂时性错误并切换路径时，回调在 A 重跑并成功返回。错误分类只影响是否等待 20 毫秒。建议把本轮目标库与发送前基线一同确认，重开连接时复核身份，限制重试范围。路径缓存期限不能证明账号仍有效。
- [图片索引](../Sources/GeminiTaskACPKit/Storage/ConversationImageIndex.swift) 91–146 行分两次取得读取器。在中间回调切库，两个库主键相同、聊天和消息不同，解码回调同时收到 A 的元数据和 B 的行。实验在回调处停止。[缓存失效](../Sources/GeminiTaskACPKit/Storage/ChatMessageDecryptor.swift) 372–395、479–497 行位于第二次读取前。另在同一库、同一次读取器回调内插入外部提交，前后读到的行版本不同。实例锁无法保证跨查询快照一致。建议一次取得同一快照的必要数据及库代次，解码放在读取结束后，结果不一致时丢弃整批。未证实实际跨库交付。
- [侧栏查询](../Sources/GeminiTaskACPKit/Storage/ChatStoreSidebarQuery.swift) 111–186、295–310 行。复用[碰撞用例](../Tests/geminiTaskACPTests/SidebarLocateTests.swift) 81–104 行的标识关系，让别名命中的记录排在前面。查询同一个 `c_primary`，单查优先精确 UUID，批查取首条得到 `c_collision`。[新聊天绑定](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+NewChatBinding.swift) 639–677 行使用批查。统一解析优先级，来源不明且无法唯一判定时不选取。

**高优先级 · 授权信息可能缺失或过期**

- [消息树](../Sources/GeminiTaskACPKit/Storage/ChatMessageProto.swift) 12–33、104–107、225–257 行和[块解析](../Sources/GeminiTaskACPKit/Storage/ChatMessageProto+MessageTree.swift) 4、29–37 行。仅将 f13 授权标记从第 64 棵树移到第 65 棵，或从同一树第 4096 块移到第 4097 块，均从可见变为不可见，顶层截断标志仍为假。嵌套 16,385 个字段只访问 16,384 个，解析返回成功。[现有测试](../Tests/geminiTaskACPTests/ArgoCryptTests.swift) 1323 行验证的是顶层字段预算。保留资源上限，将控制信息不完整显式传给调用方，不能据此认定已无授权等待。
- [读取故障处理](../Sources/GeminiTaskACPKit/Storage/DBTurnCoordinator.swift) 128–145、184–238、334–358 行。先读到卡片，后续无新行、短暂错误、超出宽限期及硬错误均可携带旧授权请求，后两者同时带错误。保留已展示内容及防重复提示的状态，执行资格须由当前观察确认。[已有测试](../Tests/geminiTaskACPTests/DBReplySourceTests.swift) 2842、3151 行关注跨空读保留及不重复询问。L8.4–5 核对再验证、点击与取消，未证明旧卡实际获准。

**保留与精简**

- 保留[只读打开](../Sources/GeminiTaskACPKit/Storage/SQLiteSupport.swift) 22–60 行，实测 `query_only=1`、忙等待 1000 毫秒。保留[文件监听](../Sources/GeminiTaskACPKit/Storage/SQLiteSupport.swift) 173–258 行与有界复查，模拟 WAL 文件在监听就绪后创建、改写、删除和重建均能唤醒，刚注册即写可能漏掉首次通知。事件只提示重读。保留[钥匙串](../Sources/GeminiTaskACPKit/Storage/ArgoKeystore.swift) 188–248、264–314 行区分无交互探测、显式加载与失败处理，以及[解码错误分类](../Sources/GeminiTaskACPKit/Storage/ChatMessageDecryptor.swift) 505–524 行。
- [解码缓存](../Sources/GeminiTaskACPKit/Storage/ChatDecryptRowCache.swift) 44–58、91–101 行按首次插入顺序淘汰，命中未刷新次序。[手册](gemini-db-schema.md) 125 行写 LRU 和严格 UUID 相等，实际仅两侧 UUID 均有值才检查不等。配对 UUID 和时间戳缺失也不能证明是本轮回复。保留代次失效与容量上限，明确缺字段的处理。当前命中缓存前已逐行取出载荷，图片索引还遍历全会话，优化前先测长对话查询次数及内存。
- 将仅测试使用的 [加密样本构造](../Sources/GeminiTaskACPKit/Storage/ArgoCrypt.swift) 189 行、[钥匙串样本构造](../Sources/GeminiTaskACPKit/Storage/ArgoKeystore.swift) 502–539 行和[写入辅助](../Sources/GeminiTaskACPKit/Storage/ProtobufWireReader.swift) 92 行起移到测试侧作为精简候选。源码与测试只见 `SessionStore.allFresh()` 声明。两处 60 秒回填容差使用不同时间基准，应分别说明依据。[标题解析](../Sources/GeminiTaskACPKit/Storage/ChatInfoProto.swift) 8–15 行未补上切片起点，同一字节序列换成非零起点切片可读出不同结果，未发现现有调用传入该类切片。

**验证范围**　基线临时副本的 ArgoCrypt、ArgoKeystore、ChatStoreReader、SidebarLocate、DBReplySource、NewChatBinding、DBConsentCard、RichMediaAndGuard、BridgeLog 九组测试及仓库依赖图、设计守卫检查通过。补充用例独立运行。未运行全套、实机或真实客户端，未改产品代码。

**已确认**　优先统一目标选择、读取一致性和失败判定，保留只读、资源上限及必要缓存，精简重复规则和测试辅助。L8.4 追踪所选聊天、账号、授权卡和附件在动作前如何复核，以及重试是否会重复提交。

### L8.4 Driver、AX 操作、模型与提交 · 2026-12-30 · 已确认 · GPT

**L3、L5 已确认的三条动作边界**　动作前须能唯一核实目标及权限范围。上次操作可能已生效时只读核实，不能排除已执行就不再点击。附件与剪贴板归属不明时不发送、不交付、不覆盖。保留 AX 对异常控件的只读诊断和已确认的自动唤醒策略。

**高优先级缺陷 · 授权范围与删除目标**

- [协议选项](../Sources/GeminiTaskACPKit/ACP/PermissionRequestOptions.swift) 4–29 行仅允许单次决定。[按钮目录](../Sources/GeminiTaskACPKit/Driver/GeminiUICatalog.swift) 18–26、366–379 行及[卡片匹配](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ToolCard.swift) 103–152、183–231、900–917、1155–1167 行。合成单次授权在仅有“始终允许”或“在此对话中允许”及取消时仍选中扩大范围的按钮。同标题不同目标的两张 f13 卡，期望 A，选中位置靠下的 B，返回目标仍为 A。另在 1204–1227 行及目录 284–303 行，重复命令行和首个 Command 标签前的内容可被丢弃。
- [点击与二次弹窗](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ToolCard.swift) 456–539、780–833 行。期望文件夹 A，新弹窗指向 B，模拟 Allow 仍被按下。按钮持续返回 `cannotComplete` 时，快速返回的桩在约一秒内收到 18–19 次尝试。另在弹窗快照时模拟切换聊天，原按钮仍收到点击。[锁前重读](../Sources/GeminiTaskACPKit/ACP/TurnPermissionFlow.swift) 997–1027 行能挡住 L8.3 的旧快照直接放行，无法排除锁内变化、范围差异和匹配歧义。
- [删除](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Delete.swift) 477–483、516–580、630–666、736–774 行。为兼容迟到菜单，基线排除了含删除项的已有菜单。目标行打开菜单失败，另一窗口预存的菜单被选中，随后在该窗口生成的确认框也收到点击并返回 `confirmClicked`。391–408 行仍查原聊天数据库，无法撤回误点。未验证真实删除。

**高优先级缺陷 · 提交和停止**

- [发送点击](../Sources/GeminiTaskACPKit/Driver/SendCoordinators.swift) 432–447 行及[发送入口](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ComposerSend.swift) 178–235 行。注入首次成功只点一次，首次返回 `cannotComplete` 或 `failure` 且按钮可刷新均点两次，中间未核实是否已提交。两者被 [AX 封装](../Sources/GeminiTaskACPKit/Driver/AXPrimitives.swift) 281–284、299–302 行视为超时。两次均失败时 [DriverError](../Sources/GeminiTaskACPKit/Core/DriverModels.swift) 200–203 行默认 `maybeSent=false`。发送前有最长数秒等候，写入、刷新和点击未接收取消回调，最后只验侧栏。
- [新任务过渡](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Session.swift) 594–614 行和[发送校验](../Sources/GeminiTaskACPKit/Driver/SendCoordinators.swift) 390–418、478–530 行。换输入框但仍选中旧聊天可通过。初始选中 A、当前不可读也放行。另在发送前快照为空、初始 A、当前 B 或侧栏不可读且只有两行时，零新增用户行、无 Stop、有失败卡和可用重试按钮等条件允许自动重试，也可判为明确失败。[重试路径](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+NewChatBinding.swift) 429–469、523–555 行即使按键报错也记为已点击。这些证据不足以证明本轮未执行。
- [跟进基线](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Observation.swift) 88–130 行、[用户行确认](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+NewChatBinding.swift) 54–79 行。先放入十秒前的旧行 11，上一轮发送前游标为 10。模拟本轮采样时库不可用，停止基线无效，回复基线仍有效。恢复原库后零新增，旧行即被判断为本轮用户行。[提交](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Submit.swift) 293–331 行未因采样失败中止。
- [停止校验](../Sources/GeminiTaskACPKit/Driver/StopConversationCoordinator.swift) 12–19 行和跟进发送都接受另一聊天精确 UUID 与目标别名碰撞的选中项。双选时读取顺序影响结果。[停止入口](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver.swift) 317–336 行在获得 UI 锁前检查轮次。[点击后确认](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ElementCache.swift) 7–24 行在模拟切换到无 Stop 的其他视图后返回成功，原目标仍显示 Stop。

**高优先级缺陷 · 剪贴板与附件**

- [输入](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ImageInput.swift) 107–143、245–273、362–376 行。写入本轮文件后，模拟粘贴前外部更换文件，附件计数增加即判成功。之后用户又添附件，错误清理移除了用户新增项。[提交](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Submit.swift) 72–120、297–340 行贴图后有取消检查，但抛出点在清理范围外。
- [导出](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ImageExport.swift) 279–287、314–349、713–802 行。模拟另一个应用恰好复制一次有效图片，AX 操作无论成功或报错，都将外来图片当成本轮图片返回并恢复旧剪贴板。两次外部写入则均未交付或覆盖。计数只能说明变化，不能证明来源。另在 99–133 行，两条助手行共一图，AX 唯一图片从目标行移至另一行时，仍按全会话索引选中。

**阶段验证**　基线 `0099afb` 临时副本。整组通过 FocusGuard、FolderAuth、SidebarLocate、NewChatBinding、DBConsentCard、ImageInputAndPromptGuard、ReduceAXOperations、AXSelfHeal、GeminiUICatalogBilingual、ModelPickerCache。另以原判定函数、合成 SQLite、虚拟 AX 树和剪贴板桩核对上述路径。未操作真实 Gemini、系统剪贴板或用户会话，未证实实际误发、误授权、误删或错误交付。未改产品代码。

**模型发现、选择与恢复**

- **高 · 错认选中模型**　[模型目录](../Sources/GeminiTaskACPKit/Driver/ModelCatalog.swift) 106–139、215–224 行按完整名称区分选项，切换时却允许双向子串匹配。合成列表同时有 Neon 与 Neon 2，当前 Neon，请求 Neon 2，[主动选择](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Session.swift) 733–805 行零次切换即返回成功。应统一规范化后精确匹配，只有已验证的别名例外。未证实真实模型名有此冲突。
- **中 · 失败后状态未核实**　保留原函数，用预设序列模拟界面读写。Neon 切到 Helium 后下一步读不到结果，主动选择报告目标不可用并停在 Helium，[被动探测](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ModelPicker.swift) 464–555 行在同样输入下尝试回退，模拟成功回到 Neon。目标在第九步也被主动选择的八步上限判为不可用。保留有界探测与 Auto 跳过机制，区分未找到、读失败、预算耗尽与已确认不可用。按[决策 6](decisions.md) 47–50 行，起始模型不在可达循环中时允许记录可达列表，实际模型可能已变，应明确报告恢复结果，用户已接管时停止补偿。
- **高 · 缓存失效范围过大**　[失效入口](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ModelPicker.swift) 235–277、317–341 行和[磁盘缓存](../Sources/GeminiTaskACPKit/Driver/ModelPickerCache.swift) 36–79、176–178 行。临时状态目录下用账号 A 执行保留新鲜循环的失效操作，账号 B 刚保存的有效文件仍被移除。缓存路径恰为同名目录时，目录内的无关样本文件也被删除。沿用 L8.2 归属边界，只处理已验证属于当前范围的缓存普通文件。另在同账号、禁止探测时，超过 24 小时的内存项仍可作为回退返回，换账号则未返回。建议标明过期状态，不能以此证明模型可用。

**窗口、取消与用户环境**

- **高 · 旧窗口和控件复用**　[获锁后失效](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver.swift) 417–474 行只清当前选择和模型名。[窗口与容器](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ElementCache.swift) 89–133 行在同一进程旧窗口 A 仍有尺寸、主窗口已换 B 时仍取 A。[缓存按钮校验](../Sources/GeminiTaskACPKit/Driver/CachedAXValidation.swift) 100–131 行只验证存活和祖先。合成按钮原位置和祖先不变，标识从 Send 改为 Stop，仍通过[点击前检查](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ComposerSend.swift) 176–205 行。保留缓存与慢操作恢复，动作前核对当前窗口、控件角色和动作。[侧栏恢复](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Sidebar.swift) 81–112、384–389 行可能在跟进或停止复核前重新折叠，实机待验。
- **高 · 取消检查与动作分离**　进程锁到手后还要等串行队列。占用队列 50 毫秒、10 毫秒时取消，模拟可在已取消状态进入闭包。提交和主授权入口另有复核，未由此证明过期放行。[二次弹窗](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ToolCard.swift) 780–825 行在查找按钮期间取消，文件夹同意未按，拒绝和意外弹窗取消仍各按一次。[复制重试](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ImageExport.swift) 325–338 行在末次读取期间取消且超出期限仍触发第二次复制。L8.5 区分取消交付与停止外部操作。
- **中 · 焦点和目录**　[焦点恢复](../Sources/GeminiTaskACPKit/Driver/FocusGuard.swift) 109–133、299–335 行在模拟用户主动切到 Gemini 时会激活旧应用并恢复隐藏，二次激活前也可能已有第三应用接管。[新任务清理](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Session.swift) 696–710 行先清空输入区引用，[查找移除按钮](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Folder.swift) 41–59 行退到整个内容区。模拟选到无关的 Remove filter selection，点击和等待均失败仍正常退出。应限于当前输入区，无法确认目录和附件时中止发送。

**维护成本与精简顺序**

1. **统一动作前复核**　发送、授权、删除、复制共用目标核实、取消和期限检查的规则，分别保留具体动作所需的证据。保留队列与进程锁、数据库正文来源、AX 只读故障判断、动态模型发现和自动唤醒。未发现超时探测将 AX 文本作为回复正文交付。
2. **收拢状态生命周期**　[跟进提交](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Submit.swift) 294–319 行先写停止基线，异常退出未必进入[会话淘汰表](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Observation.swift) 170–203 行。模拟 65 个不同会话在此失败，再登记 65 个其他聊天，最近会话表为 64，失败基线仍留 65 条。显式释放能清除，实际增长取决于调用方。L8.5 核对释放与提交未知时的保留期限。
3. **清理无效路径，保留原保护意图**　侧栏 114–125、355–356 行两个标志同时为真，搜索后的清缓存分支被跳过。[图片输入](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+ImageInput.swift) 165–180、193–226 行第三层容器和缺少 Paste 时的关菜单分支不可达。优先补齐清理路径。精简候选包括仅写入的 `warnedHidden`、未用的 `lastObserveLogAt`、`latestAssistantDBMeta`、删除流程局部恢复函数及仅作测试源码分界的 `pressDecisionSheet`。提交的 `mountDir` 自 `89d3699` 去掉自动挂载后仅用于记录，先保留历史会话读取兼容性。
4. **让测试执行生产判断**　[遍历跳过规则](../Sources/GeminiTaskACPKit/Driver/ToolCardTraversal.swift) 7–45 行另写字符串副本供测试。建议共用一个判定。[图片测试](../Tests/geminiTaskACPTests/ToolCallImageTests.swift) 23、70 行重复注册同一项，2790–2852 行三项复制测试未注册，独立执行均通过。另独立执行三项发送与失败卡测试通过。L8.8 复核 [TimeoutDiagnosticsTests](../Tests/geminiTaskACPTests/TimeoutDiagnosticsTests.swift) 63、2441–2472 行直接调用真实驱动提交的隔离风险，本段未运行该整组。

**已确认**　优先修复动作归属、重复操作与误删风险，再统一模型判断和缓存生命周期，最后精简失效路径。L8.5 检查 ACP 提交、授权、取消、恢复和终态如何处理这些结果。

### L8.5 ACP、回合状态机、授权、取消与恢复 · 2026-12-30 · Gemini Neon 初审，GPT 复核

**本节至 L9 的证据口径**　沿用 `0099afb`。下文“复测”指 GPT 在临时副本中运行了离线用例，“初审实测”指 Gemini Neon 的原始离线记录，未逐项重跑。“源码核对”指能从当前调用链确认的条件和分支。“待验证”标明尚缺的证据。测试替身的调用次数与真实界面动作次数分开记录。已确认的 L1–L8.4 约束继续有效，文中的整改方案均为建议。

**结论**　保留单前台队列、会话租约、点击前重读和迟到答复隔离。首要问题是一次授权在卡片消失后如何失效、一次动作何时可以重试，以及如何分别记录宿主执行、会话绑定与客户端交付。三者可能在不同时间失败。

#### 授权与终态

| 场景 | 证据与判定 | 建议与验收条件 |
| --- | --- | --- |
| 授权卡 A → 暂无新行 → A | **复测**　1 次询问、1 次驱动点击请求。已有回复后，[数据库协调器](../Sources/GeminiTaskACPKit/Storage/DBTurnCoordinator.swift#L128)保留卡片并置 `blocksFinish`，[确认读](../Sources/GeminiTaskACPKit/ACP/TurnFinalizationCoordinator.swift#L35)会继续轮询。初审手造的空观察和允许结束的旧快照都缺少该条件 | 保留[卡片间隙回归](../Tests/geminiTaskACPTests/DBReplySourceTests.swift#L3151)和[确认读阻塞断言](../Tests/geminiTaskACPTests/DBReplySourceTests.swift#L2733)。不据此增加一层通用空读重试 |
| 授权卡 A → 新鲜解密快照无卡 → 同一 A | **高，复测**　在同一测试驱动中固定卡片 ID、目标和动作，改用无卡的流式快照，再恢复 A。2 次询问、2 次驱动点击请求。[回合循环](../Sources/GeminiTaskACPKit/ACP/TurnExecutor.swift#L630)清除重试、收敛和已询问记录。真实宿主是否生成这样的序列待验证 | 保留本轮已尝试动作的证据。单帧缺卡不足以证明上次未执行。另测同名不同目标、相同目标的新请求、上下文变化和自动拒绝，防止误复用或吞掉新卡 |
| 点击超时且同卡仍在 | **高，初审实测**　持续提供新鲜且匹配的卡片，注入 `axErr=-25204`，在未取消、未到期时，生产[重试策略](../Sources/GeminiTaskACPKit/ACP/ApprovalClickRetry.swift#L11)可触发 4 轮各 3 次 `resolveToolCard`。每次均有[点击前重读](../Sources/GeminiTaskACPKit/ACP/TurnPermissionFlow.swift#L997)，仍无法证明上次点击没生效。12 次是驱动调用数 | 区分未执行、可能执行、已确认执行。可能执行时只读核实。分别统计询问、驱动调用、实际按键和二次弹窗次数。单轮定制策略下的 `card-not-found` 结果不能外推到默认四轮 |
| 等待权限时截止或点击后未收敛 | **高，现行契约需复审**　[等待超时测试](../Tests/geminiTaskACPTests/PermissionCancelTests.swift#L223)要求 `cancelled`。[收敛测试](../Tests/geminiTaskACPTests/TurnPipelineTests.swift#L1317)及[短回复用例](../Tests/geminiTaskACPTests/TurnPipelineTests.swift#L1734)允许 `end_turn`，工具可收到失败事件，短回复可无提示。只看回合结果的客户端可能误判成功 | 保留部分正文和图片，区分用户取消、截止、授权未决、停止未证实。先确定兼容的客户端可见表达，再同步协议测试和文档。不得以工具失败推断客户端已识别整轮失败 |
| 预判完成后出现追问或授权失败 | **高，复测与推演**　[引擎](../Sources/GeminiTaskACPKit/ACP/TurnEngine.swift#L879)可在 `turnHasEnded == false` 时进入 `.complete`。复测随后输入 f52 追问，阶段仍为 `.complete`。初审还观察到[受控失败](../Sources/GeminiTaskACPKit/ACP/TurnEngine.swift#L234)提前返回，无工具收尾事件 | 以最终提交判定回合结束。补测确认读转追问、转授权、转失败时可继续处理，并且终态只发一次。[追问分支](../Sources/GeminiTaskACPKit/ACP/TurnExecutor.swift#L653)在阻塞检查前，另测旧快照不能直接结束。无限等待仍是推演 |

#### 提交、停止与恢复

- **高，取消与提交未知相遇**　[提交协调器](../Sources/GeminiTaskACPKit/ACP/TurnSubmissionCoordinator.swift#L145)优先处理取消，可能遮蔽 `maybeSent`。[服务端取消](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift#L1512)对已知聊天另有一次停止机会，不能由协调器单测推出全程未尝试。初审实测停止返回失败后，同会话仍可再次提交。应保留发送不确定性，释放其他会话的队列，原会话在核实前禁止续发。停止等待还会占用读入线程，应验证其他 RPC 能否及时响应。
- **高，绑定持久化与恢复**　[发送后写入失败](../Sources/GeminiTaskACPKit/ACP/TurnSubmissionCoordinator.swift#L417)可返回 `PERSISTENCE_FAILED` 和 `maybeSent=true`。[本地未决绑定](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift#L1179)依赖已跟踪的 UUID，进程重启后不能依赖内存兜底。初审实测待删记录仍可改模型、改标题及直接发消息，[写回](../Sources/GeminiTaskACPKit/ACP/TurnSubmissionCoordinator.swift#L378)能清除待删标记。[恢复](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift#L435)清标记也不足以证明聊天仍在。补测写入失败后重启、恢复与删除争抢租约、已点删除但尚未入库。归属不明时不重发、不转绑、不继续删除。
- **源码纠偏**　[二次准入检查](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift#L1047)前租约已转交局部 `admission`，提前返回后[析构会释放](../Sources/GeminiTaskACPKit/Support/SessionTurnLease.swift#L32)。撤回该路径必然泄漏的判断。L8.4 的失败基线残留另行跟踪，[轮末释放](../Sources/GeminiTaskACPKit/ACP/TurnExecutor.swift#L161)有条件，须测多会话重复失败后是否有界。
- **中，等待与进展**　[静默看门狗](../Sources/GeminiTaskACPKit/ACP/TurnStallWatchdog.swift#L28)在等待期间丢弃计时起点。初审实测阈值 10 秒时，等待前 8 秒、等待后 6 秒未超时，两个状态交替也可持续重置。纯用户等待可保留，需区分有效进展、抖动和已无法继续的等待。整轮无截止时单独验证。

#### 交付、断连与落盘

- **高，复测**　关闭输出管道读取端，发送一个回答块。[传输层](../Sources/GeminiTaskACPKit/ACP/JsonRpcTransport.swift#L187)写失败后直接返回，[事件发射器](../Sources/GeminiTaskACPKit/ACP/TurnEventEmitter.swift#L188)的回答计数与 Trace 计数仍各为 1。随后发出的权限请求等满设定的 180 毫秒才返回空。区分尝试写、完整写入与失败，写入成功也不证明客户端已展示。断连后停止新请求，解除等待，保留未知执行结果。
- **高，源码核对**　[输入 EOF](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift#L118)取消运行中控制器、回收排队附件并限时等待关闭任务。普通回合的停止、临时文件清理和绑定写回能否在进程退出前完成仍待验证。补测真实子进程的半关闭、双向断开和写阻塞，使用模拟驱动。另查 `EINTR`、无换行超大帧、缺 `method` 的异常消息及初始化前 `session/set_mode`。
- **高，初审实测**　正文追踪开启且只设置单文件日志路径时，[TurnTrace](../Sources/GeminiTaskACPKit/ACP/TurnTrace.swift#L624)把共享父目录从 `0755` 改为 `0700`，并递归删除同形目录 `00000000-aaaaaa-bbb-keep.jsonl/`。沿用 L8.2，只有确认归属的普通归档可参与淘汰，保留既有目录权限。流式逐行同步写入的成本待测。
- **高，图片与失败收尾**　[图片导出](../Sources/GeminiTaskACPKit/ACP/TurnImageExportCoordinator.swift#L26)在跟进回合缺基线且计数失败时回退到 0，存在选中历史图片的风险。初审观察到超时收尾仍尝试延迟导出。保留已核实的媒体，禁止在取消、截止或归属未知后新增 AX 动作。失败时分别验证工具状态、追问建议、文档和来源是否仍适合交付。

**验证范围**　初审通过 AcpServer、TurnPipeline、TurnTerminalOutcome、PermissionCancel、TurnTrace、AcpLocalization、AccessibilityPrompt 七组。复核使用现有数据库观察用例、临时改造的测试驱动、引擎输入序列和本地管道。未向真实界面发送或授权。

### L8.6 Adapters、提示词压缩与 Media · 2026-12-30 · Gemini Neon 初审，GPT 复核

**结论**　客户端识别会同时影响输入内容和输出格式，应把“如何展示”和“能否改写用户输入”分开判断。保留通用与 T3 展示器，优先保证指令不丢、产物可用、不同会话互不影响。

#### 输入与身份

| 风险 | 证据与边界 | 最小回归场景 |
| --- | --- | --- |
| 高，新增指令丢失 | **复测**　在 `<t3_code_instructions>` 的交互模式后追加 `## T3 Code safety rules`，正文保留，新增规则被删，`compactSkipReason` 为空。[交互模式提取](../Sources/GeminiTaskACPKit/Adapters/T3CodeAdapter.swift#L407)只保留首段。初审实测[运行信息过滤](../Sources/GeminiTaskACPKit/Adapters/T3CodeAdapter.swift#L433)还会丢时区并在 `e.g. ` 处截断 | 只剥离能完整识别且确认可删的模板。测试未知标题、缩写、多语说明、嵌套引用和截断输入，结构不明时保留原文 |
| 高，推断跨会话生效 | **初审实测**　匿名或占位客户端仅提及 `running in T3 Code` 或传入通用 `threadId`，就能触发[适配器升级](../Sources/GeminiTaskACPKit/Adapters/ClientAdapter.swift#L151)。[服务端](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift#L1377)持有进程级适配器，后续会话的图片、思考和工具展示也会变化。明确命名的非 T3 客户端和强制覆盖另有保护 | 同进程交错两个会话。引用模板、线程标识和环境继承均不应单独授权删改内容。保持显式选择优先，弱推断仅限当前会话 |
| 中，正文边界和配置不一致 | **初审实测**　尾随上下文内的字面量 `</user_request>` 干扰[末尾锚点](../Sources/GeminiTaskACPKit/Adapters/T3CodeAdapter.swift#L592)，标题可能夹入运行信息。[选择器](../Sources/GeminiTaskACPKit/Adapters/ClientAdapter.swift#L89)构造适配器时未透传注入环境，测试中指定 `raw` 仍走压缩。该反例涉及注入环境与进程环境不一致 | 正文和标题使用同一解析结果。覆盖多重结束标记、显式 `raw`、环境覆盖与进程默认值冲突。尾随 HTML 注释被误删的猜测未经初审复现 |

#### 展示保真与媒体归属

- **高，隔离和权限**　初审实测自定义 `GEMINI_TASK_ACP_STATE_DIR` 后，[文档](../Sources/GeminiTaskACPKit/Media/DocumentArtifactStore.swift#L6)和[生成图](../Sources/GeminiTaskACPKit/Media/GeneratedImageMediaStore.swift#L6)仍使用默认主目录，可能在隔离运行时裁剪另一套产物。两者与[输入图](../Sources/GeminiTaskACPKit/Media/PromptInputImageStore.swift#L157)均可修改已有目录权限。明确三者的存储根和所有权，测试两个临时 HOME、两个状态根、共享目录、符号链接和同名外部文件。旧目录迁移不得顺带删除历史产物。
- **高，交付后文件失效**　初审实测满容量时再次命中旧文件未刷新修改时间，下一次新增就能淘汰刚返回的 `file://` 目标。先明确可用期限，至少保护本轮交付文件，再选择访问时间或回合引用作为淘汰依据。输入路径含重复斜杠时[清理](../Sources/GeminiTaskACPKit/Media/PromptInputImageStore.swift#L76)可能漏删，规范化后仍须校验归属。
- **中，思考与内容去重**　初审实测两步分别流入 `Checking` + ` files` 与 `Checking` + ` tests`。[前缀记录](../Sources/GeminiTaskACPKit/Adapters/BaseTurnPresenter.swift#L320)使 T3 丢掉第二步，通用客户端把两步拼接。[T3 图片处理](../Sources/GeminiTaskACPKit/Adapters/T3CodeTurnPresenter.swift#L100)还可能在图片无法交付时提前结束思考。按步骤边界和实际输出判重，验证两个客户端最终收到的内容。
- **中，媒体呈现**　[代码产物](../Sources/GeminiTaskACPKit/Adapters/BaseTurnPresenter.swift#L603)可能把注释渲染成标题，[链接转义](../Sources/GeminiTaskACPKit/Core/DecodedMediaValidation.swift#L235)对空格和括号不一致。纯 URL 重复展示和[跨行合并](../Sources/GeminiTaskACPKit/Core/DecodedImageMerger.swift#L83)吞图可能并存。需分别测同一图多次观察、同一占位 URL 对应不同图、图片后的布局分隔和 Trace 的正文统计。
- **中，输入与写入**　[资源块解析](../Sources/GeminiTaskACPKit/ACP/AcpCodec.swift#L92)遇到 URI 与 blob 共存时优先取 URI，初审未见未处理标记。明确不支持内容的反馈，验证无效图片字节不会被当作 PNG 交付，写入被中断时不留下半成品。测试覆盖 `PromptInputImageStore.shared` 与服务端注入环境的差异。

**维护边界**　`e269bd1` 的提示词重写位于 Adapters，通用日志可以记录跳过原因。需要迁回 Adapters 的是 [SessionStore](../Sources/GeminiTaskACPKit/Storage/SessionStore.swift#L4) 的 T3 识别和 [AcpServer](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift#L1409) 的专用分类判断。保留已有会话编码和旧记录的读取能力，避免改变删除资格。[设计守卫](../scripts/check_design_guards.py)当前未覆盖这类标识。新版 T3 的原生图片和工具标题展示须实测后再决定兼容逻辑的去留。

**验证范围**　初审通过 ClientAdapter、ToolCallImage、RichMediaAndGuard、ImageInputAndPromptGuard、AcpLocalization 五组。复核独立验证了未知指令段丢失。未验证真实客户端的渲染、文件保留期限或历史目录迁移。

### L8.7 CLI、会话清理、安装与卸载 · 2026-12-30 · Gemini Neon 初审，GPT 复核

**结论**　清理命令要让预览、执行和真正点击时的条件一致。安装与卸载要确认改动对象和实际运行对象一致。保留默认预览、删除前只读复核、独立会话租约和一次性辅助功能请求。

#### 清理与诊断

| 风险与性质 | 证据 | 修复或决策边界 |
| --- | --- | --- |
| 高，已确认的策略变更 | 初审实测刚关闭的主会话在 `--apply --all --older-than 86400` 下仍被选中。[候选判断](../Sources/GeminiTaskACPKit/CLI/GCChatsCommand.swift#L108)与[执行判断](../Sources/GeminiTaskACPKit/CLI/GCChatsCommand.swift#L542)符合[现行契约](architecture.md)第 125 行和[现有测试](../Tests/geminiTaskACPTests/ChatHistoryCleanupTests.swift#L1917)，已关闭记录豁免年龄限制 | 按 L3，显式年龄也要约束已关闭记录。区分用户显式传值与默认值，明确关闭和最近更新时间的取值规则。同步帮助、预览、执行和测试。后台待删清理单独验证 |
| 高，错误被当成空结果 | 初审实测损坏 `sessions.json` 时，[非严格读取](../Sources/GeminiTaskACPKit/CLI/GCChatsCommand.swift#L446)使 JSON 显示成功、零记录，退出码为 0。[存储](../Sources/GeminiTaskACPKit/Storage/SessionStore.swift#L437)可写诊断，删除前仍有严格重读。现有反例证明报告失真，未证明损坏时会误删 | 区分空库、文件缺失、不可读、损坏与部分失败。读取失败时不给成功结果，不执行删除，保留待查记录。并测预览和执行 |
| 高，日志越界与输出覆盖 | 初审实测只设置单文件日志路径时，[诊断收集](../Sources/GeminiTaskACPKit/CLI/BugreportCommand.swift#L534)将共享 `turns/` 中其他应用的日志及其中的模拟密钥一并打包。[ZIP 写入](../Sources/GeminiTaskACPKit/CLI/BugreportCommand.swift#L596)可能静默替换已有文件 | 收集前校验归属，脱敏不能代替筛选。保护已有输出，检查归档实际条目和内容。`doctor --json` 包含本机路径、账号别名、签名主体等，反馈模板应明确分享前的处理方式 |
| 中，数值与锁 | 初审实测 `--older-than 1e100` 在[取整](../Sources/GeminiTaskACPKit/CLI/GCChatsCommand.swift#L450)时崩溃。[gc.lock](../Sources/GeminiTaskACPKit/CLI/GCChatsCommand.swift#L820)可跟随链接目录并接受硬链接。锁被接受本身不能证明文件已被破坏 | 在[配置入口](../Sources/GeminiTaskACPKit/Support/RuntimeConfig.swift#L243)和参数入口统一合法上界，覆盖 doctor 及 GC 汇总。测试链接、目录归属、锁超时和锁后再核实 |

#### 安装、卸载与部署

- **高，文件模式**　[安装写入](../packaging/npm/bin/setup-t3.js#L374)与[卸载写入](../packaging/npm/bin/uninstall-t3.js#L179)在读取、备份、替换之间缺少并发冲突检测。初审实测备份可留存其他 Provider 的敏感设置，[辅助功能请求](../packaging/npm/bin/setup-accessibility.js#L131)可收紧既有目录权限。验证并发启动、外部修改、链接目标、失败回滚与备份留存策略。仅给 CLI 加锁无法排除 T3 同时写入。
- **高，探针与二进制归属**　初审用无关 Provider 的成功记录通过[探针扫描](../packaging/npm/bin/t3-rpc.js#L507)。现有记录未必提供实例标识。[重启脚本](../scripts/restart-gemini-task-acp.mjs#L181)沿用原命令路径，[npm 包装](../packaging/npm/bin/gemini-task-acp.js#L118)默认调用包内 vendor。探针成功不能单独证明刚构建的二进制生效。核对实际实例、启动路径、版本和探针关联，证据不足时标明未确认。保留[诊断命令优先级](../scripts/test_setup_t3.mjs#L2980)，验证诊断、钥匙串授权与运行目标一致。
- **中，RPC 卸载纠偏**　[客户端](../packaging/npm/bin/t3-rpc.js#L414)提交实例移除请求，[等待落盘](../packaging/npm/bin/t3-rpc.js#L480)只检查实例是否消失。复核本机 T3 源码 `db5f34bc22` 的 `apps/server/src/serverSettings.ts` 264–313 行，自定义实例移除会清理项目覆盖项、模型选择与偏好，内置默认实例另有规则。撤回“RPC 必然残留覆盖项”。应核验服务端结果，对照文件模式测试多项目、自定义实例、内置实例和受支持的不同版本。
- **中，令牌与迁移**　[令牌管理](../packaging/npm/bin/t3-rpc.js#L150)按固定标签撤销，并发操作可能互相干扰，外部 CLI 等待缺少上限。初审还发现[迁移](../packaging/npm/bin/setup-t3.js#L268)后可能残留顶层 `commandArgs`，空白 `T3CODE_HOME`、注入的 PATH/HOME 处理不一致。应限制每次运行的撤销范围，明确超时后如何核实已执行步骤。
- **低，命令一致性与维护**　初审记录 `--mock --acp`、`probe-db --help`、`--pk --json`、帮助与未知参数组合的行为差异。核对[命令入口](../Sources/GeminiTaskACPKit/CLI/CLI.swift#L5)、包装层帮助与双语输出，先验参再初始化驱动。共用安装和卸载的参数校验、读写、备份、模式选择与中断清理，保留不同业务决策。[决策 13](decisions.md) 第 110 行约定的旧参数已到复审时间，先证明旧实例能迁移和卸载。`--acp` 有独立用途。

**验证范围**　初审通过 ChatHistoryCleanup、CliLocalization、BugreportAndDrift、SetupConfigAndDoctor，以及 Node 安装 63 项、卸载 10 项。复核对照本仓源码、契约、测试与上述本机 T3 源码，未连接真实 T3 服务，未执行删除、配置写入或重启。

### L8.8 测试、构建、CI、发布脚本与离线验证 · 2026-12-30 · Gemini Neon 初审，GPT 复核

**结论**　优先让默认测试与真实用户环境隔离，并让漏跑可见。保留增量构建、分片执行、提交快照隔离和离线安装验证。提速以同环境、同覆盖的测量为准。

#### 测试可信度

1. **高，真实驱动入口**　[超时诊断用例](../Tests/geminiTaskACPTests/TimeoutDiagnosticsTests.swift#L2441)构造真实驱动并调用 `submit`。[提交入口](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Submit.swift#L14)清空诊断后检查取消，再访问应用。具备宿主和授权时可能触及真实窗口、唤醒或数据库。本轮没有验证任何真实副作用。建议把“清除旧快照”与执行真实提交分开测试，使用可观测的替身验证外部调用数为零。
2. **高，环境隔离**　[测试入口](../Tests/main.swift#L4)只覆盖部分环境。[CI](../scripts/ci.sh#L29)另隔离 HOME、临时目录和钥匙串交互，但仍需显式控制自动唤醒、账号配置、数据库、plist、日志与追踪路径。使用独立临时目录和合成数据，验证退出后无残留。环境开关不能代替隔离真实驱动。
3. **高，手工注册漏跑**　**复测**　[回合测试](../Tests/geminiTaskACPTests/TurnPipelineTests.swift#L825)两项授权阻塞回归和[图片测试](../Tests/geminiTaskACPTests/ToolCallImageTests.swift#L2790)三项后台复制回归未被 `runAll()` 调用，独立执行 5 项均通过。`testToolCallStableIDUpgradeAcrossPolls` 在同文件 23、70 行调用两次。建议检查套件入口到用例的实际注册路径，区分参数化循环、函数引用、辅助函数和字符串，避免按名称出现次数判定。
4. **中，测试替身**　**源码复核**　`Tests/` 中 `: AgentDriver` 有 76 处文本匹配，剔除 5 个参数和 2 个变量声明后，13 个文件包含 69 个直接声明遵循协议的类型。数量只能提示维护面。先共享无行为的默认实现和重复夹具，保留刻意控制队列、阻塞、重试及失败时序的专用驱动。

#### 构建、计时与发布

| 环节 | 基线证据 | 建议 |
| --- | --- | --- |
| 默认验证 | 初审通过 37 组 Swift 中的 36 组，并发耗时 16.76 秒，AcpServer 单组 16.43 秒。跳过 TimeoutDiagnostics。ACP mock 约 12 秒 | 隔离真实调用后再跑全量。按实际耗时更新[分片权重](../scripts/run_unit_shards.py#L22)，给挂起套件提供超时和可定位的诊断 |
| 安装与卸载 | 初审单独计时，安装 128.1 秒、卸载 4.1 秒。安装中 7 个长等待用例合计约 97 秒。[日常 CI](../scripts/ci.sh#L43)一起调度两份脚本 | 用可控时钟或可注入期限替代重复等待，保留必要的真实进程超时测试。单项计时不能直接相加作为完整 CI 耗时，也不据此承诺提速倍数 |
| 版本与包 | [Product](../Sources/GeminiTaskACPKit/Support/Product.swift#L6)源码常量为 `0.1.0`，[发布构建](../scripts/build-release.sh#L241)在临时副本重写版本。初审通过打包自检及发布构建 dry-run | 分别验证开发构建、发布归档和离线安装后的版本。`ProductVersionOverride` 为当前未用的兼容分支，确认脚本支持范围后再删 |
| 发布门禁 | [发布工作流](../.github/workflows/release.yml#L92)运行打包自检、`make test`，且有归档和包装入口版本检查。缺少日常 CI 的 Node 安装与卸载、实际离线 npm 安装 | 复用验证步骤，保留发布目标版本与实际产物的校验。检查手动输入版本、标签和源提交一致性。按目标版本互斥，缩小写权限和 OIDC 权限范围，固定工具版本 |
| 部分发布失败 | [先创建 GitHub Release 再发布 npm](../.github/workflows/release.yml#L293)。当前按 ref 互斥，同版本不同入口可能竞争。未见只恢复失败阶段的校验流程 | 离线模拟 GitHub 成功、npm 失败。重试前比对版本、提交和归档摘要，优先复用已验证产物，冲突时停止。真实覆盖行为、签名、公证与 OIDC 未验证 |
| 辅助脚本 | 初审 `test_acp_live.py --self-test` 6 项通过，约 3.22 秒，存在临时目录清理成本。[文档跳测](../scripts/ci.sh#L18)在当前 local-ci 下条件不成立，[CI 文档](ci.md)仍支持手工 PR 对照 | 评估把纯离线自检纳入 CI，保持真实 E2E 独立。保留仍被文档支持的调用路径，退出时同步移除入口、说明与测试 |

**验证边界**　依赖图与六项设计守卫复核通过。未运行完整 `make test` 或 `bash scripts/ci.sh`，未触发真实提交、重启、签名、公证或远端发布。上述时间均为初审样本，不能代表其他机器或完整发布耗时。

### L8.9 跨模块重复、失效路径、硬编码与总体复核 · 2026-12-30 · Gemini Neon 初审，GPT 复核

**结论**　L8.1 的增长集中于 Driver 与 ACP。最值得收拢的是不同入口对同一事实给出不同答案的地方。共享判定规则时保留每一层独有的证据和失败处理。

#### 哪些改动可以少动几个地方

| 代表性变化或重复点 | 必须保留的协作 | 可以消除的重复与漂移 |
| --- | --- | --- |
| `c57d90c` 授权更新，L8.3–L8.5 | Storage 给出新鲜度与请求，ACP 管理用户决定，Driver 在持锁后核实当前动作 | 明确卡片身份、授权范围、已尝试动作和失效条件。拒绝用同名、同位置、单次空读或超时替代证据 |
| `ba95949` 后台清理，L8.2–L8.7 | 会话租约、GC 锁、AX 锁分别保护不同资源。恢复、关闭和后台清理需要再次核对 | 统一删除资格和待删标记的转换。合并[空闲关闭](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift#L1709)与[延迟关闭](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift#L1930)的共同判断，分别保留响应时机、租约转移与 EOF 收尾 |
| `e269bd1` 客户端格式，L8.6 | Adapters 选择模板与展示方式，ACP 和日志可消费通用结果 | 由适配器给出通用会话属性，Storage 仅持久化兼容字段。配置解析复用同一来源，避免对正文和线程标识重复猜测 |
| 文件、目录与归档，L8.2、L8.5–L8.7 | 日志、追踪、临时输入、持久产物、锁和备份各有生命周期 | 复用安全打开、文件类型核对、原子写入与失败清理。按资源分别规定归属和保留期。Swift 与 Node 共用边界用例，各自实现，避免引入跨语言运行时依赖 |
| 工具与富媒体，L8.2、L8.5–L8.6 | 同一快照内合并、跨轮询更新和最终展示有不同顺序要求 | [Core 合并](../Sources/GeminiTaskACPKit/Core/DecodedToolCallMerger.swift)与[回合跟踪](../Sources/GeminiTaskACPKit/ACP/TurnEngine.swift#L429)先共用身份匹配用例，再提取一致规则。统一 Markdown 转义，保留客户端布局差异 |
| 提交与安装，L8.5、L8.7 | 取消、成功、失败需要不同的持久化处理。安装和卸载也有不同授权范围 | [提交协调器](../Sources/GeminiTaskACPKit/ACP/TurnSubmissionCoordinator.swift#L145)三次 `trace.begin` 及输入记录可共用。JS 优先合并文件读写、备份与参数校验，避免把整个流程改成多开关函数 |

#### 清理候选及反证

- **先修复保护，再清理分支**　L8.4 侧栏和图片输入的不可达代码承担清缓存和关闭菜单的意图。恢复回归覆盖后再简化。`releaseAfterTurn` 与 `pendingCloseSessions` 的关系须用排队取消、运行中关闭、重复关闭和 EOF 验证。展示器的权限事件最终在[发射器](../Sources/GeminiTaskACPKit/ACP/TurnEventEmitter.swift#L273)被忽略，删除前确认逆向权限请求、Trace 和测试均不依赖该事件。
- **按调用证据分批处理**　L8.2–L8.4 已列 Core、Support、Storage、Driver 候选。本轮补充 `TurnTrace.shared`、`PermissionOfferedOption.matchingKind`、`AcpSessionServer.isFolderlessSession`、[TurnExecutor 的四个转发方法](../Sources/GeminiTaskACPKit/ACP/TurnExecutor.swift#L888)、`TurnPollPolicy.needsReconcile`、`passthroughWrapperTags`、展示器只写计数及 `GCCandidateKind`。逐项查协议见证、函数引用、测试与脚本入口。没有调用证据且删除后编译和相关行为测试都通过，再认定可以删除。
- **隔离测试辅助**　仅供构造样本的写入辅助、可变全局 `directoryOverride`、遍历规则副本和 Mock 环境开关分别评估。优先让测试调用生产判断，以实例注入隔离测试目录。保留已发布的 Mock 用途。
- **修正脆弱判断**　L8.2 的文档围栏固定扣分、命令子串误分类和正文前缀丢失，L8.3 的账号猜选、解码截断，L8.4 的模型子串命中和固定循环上限，L8.6 的按句点裁剪，都需保留最小反例。资源上限继续保留，触顶时显式传递结果不完整，禁止据缺失信息授权或宣告完成。

#### 文档与实现的差异

| 位置 | 需要同步的内容 |
| --- | --- |
| [UI 目录](gemini-ui-catalog.md) 第 797 行 | 移除 AX 读取回答的步骤。正文、思考、工具内容及完成证据只来自只读数据库，AX 可辅助识别提交故障 |
| [决策 14](decisions.md) 第 122 行与[架构](architecture.md) 第 95 行 | 等待后实际重启静默时钟。明确暂停、重启和有效进展各自的条件 |
| [数据库手册](gemini-db-schema.md) 第 125 行 | 缓存按首次插入顺序淘汰，UUID 仅在两侧均非空时比较。区分实际实现与期望策略 |
| [中](../README.zh-CN.md)、[英](../README.md)首页及[接入指南](setup.zh-CN.md) | 区分默认日志、可选追踪、标题和本地产物。解释手工环境变量对配置的覆盖，明确账户路径和诊断包的分享风险 |
| [决策 12、13](decisions.md)、[CI 文档](ci.md)、[PR 模板](../.github/PULL_REQUEST_TEMPLATE.md) | 保留历史决策并标出被取代的步骤。区分已提交快照、未提交修改、Node 包装测试与真实验收。说明恢复会话不等于回放历史 |

#### 尚缺的运行证据

下列项目未取得可用于本基线的完整测量。先记录负载、系统与版本、相同输入的多次结果，再决定是否需要增加缓存、调整轮询或拆分组件。

| 场景 | 离线方法及记录指标 | 需要实机的部分 |
| --- | --- | --- |
| 启动、空闲与长回合 | 模拟空闲、连续增量、长文与多图。记录启动耗时、CPU、内存峰值及轮末回落、读取次数和同步写入次数 | 真实 WAL 唤醒、AX 轮询、前台焦点及息屏干扰 |
| 多会话与多进程 | 合成不同规模的历史记录，重复失败、取消、恢复和关闭。记录锁等待与取消延迟、文件描述符、基线与缓存条目、退出后的残留 | 多账号切换、钥匙串 ACL、不同签名和真实宿主更新 |
| 交付与兼容 | 模拟半关闭、慢读、无响应、部分落盘及清理中断。逐项比对动作数、终态数、输出和重启后绑定 | 中英文授权与二次弹窗、剪贴板并发、新版 T3 和其他客户端的实际呈现 |
| 工程交付 | 比较相同覆盖下的冷构建、增量构建、分片和包装耗时。离线验证版本与恢复流程 | 签名、公证、发布身份、真实部署与实际生效二进制 |

**复核范围**　以上综合 L8.1–L8.8。静态检查通过仅覆盖可识别的依赖和规则。历史兼容记录及单次计时均不替代当前版本验收。

## L9 全局复盘与精简建议 · 2026-12-30 · Gemini Neon 初审，GPT 综合修订

### 总体判断

**保留八层架构，先修正动作和结果判定，再减少重复实现。** 项目已出现局部膨胀，主要集中在回合编排、界面操作、会话清理和测试夹具。L8.1 显示，v0.4.1 至基线的 Swift 源码净增 4,841 行，Driver 与 ACP 占 70.4%。最近 6 次源码主线变化中，5 次触及提交协调器。它同时承接重试、诊断、提示词处理、取消和持久化，修改一件事就需要重查其余路径。

最值得优先降低的维护成本，是同一个决定在两处以上重新作出。例如，数据库已将快照标为旧数据，回合仍需保留它来展示和抑制重复询问，但点击必须另取新证据。若统一成“有卡就点”或“无卡就清空”，两者都会破坏已确认的边界。

如果今天重新设计，首先明确三件事。谁能证明动作属于本轮，谁记录动作可能已经生效，谁负责把执行与交付结果分别告诉调用方。沿用现有层次承载这些职责，暂不增加统一大状态机、常驻服务或新的持久化机制。

### 建议保留的部分

| 保留项 | 长期价值 | 仍需守住的边界 |
| --- | --- | --- |
| 八层单向依赖、原生 Swift 与系统框架 | 将宿主变化、协议变化和客户端变化分开，增量编译和本地验证成本可控 | 词法守卫无法证明运行时隔离。发布工具和工作流仍有依赖风险 |
| 只读数据库、最小钥匙串访问、AX 控制面 | 正文、思考、工具内容和完成证据有可核查的来源 | 宿主可能在入库前失败。允许 AX 辅助识别故障，禁止据 AX 补正文或推断完成 |
| 单前台队列、进程锁、会话租约、权限等待期间释放 UI 锁 | 各自保护不同资源，能隔离同时到达的客户端请求 | 拿到锁后仍需复核目标、权限、取消与期限。停止失败须隔离旧任务 |
| 默认关闭自动删除、保留可关闭的自动唤醒、正文追踪主动开启 | 兼顾已确认的远程使用体验和隐私边界 | 只唤醒未锁屏设备。默认元数据日志与本地标题、媒体、诊断产物分别披露 |
| 动态模型发现、中英文控件目录、通用与 T3 展示器 | 支持宿主和客户端独立演进 | 模型须精确匹配。识别不确定时保留原始输入。适配特例按当前版本证据复审 |
| 分片单测、ACP mock、提交快照隔离、独立实机验收 | 让日常验证可重复，真实外部行为有单独的验证位置 | 修复单测调用真实驱动的入口，离线成功不替代实机结论 |

### 分层决策矩阵

“改动风险”描述实施时引入回归的可能范围。P0–P3 描述处理先后。层内优先处理后果重、多个入口共用或已有反例的问题。细节与源码定位见对应 L8 小节。

| 层次与证据 | 处置 | 影响及建议 | 改动风险 | 验证方式 |
| --- | --- | --- | --- | --- |
| 产品与文档，L2、L6、L8.9 | 简化 | 更正正文来源、数据落盘、静默时钟、配置覆盖和恢复语义。让现行契约有唯一出处 | 低 | 对照双语首页、示例、目录与测试 |
| 产品兼容，L6、L8.6–7 | 待验证 | 复审旧安装参数、提示词压缩、图片落盘和工具标题特例，保留旧实例迁移及卸载能力 | 中 | 客户端版本矩阵、旧配置迁移与卸载回归 |
| CLI，L3、L8.7 | 简化 | 显式年龄约束已关闭记录。收集和删除均须确认文件或聊天归属，损坏状态不报告成功 | 高 | 同一批数据比较预览、执行、恢复竞争和失败后的实际残留 |
| 安装与部署，L8.7 | 合并 | 共用参数和安全写入步骤，保留版本差异，核实备份、令牌、覆盖项和实际启动对象 | 中 | 两个安装进程、外部改写、无关探针、旧版实例及失败回滚 |
| ACP，L5、L8.5 | 简化 | 分开尝试、执行、持久化、交付。严控重复动作，统一终态提交点和未决状态的表达 | 高 | 授权间隙对照、截止、取消、断管、重启、局部失败。逐项核对事件和动作次数 |
| ACP，L8.5、L8.9 | 合并 | 共用关闭资格、追踪初始化和工具身份规则，保留排队、运行和空闲时的清理时机 | 中至高 | 比较两条关闭流程、重复请求与 EOF 的租约和最终记录 |
| Adapters，L6、L8.6 | 简化 | 纠正跨会话身份推断、指令丢失、增量思考误合并和链接错误 | 中 | 固定输入逐段比对，交错通用与 T3 会话，检查客户端最终输出 |
| Media，L8.4–6 | 合并 | 复用目录与文件归属检查，分别管理输入临时图、生成图和文档的生命周期 | 中 | 共享目录、双状态根、容量上限、刚交付的旧缓存与取消清理 |
| Driver，L8.4–5 | 简化 | 每个动作核实窗口、会话、目标、授权范围和上次结果。拒绝跨窗口菜单、过期控件和来源不明的附件 | 高 | 合成窗口、菜单、弹窗、剪贴板和超时反例，随后专项实机验证 |
| Driver，L8.4 | 简化 | 模型精确匹配，缓存按账号隔离，恢复失败可见，失败基线有界 | 中 | 同名模型、切换中断、跨账号缓存和多会话压力测试 |
| Storage，L8.3 | 合并 | 统一账号、新聊天、侧栏和重复会话 ID 的归属规则。校验库切换，显式传递截断与失败证据 | 高 | 多库同主键、候选换序、切库、旧卡、截断、部分正文和图片伴随失败 |
| Core 与 Support，L8.2–3 | 简化 | 修正流式前文变化、授权动作和警告丢失。统一配置生效值、数值上限与写入后可回读性 | 中 | 最终内容比对、授权原文、极值、配置大小及损坏回滚 |
| 文件与锁，L8.2、L8.4–7 | 合并 | 仅复用已证实相同的目录检查、原子写入与文件身份校验，资源归属由各模块定义 | 中至高 | 混合目录、同形目录、链接、并发写入和权限前后对照 |
| 测试与发布，L7、L8.8 | 简化 | 修复真实调用与漏跑，补齐离线安装、目标版本核验及部分发布失败恢复 | 中 | 无真实数据的全套检查、包内版本与失败阶段恢复演练 |
| 全仓清理，L8.2–L8.9 | 删除 | 只删除已证明无调用且无兼容职责的成员、转发和测试副本。对承担保护意图的代码先补回归 | 低至中 | 按候选逐项编译、执行相应测试、核对脚本入口和对外行为 |

### 分批实施顺序

以下按失败后果排序。每项可单独验证、单独回退，不预设 PR 总数。先用最小反例固定行为，再改实现。功能修复和大范围去重分开提交。涉及真实环境的验收跟随对应改动，不能统一推迟到最后。

#### P0　防止不可逆操作、信息外泄和错误成功

先隔离测试入口，再按下表分别处理。各项都应覆盖正常路径与证据不足路径。

| 工作项 | 最小验收条件 |
| --- | --- |
| 测试隔离与注册，L8.8 | 默认测试对真实 Gemini、真实数据及钥匙串的外部调用为零。补齐 5 个漏跑用例，重复项只注册一次 |
| 文件归属与隐私，L8.2、L8.5–7 | 共享目录中的无关文件、同形目录、既有权限和 ZIP 均保持原样。诊断包不含外部日志，备份不扩大敏感信息可见范围 |
| 聊天与账号归属，L8.3 | 多库无账号依据时不猜库。新聊天超时仍有多个候选时返回“可能已发送，归属未确认”，不重绑、不重发。授权卡不明确时不用旧卡 |
| 授权与二次弹窗，L8.4–5 | 单次授权绝不落到长期允许。不同目标和失效授权不点击。无新行、短暂缺卡、超时及锁内变化均不能造成未经核实的重复动作 |
| 删除与恢复竞争，L8.3–5、L8.7 | 其他窗口旧菜单、聊天别名冲突、数据库不可读、显式年龄不足或恢复已取得使用权时，删除点击为零。点击结果不明时保留可核查记录 |
| 发送、取消与停止，L8.4–5 | 首次发送可能生效时不再点。取消不吞掉 `maybeSent`。停止未确认时阻止同一聊天再次提交，其他会话不被无限阻塞 |
| 附件与剪贴板，L8.4–6 | 外部插入、单次外部复制、缺导出基线或归属不明时不发送、不交付、不覆盖。不得删除用户后来添加的附件 |
| 失败与部分结果，L8.2–5 | 保留已核实的正文和图片，并明确返回失败。完成与失败冲突且无法裁决时报告未知。工具和回合只收尾一次，写失败不能记录为已交付 |

#### P1　恢复、内容保真与发布可靠性

1. **恢复与交付**　覆盖提交后写入失败、待删会话直发、确认读转追问、截止与权限等待竞争、半关闭、EOF 以及重启后的绑定。把用户取消、超时、授权未决和交付失败的兼容表达写入决策与测试。
2. **输入输出**　先保护未知模板、显式原文模式和会话隔离。再修正流式前文、工具归属、思考步骤、媒体淘汰和链接转义。逐项比对最终内容，不能只看事件总数。
3. **配置与资源**　统一查询和实际生效值，给数字转换和配置写入加边界。复测锁等待、失败基线增长和日志交错。按 L8.9 取得运行基线后再调整缓存和轮询。
4. **安装与发布**　核实运行二进制、诊断路径和探针归属。覆盖并发更新与 RPC 结果校验。对齐发布前验证，演练同一版本的重复触发与部分失败恢复。

#### P2　减少重复和维护成本

- 先合并已有相同反例的判断，再拆分提交诊断、关闭协调和展示职责。保留每种动作自己的目标证据。以一次规则变更需要同步修改的判断点是否减少来验收。
- 将客户端专用识别移回 Adapters，保留历史字段兼容。按 L8.9 逐项确认并删除死路径，移出纯测试辅助。文档与所属行为同批修正。
- 从重复度最高的测试夹具试点复用，缩短长等待，比较改动前后同一批测试的耗时和覆盖。控制时序的专用替身可保留。

#### P3　依据兼容和性能证据决定退出

- 按实测版本记录中英文宿主、客户端、安装方式和未覆盖场景。原生展示和本地产物交付均满足要求后，再决定 T3 特例是否退出。旧安装参数须先验证迁移、卸载并公告兼容变化。
- 根据 L8.9 的长期运行和构建测量，决定是否调整缓存、拆分慢套件、保留兼容构建分支或纳入离线 E2E 自检。未测量的成本不设硬指标。

### 防止再次膨胀

1. **同一决定有明确负责人**　评审一次规则变更时，列出哪些模块提供证据、哪个模块作出决定、哪些模块只执行或展示。优先消除结论互相矛盾的地方。
2. **每个重试说明再次执行的依据**　要能回答上次是否可能生效、用户是否仍授权、取消或超时后如何停止。无法证明时保留未知结果并只读核实。
3. **先保留反例，再考虑抽象**　共享实现应减少重复判断或降低验证成本。文件长度、改动次数、替身数量只用作查找线索。避免把独立场景压入一个不断增加开关的通用类型。
4. **守卫只检查可以稳定判定的事实**　优先检查漏注册、未隔离的真实驱动入口、客户端专用判断越层。权限范围、文件归属、执行次数和交付结果用行为测试验证。
5. **兼容逻辑有复审条件**　记录对应版本、用户价值、失效后果和退出证据。历史决策保留背景，现行说明只维护一份，其他文档引用它。

**评审状态**　L1–L9 的只读评审与本次文档复核已完成。上层已确认的边界继续有效。P0–P3 是实施建议，尚未修改产品、测试或发布流程。真实宿主、长期性能、部署与发布仍有 L8.9 所列验证缺口。
