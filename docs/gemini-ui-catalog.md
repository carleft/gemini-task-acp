# Gemini.app UI catalog

Scanned read-only from Gemini **1.156.8.1774** (`/Applications/Gemini.app/Contents/Info.plist`).

`Contents/Resources` has **no** `.loctable` or `.xcstrings`. The strings live in binary plists:

- `/Applications/Gemini.app/Contents/Resources/en.lproj/App.strings` (4858 keys)
- `/Applications/Gemini.app/Contents/Resources/en.lproj/Shared.strings` (2041 keys)
- `/Applications/Gemini.app/Contents/Resources/zh_CN.lproj/App.strings`
- `/Applications/Gemini.app/Contents/Resources/zh_CN.lproj/Shared.strings`

`AppShortcuts.strings` is shortcuts only and is not part of the task cards. Keys below are the Task-mode, approval, status, and noise set. `%@`, `%1$@`, and `{count, plural, ...}` are format placeholders. Runtime matching is `GeminiUICatalog.swift`. Button labels match the whole label, so `Allow access to AI?` is a card title and not an Allow button.

Accessibility identifiers are not in these plists. The ones below were read from Gemini's AX tree.

## Approval and confirmation cards

| Key | English | 简体中文 | Kind | Allow | Deny |
| --- | --- | --- | --- | --- | --- |
| `InlineConfirmationAllowAccessToFolderTitleFormat` | Allow access to %@? | 要授予对“%@”的访问权限吗？ | folder / `read` | Allow / 允许 | Cancel / 取消 |
| `InlineConfirmationFolderAccessDisclaimer` | Allow Gemini to see and control this folder to complete your task? | 要允许 Gemini 为完成任务而查看和控制此文件夹吗？ | folder | Allow | Cancel |
| `InlineConfirmationFolderAccessDisclaimerFormat` | Allow Gemini to see and control %@ to complete your task? | 要允许 Gemini 为完成任务而查看和控制“%@”吗？ | folder | Allow | Cancel |
| `CONNECTED_FOLDERS_ADD_FOLDER_TITLE` | Allow Gemini to access files in %@? | 要允许 Gemini 访问“%@”中的文件吗？ | folder | `CONNECTED_FOLDERS_ALLOW_BUTTON` Allow / 允许 | `CONNECTED_FOLDERS_CANCEL_BUTTON` Cancel / 取消 |
| `CONNECTED_FOLDERS_ADD_FOLDER_MESSAGE` | By allowing, Gemini will be able to work on tasks with this folder, including sharing the content of this folder with third parties. | 如果你选择允许，Gemini 将能够处理与此文件夹相关的任务，包括与第三方共享此文件夹的内容。 | folder | Allow | Cancel |
| `PERMISSION_MODAL_FILES_AND_FOLDERS_TITLE` | Allow access to folders | 允许访问文件夹 | folder | Continue / 继续 | Not now / 以后再说 |
| `MENTIONS_CONVERGENCE_CONNECT_FOLDERS_TITLE` | Connect folders | 关联文件夹 | folder | — | — |
| `InlineConfirmationRunCommandTitle` | Run Command | 运行命令 | execute | Allow once / 允许一次 | Cancel |
| `MCPConfirmationRunToolTitleFormat` | Run %@? | 要运行“%@”吗？ | execute | Allow | Cancel / Skip |
| `InlineConfirmationGuardianAgentQuestion` | Let Gemini take this action to complete your task? | 要让 Gemini 执行此操作来完成任务吗？ | execute | Allow | Cancel |
| `DESKTOP_TOOL_RUN_COMMAND` | Running command | 运行命令 | status, not a card | — | — |
| `DESKTOP_TOOL_WRITE_FILE` | Writing file | 写入文件 | status | — | — |
| `DESKTOP_TOOL_READ_FILE` | Reading file | 正在读取文件 | status | — | — |
| `AGENT_BROWSER_CONFIRM_CLICK_TITLE` | Confirm this action | 确认此操作 | browser / `execute` | Continue / 继续 | Cancel |
| `AGENT_BROWSER_CONFIRM_CLICK_MESSAGE` | Gemini wants to click “%1$@” on %2$@. This may submit a form or buy something. | Gemini 想要在 %2$@ 上点击“%1$@”。此操作可能会提交表单或进行购买交易。 | browser | Continue | Cancel |
| `AGENT_BROWSER_CONFIRM_DIALOG_TITLE` | Confirm this action | 确认此操作 | browser | Continue | Cancel |
| `AGENT_BROWSER_CONFIRM_KEY_TITLE` | Confirm this action | 确认此操作 | browser | Continue | Cancel |
| `AGENT_BROWSER_CONFIRM_SUBMIT_TITLE` | Confirm form submit | 确认提交表单 | browser | Submit / 提交 | Cancel |
| `AGENT_BROWSER_CONFIRM_UPLOAD_TITLE` | Upload 1 file? / Upload # files? | 要上传 1 个文件吗？ / 要上传 # 个文件吗？ | browser | Upload / 上传 | Cancel |
| `AGENT_BROWSER_DOWNLOAD_CONFIRM_TITLE` | Download this file? | 要下载此文件吗？ | browser | Download / 下载 | Cancel |
| `AGENT_BROWSER_PERMISSION_TITLE` | Allow %1$@ to use your %2$@? | 允许 %1$@ 使用你的%2$@吗？ | browser | Allow | Cancel |
| `InlineConfirmationBrowserQuestionTitleFormat` | Let Gemini use %@ to work on your tasks? | 要允许 Gemini 使用“%@”处理任务吗？ | browser | Always allow / Allow once | Don’t allow / Cancel |
| `ALWAYS_ALLOW_NETWORK_ACCESS_DISCLAIMER_SHEET_TITLE` | Always allow Gemini to use network access? | 允许 Gemini 在此对话中访问网络吗？ | network / `execute` | Allow | Cancel |
| `MessagesConfirmationSendTitle` | Send message via Messages? | 要通过“信息”应用发送消息吗？ | message | Allow | Cancel |
| `MessagesConfirmationSendBody` | Allow Gemini to send this message using Apple Messages? | 要允许 Gemini 使用 Apple 的“信息”应用发送此消息吗？ | message | Allow | Cancel |
| `InlineConfirmationComputerControlTitle` | Computer Control | 电脑控制 | computer | Allow for this chat / Allow once / Always allow | Deny / Don’t allow |
| `ComputerUsePermissionDisclaimer` | Gemini may observe and control your screen to complete actions on your behalf. | Gemini 可能会查看并控制你的屏幕，以代表你完成操作。 | computer | Allow once / Always allow | Deny / Don’t allow |
| `InlineConfirmationTCCSystemPermissionsTitle` | Let Gemini work with your Mac to complete this task | 让 Gemini 与 Mac 协作完成此任务 | computer | Continue | Not now |
| `ADVANCED_BACKUPS_FULL_DISK_ACCESS_TITLE` | Full Disk Access Required | 需要“完全磁盘访问权限” | computer | Continue / 继续 | Cancel / 取消 |
| `PERMISSION_MODAL_CONTINUE_BUTTON` | Continue | 继续 | sheet | Continue | `PERMISSION_MODAL_NOT_NOW_BUTTON` Not now / 以后再说 |
| `ComputerUsePermissionAllowOnce` | Allow once | 允许一次 | button | Allow once | — |
| `ComputerUsePermissionAllowForChat` | Allow for this chat | 在此对话中允许 | button | Allow for this chat | — |
| `ComputerUsePermissionAlwaysAllow` | Always allow | 始终允许 | button | Always allow | — |
| `ComputerUsePermissionDeny` | Deny | 拒绝 | button | — | Deny |
| `ComputerUsePermissionDontAllow` | Don’t allow | 不允许 | button | — | Don’t allow |
| `GEMINI_SHARED_SKIP` | Skip | 跳过 | button | — | Skip |
| `CUSTOMIZE_ACTION_PERMISSION_DENY` | Don’t allow | 不允许 | button | — | Don’t allow |
| `OxygenElicitationConfirmationConfirmButton` | Confirm | 确认 | button | Confirm | `OxygenElicitationConfirmationCancelButton` Cancel / 取消 |

