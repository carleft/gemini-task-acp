<!-- strict-git-repo:begin -->
## Git workflow

- Never commit directly on `main`; create a short-lived branch (`git switch -c feat/<short-name>`).
- Use Conventional Commits: `<type>(<scope>): <summary>`.
- Do not edit version fields by hand (`VERSION`, `package.json`, `package-lock.json`, `pyproject.toml`, `Cargo.toml`) or create/move `v*` tags.
- Do not bypass hooks (`--no-verify`, `HUSKY=0`, `core.hooksPath`).
- Run `npx strict-git-repo doctor` to audit repo hygiene; releases are a maintainer action via `npx strict-git-repo release patch|minor|major`.
<!-- strict-git-repo:end -->

## 交付前验证

- 修改 `Sources/` 或影响 `.build/gemini-task-acp` 的构建配置后，最终回复前先运行 `make test`，再运行 `make restart`。
- 本地固定签名环境需已导出 `GEMINI_TASK_ACP_CODESIGN_IDENTITY`，或在命令中传入 `CODESIGN_IDENTITY=…`；否则 `make` 会退回 ad-hoc 签名并可能重新触发 Keychain 弹窗。
- `make restart` 会编译并重启 T3 的 `acpRegistry_acp` provider；以脚本报告 ACP probe Success 为准。
- 重启失败或 T3 未运行时，必须在最终回复中明确说明，不能声称服务已生效。
- 只改文档等不影响二进制与运行行为的文件时，无需重启。
