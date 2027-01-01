# Gemini.app UI catalog

Encyclopedia reference for the locally installed Gemini macOS client. Live AX values below were read from a running, signed-in `Gemini.app` without sending prompts, renaming chats, or changing settings. User content is replaced with placeholders such as `<chat-title>` and `sidebar.conversation.<uuid>`.

## Table of contents

1. [Version and environment baseline](#1-version-and-environment-baseline)
2. [Window and top-level layout](#2-window-and-top-level-layout)
3. [Menu bar and global keyboard shortcuts](#3-menu-bar-and-global-keyboard-shortcuts)
4. [Sidebar AX structure and conversation targeting](#4-sidebar-ax-structure-and-conversation-targeting)
5. [Main content area](#5-main-content-area)
6. [Interactive cards, approval popovers, status copy, and noise filters](#6-interactive-cards-approval-popovers-status-copy-and-noise-filters)
    - [6.6 Generated image cards](#66-generated-image-cards)
    - [6.7 Input image attachment](#67-input-image-attachment-pure-background-r2-exp)
7. [Engineering quick reference](#7-engineering-quick-reference)

---

## 1. Version and environment baseline

Scanned read-only from `/Applications/Gemini.app/Contents/Info.plist`.

| Field | Previous catalog | This scan | Change |
| --- | --- | --- | --- |
| `CFBundleShortVersionString` | `1.156.8.1774` | **`1.159.4.1815`** | version bump |
| `CFBundleVersion` | `1.156.8.1774` | **`1.159.4.1815`** | version bump |
| `CFBundleIdentifier` | `com.google.GeminiMacOS` | `com.google.GeminiMacOS` | unchanged |
| `LSMinimumSystemVersion` | not recorded | **`15.0`** | macOS 15+ |
| `CFBundleDisplayName` | Gemini | Gemini | unchanged |
| URL schemes | — | `googlegemini`, `comgooglegemini` | — |

`Contents/Resources` still has **no** `.loctable` or `.xcstrings`. Strings live in binary plists:

| File | Previous keys | Current keys |
| --- | --- | --- |
| `en.lproj/App.strings` | 4858 | **4931** |
| `en.lproj/Shared.strings` | 2041 | **2102** |
| `zh_CN.lproj/App.strings` | (same family) | **4931** |
| `zh_CN.lproj/Shared.strings` | (same family) | **2102** |

The bundle ships ~100 `.lproj` folders. `AppShortcuts.strings` is Shortcuts-app copy only.

Live process notes from this scan:

- Accessibility was trusted (`AXIsProcessTrusted == true`). Read-only `AXUIElementCopyAttributeValue` / `AXMenuBar` traversal did not require focusing Gemini.
- `AXApplication.AXPreferredLanguage` was `en`, so the live menu bar and most AX descriptions were English even when macOS was `zh-Hans-CN`.
- `AXEnhancedUserInterface` was `0`. The first idle snapshot exposed a flatter “Your Gemini” tree; after a sidebar collapse/restore the same window exposed the richer omnichat tree (`tab_stop_model_selector`, `copy-button`, `AXTableRow` timeline). Both identifier families are documented in §5 and §7.

Structural changes versus 1.156.8:

- Sidebar is the Shared Sidenav v2 layout: Search, Agent, New chat, Library / Images / Scheduled / Customize / Videos, Notebooks, All + task filter, conversation rows, Account and settings.
- Conversation search is a dedicated sheet (`janus.sidebarSearchSheet`), not an inline sidebar text field.
- Date-grouped History headers (`Today` / `Yesterday` / `Previous 7 Days`) were **not** present in the live outline. `DATE_TODAY` / `DATE_YESTERDAY` still exist in `App.strings`.
- Composer mode is readable from the placeholder (`Ask Gemini` vs `What’s next?`). `chat-input-mode-assign` was **not** in the live tree.
- Idle composer did not expose `send_button` or `stop_button`.

Runtime matching for cards and noise remains `GeminiUICatalog.swift`. Button labels match the whole label, so `Allow access to AI?` is a card title and not an Allow button.

---

## 2. Window and top-level layout

### 2.1 Window types

| Kind | `AXRole` | `AXSubrole` | `AXIdentifier` | How it appears |
| --- | --- | --- | --- | --- |
| Main chat window | `AXWindow` | `AXStandardWindow` | *(empty)* | Title pattern `Gemini — <chat-title>`. `AXMain` may be true even when Gemini is not frontmost. |
| Conversation search sheet | `AXWindow` | `AXStandardWindow` | `janus.sidebarSearchSheet` | ~440×554. Opened by `sidebar_header_search` or **Chats → Search**. |
| Presence / island overlays | `AXWindow` | `AXSystemDialog` | *(empty)* | Small untitled dialogs (~92×69, ~166×118). Hosting views were empty in this scan. |
| Signed-out / auth | `AXWindow` | `AXStandardWindow` | *(empty)* | Title `Gemini Sign In` / `登录 Gemini`. No composer. See §6.5. |
| Access-denied | `AXWindow` | — | — | Strings `LOGIN_ACCESS_DENIED_*`. Not live in this scan. |
| Open panel / folder picker | `AXWindow` | system panel | `open-panel` | Driver skips this identifier when choosing the main window. Not live in this scan. |
| Settings | in-app surface | — | — | **Gemini → Settings…** (`⌘,`). Not opened in this scan. |
| Mini Chat | separate window | — | — | **File → Open Mini Chat**, **View → Toggle Mini Chat**. Not live in this scan. |

`AXApplication` children in the signed-in idle state: the main window, optional system dialogs, and `AXMenuBar`.

### 2.2 Main window skeleton — sidebar expanded

Observed geometry: window ~734×923; sidebar pane ~243×907; `AXSplitter` width 0 with `AXValue` 251.

```
AXWindow  sub=AXStandardWindow  title="Gemini — <chat-title>"
└─ AXGroup  sub=AXHostingView
   └─ AXSplitGroup
      ├─ AXGroup  sub=AXHostingView          ← sidebar pane (~243 pt wide)
      │  ├─ AXButton  id=sidebar_header_search   desc=Search
      │  ├─ AXButton  id=sidebar_toggle          desc=Toggle Sidebar
      │  ├─ AXButton  desc=Gemini
      │  ├─ AXButton  desc=Agent                 AXSelected when Agent surface is current
      │  ├─ AXButton  desc=New chat
      │  ├─ AXScrollArea
      │  │  ├─ AXOutline  desc=Sidebar
      │  │  │  ├─ AXRow/AXCell  Library, Images, Scheduled, Customize, Videos
      │  │  │  ├─ AXRow  Notebooks (AXValue collapsed|expanded) + newNotebookButton
      │  │  │  ├─ AXRow  All (AXValue expanded) + sidebar.taskFilterMenu
      │  │  │  ├─ AXRow  AXButton id=sidebar.conversation.<uuid>
      │  │  │  └─ AXColumn id=ListColumn
      │  │  └─ AXScrollBar  AXVerticalOrientation  AXValue 0.0–1.0
      │  └─ AXMenuButton  desc=Account and settings
      ├─ AXSplitter
      └─ AXGroup  sub=AXHostingView          ← content pane
         ├─ AXUnknown  id=chat.turnNavigationScrubber
         ├─ AXButton   id=chat.scrollToBottomButton
         ├─ AXScrollArea
         │  └─ AXTextArea  desc=Ask Gemini | What’s next? | Assign a task
         ├─ AXButton  desc=Attach
         ├─ AXButton  desc=Remove  help=Remove this selection     ← folder chip, Task
         ├─ AXButton  <folder-chip>
         ├─ AXButton  desc=Share screen                          ← Task chip
         ├─ AXButton  id=tab_stop_model_selector
         ├─ AXButton  id=mic_button
         ├─ AXScrollArea  message timeline
         │  ├─ AXRow sub=AXTableRow   user / assistant turns
         │  └─ AXColumn id=content
         └─ AXUnknown × n   (idle composer chrome; often childless)
AXToolbar
├─ AXButton id=more_button
└─ AXButton id=omnichatOverviewButton
AXButton sub=AXCloseButton | AXMinimizeButton | AXFullScreenButton
```

### 2.3 Main window skeleton — sidebar collapsed

Observed after pressing `sidebar_toggle`. Split group kept a single content child spanning the full window width (~734 pt). Outline, search button, and conversation rows disappeared. The toggle moved into the toolbar.

```
AXWindow  sub=AXStandardWindow
└─ AXGroup  sub=AXHostingView
   └─ AXSplitGroup
      └─ AXGroup  sub=AXHostingView          ← full-width content (~734 pt)
         ├─ composer, chips, model selector, mic
         └─ message AXScrollArea / AXTableRow timeline
AXToolbar
├─ AXGroup
│  └─ AXButton id=sidebar_toggle             ← now in the toolbar, 44×44
├─ AXButton id=more_button
└─ AXButton id=omnichatOverviewButton
```

Restore path used in this scan: press `sidebar_toggle` again. After restore the split returned to sidebar ~243 pt + outline.

### 2.4 Predicates: expanded vs collapsed

Use these in order. Any one expanded signal is enough; collapsed is the conjunction of the negatives.

| State | Reliable predicates |
| --- | --- |
| **Expanded** | Any visible `sidebar.conversation.<uuid>` button (`frame > 1×1`); **or** any `AXOutline` exists (sidebar is the only outline in the window, language-independent); **or** `sidebar_header_search` exists. (Observed layout also has two `AXSplitGroup` panes ~200–280 pt wide, though `isSidebarCollapsed` does not rely on pane width.) |
| **Collapsed** | no visible `sidebar.conversation.*` button; **and** no `AXOutline`; **and** no `sidebar_header_search`; **and** `sidebar_toggle` parent chain includes `AXToolbar`. |

`sidebar_toggle` itself stays `AXButton`, identifier `sidebar_toggle`, description `Toggle Sidebar` / `Show Sidebar` / `Hide Sidebar` (ZH: `切换边栏` / `显示边栏` / `隐藏边栏` / `打开/关闭边栏` / `边栏`). Location is the discriminator, not the identifier. `GeminiUICatalog` defines `isSidebarExpandTitle`, `isSidebarCollapseTitle`, and `isSidebarToggleTitle` (including bare `边栏`), wired in `LiveGeminiAXDriver` (`GeminiAXDriver+Sidebar.swift`).

---

## 3. Menu bar and global keyboard shortcuts

Traversed `AXApplication.AXMenuBar` on 1.159.4.1815. Live titles were English (`AXPreferredLanguage = en`). Chinese equivalents come from `zh_CN` `App.strings`. Separator items are omitted.

Modifier decoding: `AXMenuItemCmdModifiers` bit 0 = Shift, bit 1 = Option, bit 2 = Control, bit 3 = Command **not** applied. Default is Command + `AXMenuItemCmdChar`. `AXMenuItemCmdVirtualKey` is listed when the character is empty or non-printing.

`AXEnabled` is the value observed while Gemini was in the background on an idle Agent conversation. Many Edit/Window items enable only when Gemini is key.

### 3.1 Actionable Gemini menus

| Path | English | 简体中文 | Shortcut | Enabled (idle, background) | Engineering purpose |
| --- | --- | --- | --- | --- | --- |
| Gemini → About Gemini | About Gemini | — | — | true | About panel |
| Gemini → Settings… | Settings… | 设置… | `⌘,` | true | Preferences / settings |
| Gemini → Check for Updates… | Check for Updates… | 检查更新… | — | true | Updater |
| Gemini → Hide Gemini | Hide Gemini | — | `⌘H` | true | Hide app |
| Gemini → Quit Gemini | Quit Gemini | 退出 Gemini | `⌘Q` | true | Quit |
| **File → Agent** | Agent | — | **`⇧⌘X`** | true | Open / switch to Agent surface |
| **File → New Chat** | New Chat | 发起新对话 | **`⇧⌘O`** | true | New conversation |
| File → Open Mini Chat | Open Mini Chat | 打开迷你对话 | `⌥Space` (`vk=49`, mods=10) | true | Mini chat window |
| File → Open App | Open App | 打开应用 | `⌥⇧Space` (`vk=49`, mods=11) | true | Main app window |
| File → Close | Close | — | `⌘W` | **false** (background) | Close window |
| File → Close All | Close All | — | `⌥⌘W` | true | Close all windows |
| Edit → Next Model | Next Model | 下一个模型 | **`⇧⌘]`** | true | Cycle model forward |
| Edit → Previous Model | Previous Model | 上一个模型 | **`⇧⌘[`** | true | Cycle model backward |
| Edit → Find… | Find… | 查找… | `⌘F` | true | Find **in the current chat** |
| Edit → Find Next | Find Next | 查找下一项 | `⌘G` | true | Next in-chat match |
| Edit → Find Previous | Find Previous | 查找上一项 | `⇧⌘G` | true | Previous in-chat match |
| **View → Toggle Sidebar** | Toggle Sidebar | 打开/关闭边栏 | **`⌃⌘S`** | true | Expand / collapse sidebar |
| View → Toggle Mini Chat | Toggle Mini Chat | 打开/关闭迷你对话 | `⌘\` | true | Mini chat |
| **View → Switch to Chat** | Switch to Chat | 切换到对话 | **`⌘.`** | **false** on Agent surface | Switch Agent/Task → Chat |
| View → Reload | Reload | 重新加载 | `⌘R` | true | Reload chats |
| View → Toggle Antigravity | Toggle Antigravity | 开启/关闭 Antigravity | `⇧⌘A` | true | Code / Antigravity mode |
| View → Make Text Bigger / Normal / Smaller | … | 将文字调大 / 正常 / 调小 | `⌘+` / `⌘0` / `⌘-` | true | Zoom |
| **Chats → Search** | Search | 搜索 | **`⇧⌘F`** | true | Conversation search sheet |
| Chats → View All Chats | View All Chats | 查看所有对话 | — | true | Full chat list |
| Chats → Recent | Recent | 近期对话 | — | false | Section header |
| Chats → `<chat-title>` | recent titles | — | `⌘1` … `⌘9` | true | Jump to recent chat |
| Window → Minimize | Minimize | — | `⌘M` | false (background) | Miniaturize |
| Help → Gemini Help | Gemini Help | Gemini 帮助 | — | true | Help |
| Help → Send Feedback | Send Feedback | 发送反馈 | `⇧⌘I` | true | Feedback |
| Help → Log out… | Log out… | 退出… | — | true | Sign out |

`View → Switch to Task` (`MENU_SWITCH_TO_TASK`, 切换到任务) is in the strings table. The live View menu showed **Switch to Chat** disabled, which matches an Agent/Task surface.

There is **no** menu item for Stop Generation, Rename, Delete, Pin, or Connect Folder. Those live on composer chrome, conversation `AXShowMenu`, and the folder chip / Attach menus.

### 3.2 Standard macOS menus (abbreviated)

Apple, Edit clipboard, Window tiling, and Help legal items follow system conventions. Do not record Recent Items contents or the logout item that embeds the macOS account name.

| Path | Shortcut | Notes |
| --- | --- | --- |
| Edit → Undo / Redo | `⌘Z` / `⇧⌘Z` | disabled when idle in background |
| Edit → Cut / Copy / Paste / Select All | `⌘X` `⌘C` `⌘V` `⌘A` | disabled when idle in background |
| Edit → Paste and Match Style | `⇧⌘V` | enabled |
| Window → Minimize All | `⌥⌘M` | enabled |
| Window → Move & Resize | Control-arrow family | mostly disabled while backgrounded |

### 3.3 Highlighted automation entry points

| Goal | First choice | Fallback |
| --- | --- | --- |
| New Chat | `File → New Chat` `⇧⌘O` (`isNewChatMenuItem`: localized title or shortcut `AXMenuItemCmdChar="O"` + `AXMenuItemCmdModifiers=1`) | sidebar `New chat` (checked before menu bar) |
| Agent / Task surface | `File → Agent` `⇧⌘X` | sidebar `Agent` |
| Chat surface | `View → Switch to Chat` `⌘.` | composer placeholder `Ask Gemini` |
| Next / previous model | `Edit → Next Model` `⇧⌘]` (`isNextModelMenuItem`: localized title or shortcut `AXMenuItemCmdChar="]"` + `AXMenuItemCmdModifiers=1`) / `Previous Model` `⇧⌘[` (`isPreviousModelMenuItem`: localized title or shortcut `AXMenuItemCmdChar="["` + `AXMenuItemCmdModifiers=1`) | `tab_stop_model_selector` |
| Toggle sidebar | `sidebar_toggle` (`AXIdentifier` first) | `View → Toggle Sidebar` `⌃⌘S` (`isSidebarToggleMenuItem`: localized title or shortcut `AXMenuItemCmdChar="S"` + `AXMenuItemCmdModifiers=4`, rejecting explicit opposite `Hide`/`Show` titles) |
| Search conversations | `Chats → Search` `⇧⌘F` | `sidebar_header_search` |
| Find in current chat | `Edit → Find…` `⌘F` | — |
| Stop generation | composer `stop_button` when present | `isStopButton` exact fallback `Stop` / `停止` / `Stop response` / `停止回答` (never overrides `send_button`; wired in `GeminiAXDriver+ElementCache.swift`) |
| Rename / Pin / Delete | conversation `AXShowMenu` | strings in §4.6 |
| Connect folder | composer folder chip / Attach | `CHAT_INPUT_CONNECTED_FOLDER` = Folders / 文件夹 |

---

## 4. Sidebar AX structure and conversation targeting

### 4.1 `sidebar_toggle`

| Attribute | Expanded | Collapsed |
| --- | --- | --- |
| `AXRole` | `AXButton` | `AXButton` |
| `AXIdentifier` | `sidebar_toggle` | `sidebar_toggle` |
| `AXDescription` | `Toggle Sidebar` | `Toggle Sidebar` |
| `AXHelp` | `Toggle Sidebar (⌃⌘S)` | `Toggle Sidebar (⌃⌘S)` |
| Actions | `AXPress` | `AXPress` |
| Parent | sidebar `AXGroup` / `AXHostingView` | `AXToolbar` group |
| Size | 44×44 | 44×44 |

Header neighbor when expanded: `sidebar_header_search` immediately to the left of the toggle.

### 4.2 Search and filter controls

Conversation search is **not** an inline `AXTextField` inside the sidebar. Three entry points exist:

| Entry | AX path | Identifier | Role | Mechanics |
| --- | --- | --- | --- | --- |
| Sidebar header button | Main → sidebar pane → header | `sidebar_header_search` | `AXButton` | `AXDescription=Search`, `AXHelp=Search chats (⇧⌘F)`. `AXPress` opens the sheet. |
| Menu | `Chats → Search` | `menuAction:` | `AXMenuItem` | Shortcut `⇧⌘F`. Same sheet. |
| In-chat find | `Edit → Find…` | `menuAction:` | `AXMenuItem` | Shortcut `⌘F`. Finds inside the open transcript, not the chat list. |

Search sheet (live):

```
AXWindow  sub=AXStandardWindow  id=janus.sidebarSearchSheet
└─ AXGroup  sub=AXHostingView
   └─ AXGroup  id=gemini_search_view
      ├─ AXTextField  id=gemini_search_text_field   placeholder=Search
      ├─ AXButton     id=gemini_search_close_button  desc=Close
      ├─ AXHeading    desc=Recent
      └─ AXScrollArea
         └─ AXButton  id=gemini_search_row_c_<id>   desc=<chat-title>
```

Dismiss with `gemini_search_close_button` (`AXPress`) or `AXCancel` on the sheet. Do not type into the field during a read-only probe.

Task-state filter (sidebar, expanded only):

| Attribute | Value |
| --- | --- |
| `AXIdentifier` | `sidebar.taskFilterMenu` |
| `AXRole` | `AXButton` |
| `AXDescription` | `Filter chats by task state, All` (suffix tracks the current filter) |
| `AXHelp` | `Opens a menu` |
| Neighbor | section button `All` with `AXValue=expanded` |

Filter labels from strings: `All` / `全部`, `In progress` / `进行中`, `Needs attention` / `需要注意`, `Ready` / `准备就绪`. `AXPress` succeeded in this scan; the popup menu did not remain in the AX tree long enough to enumerate items.

### 4.3 Outline hierarchy (expanded)

Live `AXOutline` (`AXDescription=Sidebar`, `AXRoleDescription=list`):

| Order | Row content | AX notes |
| --- | --- | --- |
| 0 | empty / spacer hosting view | height ~0–19 |
| 1 | `Library` | `SIDEBAR_MY_STUFF_TITLE` |
| 2 | `Images` | help `Explore image generation templates` |
| 3 | `Scheduled` | `SIDEBAR_SCHEDULED_TITLE` |
| 4 | `Customize` | `JANUS_SIDEBAR_CUSTOMIZE_TITLE` |
| 5 | `Videos` | help `Explore video generation templates` |
| 6 | `Notebooks` + `newNotebookButton` | section `AXValue` `collapsed` / `expanded` |
| 7 | `All` + `sidebar.taskFilterMenu` | section `AXValue` `expanded` |
| 8… | `sidebar.conversation.<uuid>` | pinned rows use description `<chat-title>, Pinned` |
| last | trailing empty rows | virtualization padding |

`AXRows` ≈ 63, `AXVisibleRows` ≈ 22, conversation buttons ≈ 52. About **16** conversation buttons had a non-zero frame in the viewport; off-screen buttons reported `0×0`.

Pinned / Tasks / date headers:

- Pinned state is on the **row button description** (`SIDEBAR_PINNED_CHAT_FORMAT` = `%@, Pinned` / `%@，已固定`), not a separate `Pinned` section header in this scan.
- `SIDEBAR_TASKS_TITLE` (`Tasks` / `任务`) and `SIDEBAR_RECENT_TASKS_SECTION_TITLE` exist in strings. The live outline used `All` + task filter rather than a `Tasks` header.
- `DATE_TODAY` / `DATE_YESTERDAY` exist; live outline had **no** Today / Yesterday / Previous 7 Days headers.

Footer: `AXMenuButton` `Account and settings` (`SIDEBAR_USER_PROFILE_A11Y_LABEL`).

Above the outline, outside the scroll area: `Gemini`, `Agent` (`AXSelected=true` on the Agent surface), `New chat`.

### 4.4 Conversation row `sidebar.conversation.<id>`

| Attribute | Observed |
| --- | --- |
| `AXRole` | `AXButton` |
| `AXIdentifier` | `sidebar.conversation.<ZCHATUUID>` |
| `AXTitle` | empty |
| `AXDescription` | `<chat-title>` or `<chat-title>, Pinned` |
| `AXRoleDescription` | same as the chat title (treat as user content) |
| `AXValue` | empty / unused for selection |
| `AXSelected` | **not in the attribute list** on the flatter idle snapshot; **`true` on the current row button** after the richer tree appeared |
| Parent `AXCell.AXSelected` | `false` |
| Parent `AXRow.AXSelected` | `false` |
| `AXOutline.AXSelectedRows` | **count 0** even when a conversation button reported selected |
| Actions | `AXPress`, `AXShowMenu` |

**Selection rule for 1.159.4:** prefer `AXSelected` on the `AXButton` whose identifier is `sidebar.conversation.<uuid>`. Do not require `AXRow.AXSelected` or `AXOutline.AXSelectedRows`. Keep the older row/cell walk as a fallback for builds that still publish selection on the parent. Window title `Gemini — <chat-title>` confirms the open chat but is not a stable identifier.

Off-screen rows remain in `AXChildren` with frame `0×0`. Hit-testing and `AXPress` should use a button whose frame width is > 1, or scroll first.

### 4.5 Virtualized list and scrollbar

| Property | Sidebar list | Message timeline |
| --- | --- | --- |
| Container | `AXScrollArea` → `AXOutline` | `AXScrollArea` → `AXTableRow`s + `AXColumn id=content` |
| Vertical bar | `AXScrollBar` `AXVerticalOrientation` | same |
| `AXValue` range | `0.0` … `1.0` (idle top = `0`) | `0.0` … `1.0` (bottom ≈ `0.99`) |
| `AXMinValue` / `AXMaxValue` | not published | not published |
| Viewport | ~16 conversation buttons with non-zero frames; ~22 visible outline rows | last assistant footer buttons become 44×44 when on-screen; earlier turns report `0×0` |
| Lazy load | off-screen conversation buttons stay in the tree at `0×0`; scrolling changes which frames are non-zero | same pattern for turn rows |
| Driver step | existing driver uses `0.18` page steps and restores the original `AXValue` | `chat.scrollToBottomButton` when not at bottom |

Setting `AXValue` on the sidebar bar is a write. A read-only probe should only **read** the value.

### 4.6 Context menu / overflow & verified deletion flow

Conversation buttons (`AXButton`, `AXIdentifier = sidebar.conversation.<ZCHATUUID>`) advertise `AXShowMenu` and `AXPress`. There is no persistent `...` overflow button on the conversation row in the live tree; `AXShowMenu` is the overflow path.

**Temporary Chat boundary (live verified on `1.159.4.1815`):** Task mode has no Temporary Chat entry point; entering Temporary Chat from Chat mode removes `chat-input-mode-toggle` and disables `View → Switch to Task` (`AXEnabled=false`). Cleanup therefore relies on explicit `gc-chats --apply` sweeps rather than Temporary Chat: by default (`GEMINI_TASK_ACP_DELETE_ON_CLOSE=off`), `session/close` marks non-empty delegated records with `closedAt` (zero AX, zero focus steal) so default-age `gc-chats` can reclaim them immediately; opt-in `delegated` / `all` enables automatic AX deletion on `session/close` (falling back to `closedAt` if deletion fails or exceeds budget).

**Current safety requirements**. Pin the original application, main window and unique visible sidebar row. Deletion may use the pinned window’s sidebar toggle and scroll controls. It skips application-wide menu toggles and search because those can affect another window. A partial scan or any pre-existing menu or sheet blocks ShowMenu. Try in the background first. Activation requires a settled request and a clean new baseline. Only a unique new menu parented to that row and a unique new confirmation sheet parented to that window can authorize the corresponding enabled action. Recheck controls, DB ownership, registry and budget before each press. Other windows and root menus can veto but cannot authorize. The stricter ownership requirements still need live validation.

- The row suffix must match the local UUID (with or without `c_`). Robin aliases can reveal a conflict but cannot authorize a press. Each parent hop must agree with the original window. An intervening window, application, or competing conversation button stops the attempt.
- Scan attached `AXSheets` even when absent from `AXChildren`, deduplicating by AX identity. Within the polling deadline, an owned menu or titled sheet may wait for its action to appear or become enabled. Replacing that container invalidates the attempt. Every nonempty action label must agree with the localized action and its identifier. Empty labels alone never authorize a press.
- Viewport and sidebar scroll checks run once in preflight. After the application scan, registry checks, and trusted re-read of the chosen control, a pin pass re-checks only the fixed row/window references and parent chains without another sidebar traversal. `AXStringRead` treats `cannotComplete` and malformed values as faults for menu items, confirm buttons, and conflicting sidebar rows; empty/absent values stay distinct from faults. After DB and registry checks, repeat the UI snapshot before each press. Both submit and deletion can dismiss a unique original-window orphan only with `AXCancel` on the sheet and cross-check that no matching sheet remains in `AXChildren`. They stop if dismissal cannot be verified. Scroll and sidebar restoration use the original window and skip writes after a main-window change.

**Historical AX observations (`1.159.4.1815`):**

1. **Locate row:** `AXButton` with `AXIdentifier = sidebar.conversation.<ZCHATUUID>` (via `findConversation`).
2. **Activate & open menu:** Activate `Gemini.app` inside `FocusGuard` / `preservingFocus`, then perform `AXShowMenu` asynchronously on the row button. On `1.159.4.1815`, `AXShowMenu` returns `kAXErrorCannotComplete` (`-25204`) even when the context menu opens normally—never treat `-25204` alone as failure; poll `AXApplication` for a visible `AXMenu`.
3. **Click Delete item:** `GeminiUICatalog.isDeleteMenuItem` requires `AXIdentifier` to be `"performAction"`, `"delete"`, or empty (rejecting known non-delete identifiers such as `"otherAction"` even if copy says `Delete`), and exact localized title/description `Delete` / `删除` (`SIDEBAR_ROW_ACTIONS_CHATS_DELETE_TITLE`), then `AXPress`.
4. **Confirm sheet:** The confirmation dialog is an `AXSheet` (`AXDescription == "alert"`, not a separate `AXWindow`) containing `AXStaticText` `Delete this chat?` (also compatible with `Delete this task?` / `要删除此对话吗？` / `要删除此任务吗？`):
   - **Cancel button:** `AXButton`, `AXIdentifier = action-button-2`, `AXDescription = Cancel` (Chinese `取消`) — explicitly excluded.
   - **Confirm button:** `AXButton`, `AXIdentifier = action-button-1`, `AXDescription = Delete` (Chinese `删除`) — press to confirm.
5. **Verify disappearance:** Poll read-only `ChatInfo2.store` (`ZCHATINFOSTOREDMODEL WHERE ZCHATUUID = ?`) until the row disappears completely (measured ~4.6 s live).

Item titles from strings:

| Key | English | 简体中文 / note |
| --- | --- | --- |
| `SIDEBAR_ROW_ACTIONS_CHATS_RENAME_TITLE` | Rename | Rename (zh Shared same) |
| `SIDEBAR_ROW_ACTIONS_CHATS_PIN_TITLE` | Pin | Pin |
| `SIDEBAR_ROW_ACTIONS_CHATS_UNPIN_TITLE` | Unpin | Unpin |
| `SIDEBAR_ROW_ACTIONS_CHATS_DELETE_TITLE` | Delete | 删除 / Delete |
| `SIDEBAR_ROW_ACTIONS_CHATS_MARK_AS_READ_TITLE` | Mark as read | Mark as read |
| `SIDEBAR_ROW_ACTIONS_CHATS_MARK_AS_UNREAD_TITLE` | Mark as unread | Mark as unread |
| `RENAME_CONVERSATION_ALERT_TITLE` | Rename this chat | 重命名此对话 |
| `RENAME_CONVERSATION_ALERT_CONFIRM_BUTTON_TITLE` | Confirm | 确认 |

---

## 5. Main content area

### 5.1 Top toolbar

| Element | Identifier | Role | Live description | Notes |
| --- | --- | --- | --- | --- |
| Window title | — | `AXWindow.AXTitle` | `Gemini — <chat-title>` | User content; do not log. |
| More | `more_button` | `AXButton` | `More actions` | Toolbar, always present in the richer tree. |
| Overview | `omnichatOverviewButton` | `AXButton` | `Overview panel` | `OMNICHAT_OVERVIEW_PANEL_LABEL` |
| Turn scrubber | `chat.turnNavigationScrubber` | `AXUnknown` | `Chat turn navigation, N turns` | Count is session-specific. |
| Scroll to bottom | `chat.scrollToBottomButton` | `AXButton` | `Scroll to bottom` | Shown when the timeline is not pinned to the latest turn. |
| Model | `tab_stop_model_selector` | `AXButton` | `<model>, Choose model` | Live example: `Neon, Choose model`. Help `Next model (⇧⌘])`. |
| Presence spark | `your_gemini_presence_spark` | `AXButton` | `Gemini` | Seen on the flatter idle snapshot; `AXValue=Resting`. |
| Task pill | `your_gemini_current_task_pill_accessibility` | `AXButton` | `Agent` / `Working on it` | 1×1 in that snapshot; help `Opens what Gemini is working on.` |

The AppKit `AXToolbar` itself has no title text. Chat title lives on the window.

### 5.2 Message scroll area

Richer omnichat tree (current):

```
AXScrollArea
└─ AXGroup
   ├─ AXRow sub=AXTableRow          ← user turn
   │  └─ AXCell
   │     └─ AXGroup sub=AXHostingView
   │        └─ AXHeading  id=userMessage.expandButton
   │           desc=<user-prompt>  help=Show more, Show more
   ├─ AXRow sub=AXTableRow          ← assistant turn
   │  └─ AXCell
   │     └─ AXGroup sub=AXHostingView
   │        ├─ AXButton  AXValue=Collapsed|Expanded     ← thinking / fold
   │        ├─ AXStaticText  desc=<markdown> value=<plain>
   │        ├─ AXGroup desc=<answer markdown>
   │        │  ├─ AXTextArea                            ← answer / code body
   │        │  ├─ AXUnknown sub=AXTextAttachment
   │        │  └─ AXButton id=copy-button desc=Copy table
   │        ├─ AXButton id=code-widget-…                ← fenced code
   │        └─ AXGroup  footer
   │           ├─ AXButton id=thumb-up-unselected    desc=Good response
   │           ├─ AXButton id=thumb-down-unselected  desc=Bad response
   │           ├─ AXButton desc=Regenerate           ← last turn
   │           ├─ AXButton id=copy-button desc=Copy response
   │           └─ AXButton desc=More actions
   ├─ AXRow  footer / disclaimer / backup banner
   │  ├─ AXLink title=View backups
   │  └─ AXGroup desc=Gemini is AI and can make mistakes.
   └─ AXColumn id=content
```

User vs assistant:

- User turns are short `AXTableRow`s whose heading is the prompt. Long prompts expose `userMessage.expandButton` with help `Show more`.
- Assistant turns are tall rows. Answer text is on `AXGroup.AXDescription` and/or sibling `AXStaticText` (`AXValue` plain, `AXDescription` may keep Markdown markers).
- Thinking / tool folds are `AXButton` with `AXValue` `Collapsed` / `Expanded` (and localized `已收起` / `已展开`). Live scan saw `Collapsed` only.

Code blocks:

- Identifier family `code-widget-…` (sometimes concatenated with download/copy ids).
- Fenced Markdown is `AXDescription`, not the short `AXValue`.
- `copy-button` with description `Copy table` copies a table; `Copy response` copies the turn.
- Flatter snapshot used `code-widget-copy-button` / `code-widget-download-button`.

Footer actions (richer tree): `thumb-up-unselected`, `thumb-down-unselected`, `copy-button`, `Regenerate`, `More actions`. The flatter snapshot used `your_gemini_reply_reaction_thumbs_up` / `your_gemini_reply_reaction_thumbs_down`. `GeminiUICatalog.isAssistantThumbButton` checks `AXIdentifier` (`thumb-up`/`thumb-down`/`thumbs_up`/`thumbs_down`) first before localized labels (`Good response`/`Bad response`/`好评`/`差评`/`答得好`/`答得不好`).

Citations are `AXLink` / `AXTextLink`. Treat link titles as user or third-party content.

Off-screen footer buttons keep identifiers but report frame `0×0`. Scroll the timeline before pressing them.

### 5.3 Composer (input area)

| Control | Identifier | Role | Live / string predicate |
| --- | --- | --- | --- |
| Prompt field | *(none)* | `AXTextArea` inside `AXScrollArea` | Chat: `AXDescription` `Ask Gemini` / `问问 Gemini`. Agent/Task: `What’s next?` / `What's next?` / `接下来做什么` (optional `？`), plus `Assign a task` / `分配任务`. Help: `Enter your prompt for Gemini. Type @ for connectors, skills and more.` |
| Placeholder static text | — | `AXStaticText` | Same placeholder string when the field is empty. |
| Attach | *(none)* | `AXButton` | `AXDescription=Attach`, help `Add files, screenshots, or photos` |
| Mic | `mic_button` | `AXButton` | `Voice input`, help `Use microphone (⌘D)` |
| Send | `send_button` | `AXButton` | **Not present** while empty. `isSendButton`: identifier first (rejects `stop_button`), then exact `Send` / `发送` (wired in `GeminiAXDriver+ComposerSend.swift` via `findSendButton`). |
| Stop | `stop_button` | `AXButton` | **Not present** while idle. `isStopButton`: identifier first (rejects `send_button`), then exact `Stop` / `停止` / `Stop response` / `停止回答` (wired in `GeminiAXDriver+ElementCache.swift` via `findStopButton`/`cachedStopButton`). |
| Model | `tab_stop_model_selector` | `AXButton` | `isModelSelector` matches `Choose model` / `Select model` / `选择模型` in description, or `Next model` / `下一个模型` in help. |
| Folder chip | *(none)* | `AXButton` | Chip description is the folder basename. |
| Remove folder | *(none)* | `AXButton` | `isRemoveFolder`: exact `Remove this selection` / `移除此选择`, `移除` + help containing `选择`, or EN fallback `Remove` (case-insensitive) + help containing `selection`. |
| Share screen | *(none)* | `AXButton` | `Share screen` / `共享屏幕`. |
| Mode toggle | `chat-input-mode-assign` | — | **Not in the live 1.159.4 tree.** |

**Chat vs Task / Agent predicate (1.159.4):**

1. Composer `AXTextArea.AXDescription` contains `What’s next?` / `接下来做什么？` / `Assign a task` / `分配任务` → Task/Agent.
2. Composer description is `Ask Gemini` / `问问 Gemini` → Chat.
3. Folder chip (`Remove this selection`) or `Share screen` chip present → Task/Agent.
4. Sidebar `Agent` button `AXSelected == true` → Agent surface.
5. Legacy: `chat-input-mode-assign` if a future or older build exposes it.
6. Menu: `View → Switch to Chat` enabled ⇒ currently Task; disabled ⇒ already Chat.

Connected-folder backup banner (noise, §6.4) appears above the composer after folder work. Link title `View backups` / `查看备份`.

`AXUnknown` nodes sit in the composer band. On the flatter snapshot they had no children and hid send/model controls. Prefer identifiers from the richer tree; if those are missing, fall back to menu actions in §3.3.

---

## 6. Interactive cards, approval popovers, status copy, and noise filters

All keys below were re-read from 1.159.4 `App.strings` / `Shared.strings`. Existing catalog keys are still present. `%@`, `%1$@`, and `{count, plural, ...}` are format placeholders.

Chinese response-action copy changed in this build: `复制回复` → `复制回答`, `好评` → `答得好`, `差评` → `答得不好`, `更多` → `更多操作`. Backup banners gained a trailing `%@` (the `View backups` link).

### 6.1 Approval and confirmation cards

> **Detection vs actuation (DB-first):** Consent detection and structured card payload come **100% from `ChatInfo2.store`** (`f19.f1.f24` `action_card_content` + `f31.f5.f1 = 2` `goal = blocked` + `!remyTaskComplete` + `!wasStopped`). AX is used **only as a pure-background click actuator** after the user decides — matching localized and shortcut-suffixed button labels (e.g. `Allow ⌘↵`, `Cancel Esc`, `允许`, `跳过`, `拒绝`) in addition to the base labels and `tab_stop_*` identifiers below.

**ACP single-scope enforcement:** `Allow for this chat` / `Always allow` / `在此对话中允许` / `始终允许` are classified as `expandedScopeAllowLabels`. They are never clicked for ACP `allow-once`, and Deny / defensive Cancel never match them. Cards that expose only expanded-scope allow plus Cancel fail closed with `expanded-scope-allow-blocked` (zero presses) while Deny still works.

**Run Command parsing:** English `Run Command` cards require an exact section line `Command` (case-sensitive); Chinese `运行命令` cards require exact `命令`. Unknown pre-label command lines are kept in the parsed target (fail closed). Secondary folder sheets are matched to the DB folder target before Allow/Deny is pressed (at most one press per dialog).

| Key | English | 简体中文 | Kind | Allow | Deny |
| --- | --- | --- | --- | --- | --- |
| `InlineConfirmationAllowAccessToFolderTitleFormat` | Allow access to %@? | 要授予对“%@”的访问权限吗？ | folder / `read` | Allow / 允许 | Cancel / 取消 |
| `InlineConfirmationFolderAccessDisclaimer` | Allow Gemini to see and control this folder to complete your task? | 要允许 Gemini 为完成任务而查看和控制此文件夹吗？ | folder | Allow | Cancel |
| `InlineConfirmationFolderAccessDisclaimerFormat` | Allow Gemini to see and control %@ to complete your task? | 要允许 Gemini 为完成任务而查看和控制“%@”吗？ | folder | Allow | Cancel |
| `CONNECTED_FOLDERS_ADD_FOLDER_TITLE` | Allow Gemini to access files in %@? | 要允许 Gemini 访问“%@”中的文件吗？ | folder | `CONNECTED_FOLDERS_ALLOW_BUTTON` Allow / 允许 | `CONNECTED_FOLDERS_CANCEL_BUTTON` Cancel / 取消 |
| `CONNECTED_FOLDERS_ADD_FOLDER_MESSAGE` | By allowing, Gemini will be able to work on tasks with this folder, including sharing the content of this folder with third parties. | 如果你选择允许，Gemini 将能够处理与此文件夹相关的任务，包括与第三方共享此文件夹的内容。 | folder | Allow | Cancel |
| `CONNECTED_FOLDERS_ADD_SYSTEM_FOLDER_TITLE` | Allow Gemini to access files in an important System folder? | 要允许 Gemini 访问重要系统文件夹中的文件吗？ | folder | Allow | Cancel |
| `PERMISSION_MODAL_FILES_AND_FOLDERS_TITLE` | Allow access to folders | 允许访问文件夹 | folder | Continue / 继续 | Not now / 以后再说 |
| `MENTIONS_CONVERGENCE_CONNECT_FOLDERS_TITLE` | Connect folders | 关联文件夹 | folder | — | — |
| `InlineConfirmationSearchFoldersTitle` | Search your folders? | Search your folders? | folder | Allow | Cancel |
| `InlineConfirmationSearchFoldersBody` | Allow Gemini to search file and folder names on your Mac to find relevant folders? | *(same English in zh_CN)* | folder | Allow | Cancel |
| `FOLDER_DROP_SWITCH_TO_TASK_SINGLE_TITLE` | Allow Gemini to access files in %@? | 要允许 Gemini 访问“%@”中的文件吗？ | folder | Allow | Cancel |
| `InlineConfirmationRunCommandTitle` | Run Command | 运行命令 | execute | Allow once / 允许一次 | Cancel |
| `MCPConfirmationRunToolTitleFormat` | Run %@? | 要运行“%@”吗？ | execute | Allow | Cancel / Skip |
| `InlineConfirmationGuardianAgentQuestion` | Let Gemini take this action to complete your task? | 要让 Gemini 执行此操作来完成任务吗？ | execute | Allow | Cancel |
| `InlineConfirmationToolAuthorizationTitleFormat` | Allow Gemini to use %@? | 要允许 Gemini 使用“%@”吗？ | execute | Allow | Cancel |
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
| `MessagesConfirmationUseMessagesBody` | Allow Gemini to use Apple Messages on your machine? | 要允许 Gemini 在设备上使用 Apple 的“信息”应用吗？ | message | Allow | Cancel |
| `MessagesConfirmationUseToolTitleFormat` | Use %@? | 要使用“%@”吗？ | message | Allow | Cancel |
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
| `VegaBrowserStopTaskConfirmationTitle` | Stop task? | 要停止任务吗？ | browser | — | — |
| `VegaTaskDeleteConfirmationTitle` | Delete this scheduled task? | 要删除此定时任务吗？ | task | — | — |

`DESKTOP_TOOL_*` progress labels (not cards): Checking command status / 检查命令状态, Connecting folders / 正在关联文件夹, Downloading from Drive / 正在从云端硬盘下载, Running MCP tool / 正在运行 MCP 工具, Exporting from Drive / 正在从云端硬盘导出, Finding by name / 按名称查找, Finding folders / 正在查找文件夹, Grepping / Grep 搜索, Installing skill / 正在安装 skill, Listing directory / 列出目录, Listing MCP servers / 正在列出 MCP 服务器, Listing skills / 列出技能, Looking up skills / 查找技能, Managing background tasks / 管理后台任务, Replacing files content / 替换文件内容, Saving skill / 正在保存 skill, Reading file / 正在读取文件, Replacing file content / 替换文件内容, Running command / 运行命令, Running Python / 正在运行 Python, Scheduling a timer / 预设定时器, Sending command input / 发送命令输入, Starting MCP server / 正在启动 MCP 服务器, Uploading to Drive / 正在上传到云端硬盘, Viewing file / 查看文件, Writing file / 写入文件.

Card decision identifiers seen on older builds: `tab_stop_Allow` / `tab_stop_Cancel` / `tab_stop_Skip`. Chinese builds use `tab_stop_允许`, `tab_stop_取消`, `tab_stop_跳过`, `tab_stop_拒绝`. When acting as a pure-background click actuator, match both bare labels and shortcut-suffixed labels (`Allow ⌘↵`, `Cancel Esc`, `允许`, `跳过`, `拒绝`). No approval card was on screen during this scan.

#### Mid-turn backup-failure alert (`CONFIRMATION_TYPE_BACKUP_FAILURE`)

When a connected folder exceeds the backup limit (e.g. 100,000 files), `Gemini.app`'s local backup daemon (`BackupDaemon`) can display an inline alert card **mid-turn** even while the DB still holds the underlying pending `f24` command/folder card:

- **Observed English copy:** title `Backup can’t be completed`, detail `“<folder>” is over the 100,000-file backup limit`, prose `To back up files, connect a smaller folder with just the files Gemini needs. You can also continue without a backup.`, settings hint `Manage alerts for failed backups in Settings`.
- **Chinese equivalents (`backupFailureAlertTexts`):** `无法完成备份` / `备份无法完成` / `备份失败` / `超过 100,000 个文件的备份限制` / `管理备份失败`.
- **Buttons:** `Stop` (`Esc`) and `Continue` (`⌘↩`) — localized `停止` / `继续`. Does **not** expose `Allow`, `Deny`, `Cancel`, or `Not now`.
- **Strict matching guard (`GeminiUICatalog.isBackupFailureAlertCard`):** invoked only when `resolveToolCard` runs with `allow == true`, `!isHostLevelConsent`, and `scanCards` returned `card-not-found:s0/c0/o0`. Requires explicit backup-failure copy (or `backup`/`备份` paired with `100,000`), exactly one `Continue`/`继续` button, at least one non-composer `Stop`/`停止` button, zero `Allow`/`Deny`/`Cancel`/`Not now`/expanded-scope buttons, and no TCC/Full Disk Access/System Settings/tool-card copy (`backupFailureExcludedTexts`). Pressing `Continue` returns `backup-alert-dismissed` (never `ok: true`), re-checks DB/chat identity before pressing, and is capped by `ApprovalClickCoordinator.maxBackupAlertDismissals` (`3`).

### 6.2 Turn status that must not end the turn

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
| `SIDEBAR_TASK_BADGE_READY` | Ready | 准备就绪 |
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
| `CHAT_INPUT_STOP_RESPONSE` | Stop response | 停止回答 |

`In progress` / `进行中` is a sidebar badge. It is not, by itself, a reason to hold the turn. `Waiting for input`, `Needs input`, and `Needs attention` are.

### 6.3 Control identifiers seen in the AX tree

These are not localization keys.

| AXIdentifier | Role | Meaning |
| --- | --- | --- |
| `sidebar_toggle` | AXButton | Expand / collapse sidebar. |
| `sidebar_header_search` | AXButton | Open conversation search sheet. |
| `sidebar.taskFilterMenu` | AXButton | Task-state filter menu. |
| `sidebar.conversation.<ZCHATUUID>` | AXButton | Sidebar row. Suffix is `ZCHATUUID`. |
| `newNotebookButton` | AXButton | New notebook. |
| `janus.sidebarSearchSheet` | AXWindow | Search sheet. |
| `gemini_search_view` | AXGroup | Search sheet root. |
| `gemini_search_text_field` | AXTextField | Search query field. |
| `gemini_search_close_button` | AXButton | Close search sheet. |
| `gemini_search_row_c_<id>` | AXButton | Search result row. |
| `tab_stop_model_selector` | AXButton | Model picker. Description `<model>, Choose model`. |
| `mic_button` | AXButton | Voice input. |
| `send_button` | AXButton | Send. Absent while composer empty. |
| `stop_button` | AXButton | Generation running. Label `Stop` / `停止`. Absent while idle. |
| `copy-button` | AXButton | `Copy response` or `Copy table`. |
| `thumb-up-unselected` / `thumb-down-unselected` | AXButton | Good / Bad response. |
| `your_gemini_reply_reaction_thumbs_up` / `_down` | AXButton | Same actions on the flatter snapshot. |
| `more_button` | AXButton | Toolbar more actions. |
| `omnichatOverviewButton` | AXButton | Overview panel. |
| `chat.scrollToBottomButton` | AXButton | Jump timeline to latest turn. |
| `chat.turnNavigationScrubber` | AXUnknown | Turn scrubber. |
| `code-widget-…` | AXButton | Code block. Fenced Markdown is `AXDescription`. |
| `code-widget-copy-button` / `code-widget-download-button` | AXButton | Code chrome on the flatter snapshot. |
| `userMessage.expandButton` | AXHeading | Long user prompt; help `Show more`. |
| `content` | AXColumn | Message table column. |
| `ListColumn` | AXColumn | Sidebar outline column. |
| `ImageGenerationCell.ImageView` | AXButton | Generated image; flatter snapshot. |
| `tab_stop_rich_image_card_*` | AXButton | Generated image card on 1.159.4. See §6.6. |
| `rich_image_card_*` | AXButton | Fallback generated-image card identifier. |
| `your_gemini_presence_spark` | AXButton | Presence; flatter snapshot. |
| `tab_stop_Allow` / `Cancel` / `Skip` | AXButton | Card decisions (older / card UI). |
| `chat.failedTurnErrorView` | AXButton / AXStaticText | Failed-turn card chrome (live `1.159.5.1849`). §6.8. |

### 6.4 Noise kept out of the answer

| Key | English | 简体中文 |
| --- | --- | --- |
| `GENERAL_DISCLAIMER_MESSAGE_VIEW_MESSAGE_O18_DEFAULT` | Gemini is AI and can make mistakes. | Gemini 是一款 AI 工具，其回答未必正确无误。 |
| `FACTUALITY_DISCLAIMER_NON_EEA_O18_WITHOUT_LINK_V3` | Gemini is AI and can make mistakes. | Gemini 是一款 AI 工具，其回答未必正确无误。 |
| `GENERAL_DISCLAIMER_MESSAGE_VIEW_MESSAGE_U18_DEFAULT` | Gemini isn’t human and can make mistakes, so double-check it. | Gemini 并非真人，其回答未必正确无误，请注意核查。 |
| `FACTUALITY_DISCLAIMER_NON_EEA_U18_WITHOUT_LINK_V3` | Gemini isn’t human. It can make mistakes, so double check it. | Gemini 不是真人。它的回答未必正确无误，请注意核查。 |
| `CHAT_FOOTER_BACKUP_BANNER_TEXT_FORMAT` | Files in your connected folders are backed up for this task. Backups are available for up to 24 hours or until you send your next prompt. %@ | 已为本次任务备份关联文件夹中的文件。备份最多保留 24 小时，但发送下一条提示词后将不再可用。%@ |
| `CHAT_FOOTER_ON_DEMAND_BACKUP_BANNER_TEXT_FORMAT` | Files in connected folders and apps are backed up for this task. You can access these backups for 24 hours, or until you send your next prompt. %@ | 已为本次任务备份关联文件夹和应用中的文件。你可在 24 小时内访问这些备份，但发送下一条提示词后将无法再访问。%@ |
| `CHAT_FOOTER_BACKUP_BANNER_TEXT_LINK` | View backups | 查看备份 |
| `RESPONSE_ACTIONS_COPY` | Copy response | 复制回答 |
| `RESPONSE_ACTIONS_LIKE` | Good response | 答得好 |
| `RESPONSE_ACTIONS_DISLIKE` | Bad response | 答得不好 |
| `RESPONSE_ACTIONS_RETRY` | Regenerate | 重新生成 |
| `RESPONSE_ACTIONS_MORE` | More actions | 更多操作 |
| `RESPONSE_ACTIONS_COLLAPSE` / `EXPAND` | Collapse / Expand | Collapse / Expand |
| `THINKING_BUBBLE_COLLAPSED` | collapsed | 已收起 |
| `THINKING_BUBBLE_EXPANDED` | expanded | 已展开 |
| `COLLAPSIBLE_BLOCK_COLLAPSED_STATE` | Collapsed | 已收起 |
| `COLLAPSIBLE_BLOCK_EXPANDED_STATE` | Expanded | 已展开 |
| `RESPONSE_ACTIONS_SEE_THINKING_STEPS` | See thinking steps | 查看思考步骤 |
| `TABLE_COPY_BUTTON` | Copy table | 复制表格 |
| `USER_MESSAGE_VIEW_SHOW_MORE` | Show more | 展开 |

Answer text is the `AXGroup` `AXDescription` when that string is real Markdown. When the description is empty, the same words are on the sibling `AXStaticText` (`AXValue` keeps the characters, `AXDescription` keeps `**` markers). Fold controls are `AXButton` values `Collapsed` / `Expanded` / `已收起` / `已展开`.

### 6.5 Signed-out screen

Previously observed read-only on a logged-out Gemini.app window. Strings still match 1.159.4. This scan was signed in, so the live window was the main chat, not the auth screen.

| Item | English | 简体中文 |
| --- | --- | --- |
| Window title (`LOGIN_WINDOW_TITLE`) | `Gemini Sign In` | `登录 Gemini` |
| Heading (`LOGIN_WELCOME_MESSAGE`) | `Welcome to Gemini` | `欢迎使用 Gemini` |
| Button (`LOGIN_BUTTON_TITLE`) | `Sign in` | `登录` |
| Button (`CREATE_ACCOUNT_LINK_TITLE`) | `Create account` | `创建账号` |
| Access denied (`LOGIN_ACCESS_DENIED_TITLE`) | `Gemini isn’t available for this account` | `此账号无法使用 Gemini` |

There is no composer (`AXTextArea`) on the signed-out screen. `LiveGeminiAXDriver` checks for it before creating a task, so dispatch fails fast with `Gemini.app is not signed in. Open Gemini, sign in, and try again.` (tagged `.notSignedIn`; localized to `Gemini.app 尚未登录。请先打开 Gemini 并登录，再重试。` at the ACP/CLI boundary under `zh-Hans`) instead of the generic `New chat did not enter an editable state`. `doctor` reports `sign-in  FAIL  not signed in` and `ready: false`.

### 6.6 Generated image cards

Live 1.159.4 generated-image chrome. Identifiers and action names only; no prompt text, chat ids, or image bytes.

| Item | Value |
| --- | --- |
| Card | `AXButton`, `AXIdentifier` prefix `tab_stop_rich_image_card_` (example shape `tab_stop_rich_image_card_0`) |
| Fallback id | prefix `rich_image_card_` |
| `AXDescription` | image prompt / description placeholder `<image-prompt>` |
| Related ids | `rich_image_*`, `image_gen_overlay_*` |

`AXActionNames` on the card are SwiftUI custom actions with literal newline separators. `AXUIElementCopyActionDescription` returns the localized label. Observed English names:

| Raw action shape | `AXUIElementCopyActionDescription` |
| --- | --- |
| `Name:Copy image\nTarget:0x0\nSelector:(null)` | `Copy image` |
| `Name:Download image\nTarget:0x0\nSelector:(null)` | `Download image` |
| `Name:Share image\nTarget:0x0\nSelector:(null)` | `Share image` |
| `Name:Animate image\nTarget:0x0\nSelector:(null)` | `Animate image` |
| `Name:Edit image\nTarget:0x0\nSelector:(null)` | `Edit image` |

The card exposes 9 custom actions in total; the remaining names follow the same `Name:…\nTarget:0x0\nSelector:(null)` pattern. Chinese UI uses `复制图片` for the copy action.

#### DB-addressed localization strategy (target verification contract)

Image cards are located deterministically from the database, never guessed from screen coordinates:

1. **Compute `DBImageAddress` from `ChatInfo2.store`:** `chatUUID`, `assistantTurnOrdinal`, `imageIndexInMessage`, `conversationImageIndex`, and `totalConversationImages`.
2. **Verify baseline and active chat:** distinguish proven-empty history, valid DB cursor, and unknown baseline (only proven-empty allows starting at `0`; missing baseline or address performs **zero AX** and delivers zero historical images). Confirm `sidebar.conversation.<chatUUID>` is selected before touching any card in the content pane.
3. **Scope to the chat `AXScrollArea` in pure AX tree order:** collect `tab_stop_rich_image_card_*` (fallback `rich_image_card_*`) strictly in AX tree traversal order. **Never** sort or filter by `AXButton.frame.maxY` because off-screen virtualized buttons collapse to `(0, 1080, 0, 0)`.
4. **Require full structural agreement (fail closed, no global-index fallback):** assistant row count, target-row image count, in-row index, global image count, and global index must all agree (rejecting cases such as two single-image rows shifting from A to B). Do not fall back to a global conversation index when row alignment fails.
5. **Re-verify before actuation:** re-check main window, current chat, unique card, and action under lock and immediately before copying. On Live, actuation stops **before** `Copy image` (see below).

#### Background copy (historical `1.159.4.1815` probe; currently **disabled on Live**)

> **Current Live status (P0.7, [decisions.md §16](decisions.md)):** Live `Copy image` is **disabled before `Copy`** (enforced across `supportsAXImageExport`, both `exportGeneratedImage` overloads, and the final copy entry point—not just the flag). `NSPasteboard.general` `changeCount + 1`, decodable bytes, dimensions, appearance timing, and `AXUIElementPerformAction == .success` alone or combined cannot rule out another app copying a different same-size image once. Current `ChatInfo2.store` (`f19.f2` / `f19.f21`) and local caches expose no independent digest or ownership token binding clipboard bytes to the requested image. No marker-overwrite heuristics, frontmost-app checks, spoofable UTI names, repeat copy retries, or longer waits are used as substitutes.
>
> - **Retained Live outputs:** only independently verifiable current-turn DB inline images (historically `0` observed in the 102-row snapshot) and safe `https://` URL fallback (`markdown_url`, validated via `validatedHTTPURL`).
> - **Link auth & missing output:** downgraded `https://` links may require a signed-in Google/Gemini session or RPC (`JANElementsImageLoader`/`ELMNImageLoader` or `DownloadGeneratedImage`), so ACP clients (e.g. T3 `<img>`) may fail to open them directly. Non-`https://` URLs (such as `http://googleusercontent.com/image_generation_content/...`) or missing URLs are undeliverable and must be reported explicitly as missing (handed off to P0.8) instead of returning an empty success, while preserving previously verified body text and media. Non-image DB artifacts (`f19.f1.f61`/`f62`+`f38`, `f19.f1.f52`, `f22`/`f21.f7.f3.f6`, `f31.f1`) are unaffected.
> - **Single-press / finishing rules (for verifiable paths & test doubles):** do not retry after AX error or pending; `.failed`/`.stopped` finishing paths must not issue new copies or deferred retries; explicit allow-new-AX gating and deadlines apply across immediate and deferred paths; unverified bytes never enter the dedup cache, presenter, or media directory.
> - **Re-enabling & live status:** re-enabling Live original-image copying requires independent evidence tying copied bytes to the requested DB image. P0.7 behavior, concurrent clipboard contention, original-image capability, and newer UI versions are **unverified on live `Gemini.app` (`未实测`)**.

**Historical read-only probe measurements (`Gemini.app 1.159.4.1815`):** Measured live with a zero-activation probe while another app stayed frontmost; Gemini.app never became frontmost during or after the copy:

| Observation | Result |
| --- | --- |
| `AXUIElementPerformAction(card, "Name:Copy image\nTarget:0x0\nSelector:(null)")` | `kAXErrorSuccess` with Gemini.app in the background |
| Cached image | full-resolution TIFF on `NSPasteboard.general` in ~105 ms |
| First uncached image | Gemini runs `DownloadGeneratedImage` first; the pasteboard changes after ~6–13 s |
| Window focus | unchanged; `frontmostApplication` is the same non-Gemini app before and after |

*Historical implementation note (pre-P0.7):* Previously, the driver invoked `AXUIElementPerformAction(card, rawCopyImageAction)` once, retried once after ~200 ms on non-`.success` when the pasteboard had not changed, and polled `NSPasteboard.changeCount` (default 15 s) inside `preservingFocus` without activating Gemini.app, restoring the clipboard when `isComplete` and `changeCount == snapshot + 1`. That retry and unverified clipboard delivery path are superseded by the P0.7 Live disablement above.

### 6.7 Input image attachment (pure background, R2-Exp)

Measured live on `Gemini.app` `1.159.4` while keeping `isActive=false` and another app frontmost:

| Method | Background behavior | Verdict |
| --- | --- | --- |
| **A.** Menu bar `Edit -> Paste` (`paste:`) | `AXEnabled=false` in background | Rejected |
| **B.** Menu bar `Edit -> Paste and Match Style` (`menuAction:`) | No-op in background | Rejected |
| **C.** `CGEvent` `Cmd+V` via `postToPid` | Ignored in background | Rejected |
| **D.** `Attach -> Files` | Opens `open-panel` without focus steal, but `Cmd+Shift+G` fails in background | Rejected |
| **E.** Composer `AXTextArea` **`AXShowMenu`** → floating `AXMenu` → `AXPress` **`Paste`** (`AXIdentifier == "_NS:29"`, fallback title `"Paste"` / `"粘贴"`) | **403–458 ms**, zero focus steal (`isActive=false`, frontmost unchanged); works for `public.file-url` (preserves exact filename in `AXHelp`), `public.png`, `public.tiff`, and multi-image sequences | **Adopted** |

Key hierarchy & timing details for Method E:

- **Composer container hops:** active chat exposes the composer `AXHostingView` at **`hop 2`** above the composer `AXTextArea`; `"New chat"` Task mode inserts an `AXScrollArea` at `hop 2`, placing `AXHostingView` at **`hop 3`**. Image input scans up to `hop 3` while skipping `AXMenu` / `AXMenuItem` / `AXMenuBar` / `AXRow` / `AXOutline`.
- **`AXShowMenu` blocks until dismissed:** dispatch `AXShowMenu` asynchronously on a background queue, poll `AXApplication` for the floating `AXMenu`, match `AXIdentifier == "_NS:29"` or title `"Paste"` / `"粘贴"`, and `AXPress` it (calling `AXCancel` on menu if Paste is missing or disabled).
- **Attachment strip & chip selectors:** the attachment strip lives inside an `AXScrollArea` above the composer. Active uploads show `AXBusyIndicator`; settled chips are `AXButton`s with `AXDescription` matching `"Preview attachment"` / `"预览附件"` or a custom action matching `"Remove attachment"` / `"移除附件"`.
- **Upload gating & image-only send:** wait for zero `AXBusyIndicator`s after pasting all attachments (up to 12 s). For image-only submissions (`prompt` empty), wait for `send_button` `AXEnabled == true` (up to 10 s) and press `send_button`.
- **P0.7 shared ownership, verification, and rollback limitations ([decisions.md §16](decisions.md)):**
  - **Shared per-submit record:** new-chat and follow-up submits share one local attachment record from before the first paste through the single Send press, reusing the pinned main window, unique chat, verified composer, cancel, and deadline checks.
  - **Scoped container & folder cleanup:** scan only the composer's `hop 2` / `hop 3` container (never whole window, menus, outline, or timeline) and distinguish scan failure from an empty set. A pre-existing folder selection blocks Send and is left intact.
  - **Clipboard ownership & post-restore generation:** keep `ImageExportSupport.clipboardLock` and `ax-ui.lock`. Start only from a complete, consistent snapshot (`isComplete` + matching `changeCount`). Re-check before clear, after clear/before write, after write, after menu wait immediately before Paste, after Paste, and before restore. Validate ownership using the generation returned by `clearContents()` and the single canonical file URL written (arbitrary new `changeCount` values are never accepted as self-owned); reject extra items, unexpected increments, read-time count drift, or mismatched content. Write failure restores only while still proving the self-owned empty generation. Carry the verified post-restore generation to Send; any external write aborts Send and ends restoration attempts.
  - **Menu baseline & ownership:** snapshot floating `AXMenu` state before `AXShowMenu` and accept only a unique newly appearing enabled `Paste` linked to this composer by AX ancestry or its `AXShownMenu` attribute. A floating menu without either link cannot be used. on missing, ambiguous, or cancelled paste, `AXCancel` only a menu proven to belong to this attempt.
  - **Ordered chip verification & pre-Send gate:** each paste must preserve the existing chip set intact and add exactly one uniquely verifiable chip (element identity + exact `AXHelp` filename bound to the verified URL and write generation; duplicates, missing evidence, or replaced elements are rejected, and `localFile` cannot match basename alone). After upload settles and immediately before Send, re-scan the same composer: set, order, identity, and expectation must match exactly. Unexpected existing attachments, unrecognized items, active `AXBusyIndicator`, or incomplete scans block Send—including for text-only requests.
  - **Pre-Send-only rollback:** cleanup handles partial failure and cancellation, removing recorded chips only when explicitly before any Send attempt (`maybeSent`/pressed forbids rollback), still on the same composer, after re-verifying each original recorded element and remove action. Unverifiable items are left untouched and reported; user-added, same-name replacement, or pre-existing items are never removed.
  - **Residual race & live status:** `NSPasteboard` has no cross-app atomic compare-and-swap, so a race window remains between the final check and the pasteboard/Paste call; absolute mutual exclusion cannot be claimed. The P0.7 attachment ownership/rollback checks, concurrent clipboard contention, and newer UI versions remain **unverified on live `Gemini.app` (`未实测`)**. The Method A–E table above reflects historical `1.159.4` probe evidence only.
- **Focus:** `kAXFocusedAttribute` write on the composer is **not** used (omitted); `AXShowMenu` does not require keyboard focus.
- **Chip scan:** prefer composer's direct container (`hop 2`) before `hop 3` when counting attachment chips.

### 6.8 Failed-turn error card (live `1.159.5.1849`)

When Gemini cannot continue an agent turn, the transcript shows a card on the last content row:

`AXScrollArea` → `AXGroup` → `AXRow` → `AXCell` → `AXGroup` (text + buttons).

| AXIdentifier | Role | Copy (EN / ZH keys) |
| --- | --- | --- |
| `chat.failedTurnErrorView` | shared on title, body, and both buttons | `AGENT_SESSION_ERROR_TITLE`; actions `AGENT_SESSION_ERROR_TRY_AGAIN` / `AGENT_SESSION_ERROR_GO_BACK` |

Automation matches **only** `AXButton` nodes with identifier `chat.failedTurnErrorView` and label `Try again` / `重试` (never `Go back` / `返回`). Positional button matching is forbidden.

**P0.6 send contract:** `writeAndSend` performs at most one `AXPress` on `send_button` per submit (re-locate the button once immediately beforehand; no second press on `cannotComplete` / failure). The bridge never auto-clicks `Try again` / `重试` to recover an unconfirmed send; unconfirmed delivery surfaces `MAYBE_SENT` instead. `readSelectedSidebarChatUUIDForAction` (send/focus) locates the unique `AXOutline` under a sidebar `AXScrollArea` and combines button, value and parent selection for each row. The selected Agent surface button outside the outline does not participate. An empty, fully scanned sidebar can indicate a blank task. Missing containers, failed reads, truncated scans and multiple selections prevent the action. Expansion is retained through verification. Ordinary observation and new-task transition waits keep the early-return `readSelectedSidebarChatUUID` path. New Chat uses the toolbar button when present (no menu fallback after a toolbar press attempt).

#### Unverified binary string candidates (`1.159.5`)

| AXIdentifier | Notes |
| --- | --- |
| `chat.emptyAgentTurnBannerView` | Candidate only; not wired in driver. |
| `chat.noResponseBannerView` | Candidate only. |
| `chat.interruptedTurnRetryButton` | Candidate only. |
| `chat.notificationPrePromptCard` | Candidate only. |
| `chatInput.promptEditBanner` | Candidate only. |
| `chatInput.queuedPromptsTray` | Candidate only. |
| `agentic_sign_in_error_*` | Prefix family; not verified live. |
| `agent_work_pane_permission_dialog_*` | Prefix family; not verified live. |
| `AccessDeniedView.*` | Prefix family; not verified live. |

---

## 7. Engineering quick reference

### 7.1 Stable selectors vs locale-dependent labels

| Target | Stable selector | Locale-dependent fallback | Notes |
| --- | --- | --- | --- |
| Main window | `AXSubrole=AXStandardWindow` and identifier ≠ `open-panel` and ≠ `janus.sidebarSearchSheet` | title prefix `Gemini` | Skip search sheet and open panel. |
| Sidebar expanded | visible `sidebar.conversation.*`, `AXOutline` desc `Sidebar`, **or** `sidebar_header_search` | — | See §2.4. |
| Sidebar collapsed | no visible row, no outline, no search, **and** `sidebar_toggle` under `AXToolbar` | — | See §2.4. |
| Toggle sidebar | `sidebar_toggle` | `Toggle/Show/Hide Sidebar`, `切换/显示/隐藏边栏`, `打开/关闭边栏`, bare `边栏`; menu `⌃⌘S` | Identifier survives collapse; catalog predicate wired in `GeminiAXDriver+Sidebar.swift`. |
| Search chats | `sidebar_header_search` or sheet ids | `Search` / `搜索`; menu `⇧⌘F` | `⌘F` is in-chat find. |
| Conversation | `sidebar.conversation.<uuid>` | — | UUID is the stable key. |
| Current conversation | button `AXSelected` | window title | `AXSelectedRows` was empty. |
| New chat | menu `⇧⌘O` | `New chat` / `发起新对话` | Structural fallback **unverified** (needs live AX check). |
| Agent surface | menu `⇧⌘X`; sidebar `Agent` `AXSelected` | `Agent` | |
| Chat vs Task | composer placeholder | `Ask Gemini` vs `What’s next?` / `What's next?` / `接下来做什么` (optional `？`) | `chat-input-mode-assign` absent live. |
| Model | `tab_stop_model_selector` | `<model>, Choose model` / `Select model` / `选择模型`; menu `⇧⌘]` / `⇧⌘[` | Next Model structural fallback **unverified** (needs live AX check). |
| Composer | lowest `AXTextArea` whose description matches §5.3 | help mentions Gemini / `@` | Ignore code `AXTextArea`s. |
| Send / Stop | `send_button` / `stop_button` | `Send`/`发送`; `Stop`/`停止`/`Stop response`/`停止回答` | Absent when idle; copy fallback never overrides opposite id (wired in `GeminiAXDriver+ComposerSend.swift` / `GeminiAXDriver+ElementCache.swift`). |
| Copy answer | `copy-button` + `Copy response` | `复制回答` | `Copy table` is a different button with the same id. |
| Folder attached | help `Remove this selection` | `移除此选择`, `移除`+`选择`, or EN `Remove`+`selection` | Chip label is the folder name. |
| Approval allow/deny | `tab_stop_*` ids | exact Allow/Cancel labels | Whole-label match. |

### 7.2 What disappears or degrades

| Condition | Effect |
| --- | --- |
| Sidebar collapsed | Outline, `sidebar_header_search`, conversation rows, task filter, and sidebar scroll bar vanish. `sidebar_toggle` moves to the toolbar. |
| Window in background | Read-only AX still works. `AXShowMenu` may fail with `kAXErrorCannotComplete` until the app is active. Many Edit/Window menu items report `AXEnabled=false`. |
| Window minimized | Same as background, plus content frames may be empty. |
| Virtualized row off-screen | Element stays in the tree; frame becomes `0×0`. Pressing it is unreliable. |
| Composer empty / idle | `send_button` and `stop_button` absent. |
| Flatter AX snapshot | Model selector, `copy-button`, and table rows may be missing; alternate `your_gemini_*` ids appear; composer `AXUnknown` nodes are childless. |
| Search sheet open | A second `AXStandardWindow` (`janus.sidebarSearchSheet`) becomes `AXMain`. Main-window pickers must skip that identifier. |
| Signed out | No composer; auth buttons only. |

### 7.3 Fallback priority for automation

Focus-safe order: read first, act only when the identifier is missing, restore any temporary UI state.

1. **Bundle + process.** `com.google.GeminiMacOS`, `AXIsProcessTrusted`. If AX is unavailable, stop and report; do not bypass TCC.
2. **Main window.** Standard window, not `open-panel`, not `janus.sidebarSearchSheet`, height above the minimum.
3. **Signed-in check.** Composer `AXTextArea` present; otherwise treat as signed-out.
4. **Sidebar state.** §2.4 predicates. If a conversation row is required and the sidebar is collapsed, expand with `sidebar_toggle` or `⌃⌘S`, then restore the original expanded/collapsed state.
5. **Target chat.** `sidebar.conversation.<uuid>`. If the frame is `0×0`, scroll the sidebar bar, then restore the original `AXValue`.
6. **Mode.** Composer placeholder + folder/screen chips. Use `File → Agent` / `View → Switch to Chat` only when the surface must change.
7. **Model.** Read `tab_stop_model_selector` description; cycle with `Next Model` / `Previous Model` if needed.
8. **Write prompt.** Set composer value; send with `send_button` or Return. Do not send during a documentation probe.
9. **Wait.** `stop_button` present ⇒ still generating. Exact waiting/needs-input strings ⇒ hold the turn. Disclaimer and backup banners are noise.
10. **Read answer.** Use read-only `ChatInfo2.store` (decrypted assistant rows) as the sole source of answer text and completion; do not scrape reply body text from the AX tree.
11. **Cards.** Detection & payload come 100% from DB (`f19.f1.f24` + `f31.f5.f1 = 2`); after user decision, AX acts purely as a background click actuator matching `tab_stop_*` or localized/shortcut-suffixed labels (`Allow ⌘↵`, `Cancel Esc`, `允许`, `跳过`, `拒绝`).
12. **Locale labels.** Use only after identifiers fail. Prefer English and 简体中文 pairs from this catalog.
13. **Menus.** Prefer menu actions for New Chat, model cycle, sidebar, and search when chrome identifiers are missing.

Never use conversation titles, window-title suffixes, or message text as selectors.