Other `DESKTOP_TOOL_*` values are progress labels, not cards: Connecting folders / 正在关联文件夹, Finding folders / 正在查找文件夹, Listing directory / 列出目录, Running Python / 正在运行 Python, Replacing file content / 替换文件内容, Grepping, Viewing file / 查看文件.

## Turn status that must not end the turn

An exact match blocks `end_turn`. A sentence that only mentions the words does not.

| Key | English | 简体中文 |
| --- | --- | --- |
| `PROCESSING_TIMELINE_WAITING_FOR_INPUT_INLINE` | Waiting for input | 正在等待输入 |
| `VegaTaskWaitingForInputActivity` | Waiting for input | 正在等待输入 |
| `PROCESSING_TIMELINE_WAITING_FOR_INPUT` | Waiting for your input | 正在等待你输入 |
| `VegaTaskWaitingForYourInput` | Waiting for your input | 正在等待你输入内容 |
| `VegaTaskStatusNeedsInput` | Needs input | 需要输入内容 |
| `SIDEBAR_TASK_BADGE_NEEDS_ATTENTION` | Needs attention | 需要注意 |
| `SIDEBAR_TASK_BADGE_IN_PROGRESS` | In progress | 进行中 |
| `PROCESSING_TIMELINE_THINKING_HEADER` | Thinking it through | 正在深入思考 |
| `AGENT_DYNAMIC_ISLAND_THINKING_IT_THROUGH` | Thinking it through | 正在深入思考 |
| `REMY_PROGRESS_HEADER_TITLE` | Thinking it through | 正在深入思考 |
| `AGENT_POPOVER_THINKING` | Thinking | 思考 |
| `VegaTaskFiguringThisOutActivity` | Figuring this out | 正在思考 |
| `VegaTaskWorkingOnItActivity` | Working on it | 正在处理中 |
| `VegaTaskGettingItDoneActivity` | Getting it done | 正在处理 |
| `REMY_ACTUATION_BANNER_WAITING_FOR_USER_TITLE` | Gemini needs your help with this step | Gemini 需要你协助完成此步骤 |
| `STREAM_TO_CURSOR_STATUS_WAITING_FOR_RESPONSE` | Waiting for Gemini response | 正在等待 Gemini 回答 |
| `PROCESSING_TIMELINE_STOP_BUTTON` | Stop | 停止 |

