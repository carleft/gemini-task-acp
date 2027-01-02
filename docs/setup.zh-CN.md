# 手动接入与权限排查

[English](setup.md) | [简体中文](setup.zh-CN.md) | [返回项目首页](../README.zh-CN.md)

一般使用 T3 Code，只需按[快速开始](../README.zh-CN.md#quick-start)运行两条命令。本页供需要手动配置、升级、排查首次授权或接入其他 ACP 客户端的用户参考。

## 1. 安装

```sh
npm i -g gemini-task-acp@latest
```

推荐全局安装（升级到最新版本也用同一条命令）；仅在无法使用全局安装时才回退到 `npx`（详见下方）。

<details>
<summary><code>npx</code> 回退与钥匙串授权</summary>

仅当 T3 Code 找不到全局安装且不方便填写绝对路径时，才使用 `npx -y gemini-task-acp`。`npx` 可能解析或缓存不同的包构建；由于发布包采用 ad-hoc 签名，二进制哈希变化会再次触发 macOS 钥匙串授权。钥匙串条目名为 `Gemini Keys`，而 macOS 授权弹窗标题为 `Gemini Safe Storage`；使用稳定的全局安装时，请在弹窗中选择 **「始终允许」**。

</details>

## 2. 接入 T3 Code

```sh
gemini-task-acp setup
```

<details>
<summary>setup 会改动什么、如何升级</summary>

（`gemini-task-acp setup t3` 仍作为静默别名保留。）该命令会注册一个实例 ID 为 `gemini`、显示名称为 `Gemini` 的本地 ACP 实例（`--dry-run` 只预览、不写入）。它会自动解析 `gemini-task-acp` 的绝对路径，并在重复运行时保留已有的 `environment` / `commandArgs` / `displayName`；若 T3 安装使用自定义目录或端口，可设置 `T3CODE_HOME`（默认 `~/.t3`）或 `T3_PORT`（默认 `3773`）。若 T3 Code 正在运行（需 Node 22+ 与 `t3` CLI），命令会通过 T3 的本地 RPC 更新配置，并自动重启/重新探测该 Provider，让新版本立即生效；若 T3 Code 未运行，则会先备份再原子写入 `~/.t3/userdata/settings.json`（之后请启动或重启 T3）。配置完成后还会自动执行一次严格只读的 `doctor --json` 快速体检（以非交互方式检查钥匙串，不会弹窗），直接输出精简的就绪状态与下一步修复命令。在交互式终端中，若数据库可读且钥匙串尚未授权，`setup` 还会显式触发钥匙串授权（超时 120 秒）。

从 v0.3.1 升级时，旧脚本可在过渡期内继续使用 `setup t3` 及其 `--instance-id`、`--command-path`、`--no-restart`、`--no-check` 等参数。新集成请使用 `setup`。交互授权成功后，setup 会区分解密验证成功、尚无助手回复可验证和解密失败。只读的 `doctor` 仅检查钥匙串访问状态，不验证回复解密。

要移除这样创建的自定义实例，请先运行 `gemini-task-acp uninstall t3 --instance-id <id> --dry-run`，核对目标后再去掉 `--dry-run`。如果可执行文件改过名，还需传入与原配置完全一致的 `--command-path <path>`。

在交互式终端中运行且本次 setup 会启动或重启 Provider 时，`setup` 还会为 T3 启动器写入一次性的辅助功能请求；由 T3 启动的 Provider 会消费该请求，并以 T3 自己的责任进程身份向 macOS 请求辅助功能弹窗。详见[首次授权并验证](#3-首次授权并验证)。

ACP v1 没有「有更新可用」的推送通知，因此用 `npm i -g gemini-task-acp@latest` 升级后，请重新运行 `gemini-task-acp setup`（或在 T3 中切换/重启该 Provider），让 T3 加载新二进制并读取更新后的版本。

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

<a id="keep-gemini-icon"></a>
### 保留 Gemini 名称和图标（可选）

若要复用 T3 Code 的 **Gemini CLI** 注册项，请将可执行文件设为 `which gemini-task-acp` 输出的绝对路径。若 T3 Code 自动追加 `--acp`，额外参数留空即可。仅兼容 `--acp` 这一个启动参数，启动的 ACP stdio 服务与无参数时相同。默认 `setup` 和 **本地 ACP 命令** 配置无需调整。

## 3. 首次授权并验证

首次接入时，macOS 可能需要为 T3 启动器授予辅助功能权限，并授权钥匙串以读取本机加密的 Gemini 回复。完成授权后用 `gemini-task-acp doctor` 验证。下方展开可查看权限原理和弹窗未出现时的排查方法。

<details>
<summary>权限原理与详细排查</summary>

1. **辅助功能（AX）：** macOS 将辅助功能权限归因到**责任进程**，而不是 `gemini-task-acp` 本身。对于由 T3 Code 启动的 Provider，责任进程是 T3 启动器（`<baseDir>/runtime/launcher/t3`，通常为 `~/.t3/runtime/launcher/t3`）。在交互式终端中，`gemini-task-acp setup` 会在本次 setup 将启动/重启 Provider 时（或在 file 模式下为下一次 T3 启动）写入一次性的短期请求标记。该标记会写入 T3 启动的 Provider 实际使用的状态目录：优先取 Provider 的 T3 环境中的 `GEMINI_TASK_ACP_STATE_DIR`，否则使用 `<provider HOME>/.config/gemini-task-acp`（终端自身的 `GEMINI_TASK_ACP_STATE_DIR` 不会被 T3 继承，会被忽略并给出警告）。T3 启动的 `gemini-task-acp` 进程会校验预期启动器是否位于自己的祖先进程链中，用 `renameat` 将请求原子 claim 到唯一的按消费者命名的文件（校验后由消费者立即删除），并在 ACP 传输开始服务前**同步**调用 macOS 的弹窗 API；该 API 本身不会阻塞，因此在 `serve()` 之前完成可确保短命的 T3 探测进程不会丢失请求。它从不授予辅助功能权限、不轮询、也不修改 TCC。非交互/CI 运行不会写入标记，也不会弹窗。
   - 如果出现弹窗，请在 **系统设置 → 隐私与安全性 → 辅助功能** 中启用 **T3** 条目——而不是 `gemini-task-acp`、`Gemini` 或你的终端。若 setup 报告已请求弹窗但权限仍未授予，它会打印指引，并在交互式终端中通过 `open` 打开该设置面板（只打开面板，绝不点击或修改开关）。若 `open` 失败，请按上面的手动路径操作。
   - 如果没有出现弹窗，可能存在过期或不匹配的 **T3** / `t3` 辅助功能条目（例如来自之前 ad-hoc 签名的构建或官方 T3）。请退出 T3，打开 **系统设置 → 隐私与安全性 → 辅助功能**，用减号删除旧的 T3/`t3` 条目（这可能影响官方 T3 的既有授权），重新启动 T3，然后重新运行 `gemini-task-acp setup`，再启用新的 T3 条目。若没有 T3 条目，可用加号添加启动器路径，或等待下一次 T3 启动时投递的请求。
   - `setup` **从不**重置 TCC；如需清理旧记录，请按上述步骤在系统设置中手动移除。
   - `gemini-task-acp doctor` 在你的终端中运行，因此其 `accessibilityTrusted` 字段只反映终端/shell 进程的辅助功能范围，不代表 T3 的 Provider。请以 `setup` 的辅助功能指引判断 T3 启动器的授权状态。
   - `setup` 的输出包含只读的启动器签名摘要（identifier、team ID 或 `ad-hoc`、短 CDHash；绝不输出证书颁发机构名称）。ad-hoc 签名的自定义 T3 启动器在每次重新构建/更新后代码身份都会改变，可能导致授权失效。如需稳定授权，请使用固定的 Apple Development 身份和唯一稳定的 identifier 为外部自定义 T3 启动器签名；参见 [CONTRIBUTING.md](../CONTRIBUTING.md#local-code-signing-reducing-keychain-prompts-on-rebuild)。本仓库自身的签名只影响钥匙串弹窗，不影响辅助功能。
2. **钥匙串：** 在交互式终端中，`gemini-task-acp setup` 会请求访问钥匙串条目 `Gemini Keys`（macOS 弹窗标题为 `Gemini Safe Storage`）。请使用登录密码或触控 ID 验证，并选择 **「始终允许」**。若授权被拒绝、失败或超时，请在交互式终端重新运行 `gemini-task-acp setup`。
3. **验证：**
   ```sh
   gemini-task-acp doctor
   ```
   确认 `doctor` 报告就绪（或 `doctor --json` 显示 `"ready": true`）。`doctor` 完全只读，不会写入配置、不会弹出钥匙串或辅助功能提示；其辅助功能一行仅针对终端/shell 进程，T3 的 Provider 使用 T3 启动器的授权。

</details>

## 4. 其他 ACP 客户端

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

<a id="more-troubleshooting"></a>
## 5. 其他排查

- **回复卡住或为空：** 查看 `~/.config/gemini-task-acp/last-turn.log`（仅元数据）并运行 `gemini-task-acp doctor`；若钥匙串未授权，请在交互式终端重新运行 `gemini-task-acp setup`。提交 Issue 时可用 `gemini-task-acp bugreport` 生成诊断包（虽经脱敏仍可能含本机路径与元数据，对外分享前请先自查）。本地会话标题与 `media/`、`artifacts/` 等落地文件默认在状态目录下，配置优先级为环境变量 → `config.json` → 默认值（见 [`configuration.md`](configuration.md)）。
- **自定义 T3 重新构建/更新后丢失辅助功能授权：** ad-hoc 签名的启动器会改变代码身份并使授权失效。请使用固定的 Apple Development 身份和唯一稳定的 identifier 为外部自定义 T3 启动器签名；参见 [CONTRIBUTING.md](../CONTRIBUTING.md#local-code-signing-reducing-keychain-prompts-on-rebuild)。
- **锁屏、显示器休眠或未登录：** 解锁 Mac，保持显示器唤醒或在 [`configuration.md`](configuration.md) 中检查 `auto-wake`，并打开、登录 `Gemini.app`；运行 `gemini-task-acp doctor --json`。
- **`Gemini.app` 界面语言不受支持：** 内置 AX 控件词表仅覆盖英文与简体中文（`zh-Hans`）。若使用其他界面语言，可仅对 `Gemini.app` 切换为英文：`defaults write com.google.GeminiMacOS AppleLanguages -array en`，随后重启 `Gemini.app`。
- **下载归档触发 Gatekeeper 警告：** 优先通过 `npm i -g gemini-task-acp@latest` 安装，避免使用浏览器下载的未公证归档。