`In progress` / `进行中` is a sidebar badge. It is not, by itself, a reason to hold the turn. `Waiting for input`, `Needs input`, and `Needs attention` are.

## Noise kept out of the answer

| Key | English | 简体中文 |
| --- | --- | --- |
| `GENERAL_DISCLAIMER_MESSAGE_VIEW_MESSAGE_O18_DEFAULT` | Gemini is AI and can make mistakes. | Gemini 是一款 AI 工具，其回答未必正确无误。 |
| `FACTUALITY_DISCLAIMER_NON_EEA_O18_WITHOUT_LINK_V3` | Gemini is AI and can make mistakes. | Gemini 是一款 AI 工具，其回答未必正确无误。 |
| `GENERAL_DISCLAIMER_MESSAGE_VIEW_MESSAGE_U18_DEFAULT` | Gemini isn’t human and can make mistakes, so double-check it. | Gemini 并非真人，其回答未必正确无误，请注意核查。 |
| `FACTUALITY_DISCLAIMER_NON_EEA_U18_WITHOUT_LINK_V3` | Gemini isn’t human. It can make mistakes, so double check it. | Gemini 不是真人。它的回答未必正确无误，请注意核查。 |
| `CHAT_FOOTER_BACKUP_BANNER_TEXT_FORMAT` | Files in your connected folders are backed up for this task. Backups are available for up to 24 hours or until you send your next prompt. | 已为本次任务备份关联文件夹中的文件。备份最多保留 24 小时，但发送下一条提示词后将不再可用。 |
| `CHAT_FOOTER_ON_DEMAND_BACKUP_BANNER_TEXT_FORMAT` | Files in connected folders and apps are backed up for this task. | 已为本次任务备份关联文件夹和应用中的文件。 |
| `CHAT_FOOTER_BACKUP_BANNER_TEXT_LINK` | View backups | 查看备份 |
| `RESPONSE_ACTIONS_COPY` | Copy response | 复制回复 |
| `RESPONSE_ACTIONS_LIKE` | Good response | 好评 |
| `RESPONSE_ACTIONS_DISLIKE` | Bad response | 差评 |
| `RESPONSE_ACTIONS_RETRY` | Regenerate | 重新生成 |
| `RESPONSE_ACTIONS_MORE` | More actions | 更多 |
| `RESPONSE_ACTIONS_COLLAPSE` / `EXPAND` | Collapse / Expand | Collapse / Expand |
| `THINKING_BUBBLE_COLLAPSED` | collapsed | 已收起 |
| `THINKING_BUBBLE_EXPANDED` | expanded | 已展开 |
| `COLLAPSIBLE_BLOCK_COLLAPSED_STATE` | Collapsed | 已收起 |
| `COLLAPSIBLE_BLOCK_EXPANDED_STATE` | Expanded | 已展开 |
| `RESPONSE_ACTIONS_SEE_THINKING_STEPS` | See thinking steps | 查看思考步骤 |

## Signed-out screen

Observed read-only on a logged-out Gemini.app window (`probe-ax --outline`):

| Item | English | 简体中文 |
| --- | --- | --- |
| Window title (`LOGIN_WINDOW_TITLE`) | `Gemini Sign In` | `登录 Gemini` |
| Heading (`LOGIN_WELCOME_MESSAGE`) | `Welcome to Gemini` | `欢迎使用 Gemini` |
| Button (`LOGIN_BUTTON_TITLE`) | `Sign in` | `登录` |
| Button (`CREATE_ACCOUNT_LINK_TITLE`) | `Create account` | `创建账号` |

There is no composer (`AXTextArea`) on this screen. `LiveGeminiAXDriver` checks for it before
creating a task, so dispatch fails fast with `Gemini.app 尚未登录…` instead of the generic
`新建对话后没有进入可输入状态`. `doctor` reports `登录: 未登录` and `ready: false`.

## Control identifiers seen in the AX tree

These are not localization keys.

| AXIdentifier | Role | Meaning |
| --- | --- | --- |
| `stop_button` | AXButton | Generation still running. Label `Stop` / `停止`. |
| `copy-button` | AXButton | `Copy response` on the assistant row. |
| `thumb-up-unselected` / `thumb-down-unselected` | AXButton | Good / Bad response. |
| `tab_stop_Allow` / `tab_stop_Cancel` / `tab_stop_Skip` | AXButton | Card decisions. Chinese builds use `tab_stop_允许`, `tab_stop_取消`, `tab_stop_跳过`, `tab_stop_拒绝`. |
| `code-widget-…` | AXButton | Code block. The fenced Markdown is `AXDescription`, not the short `AXValue`. |
| `sidebar.conversation.<ZCHATUUID>` | AXButton | Sidebar row. The suffix is `ZCHATUUID`. |

Answer text is the `AXGroup` `AXDescription` when that string is real Markdown. When the description is empty, the same words are on the sibling `AXStaticText` (`AXValue` keeps the characters, `AXDescription` keeps `**` markers). Fold controls are `AXButton` values `Collapsed` / `Expanded` / `已收起` / `已展开`.
