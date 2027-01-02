# Daily CI on macOS

The required GitHub commit status is **local-ci / test**. The maintainer's Mac runs [local-ci](https://github.com/carleft/local-ci) as a user LaunchAgent. A normal push to an open PR or to the default branch is enough. The daemon polls GitHub, checks the owner and latest push activity, fetches the exact commit into a detached worktree, and posts a status. See the PR checks for the result and the local run number. Logs stay on the Mac.

Only owner-pushed default branch tips and owner-authored, same-repository PRs targeting the default branch with matching owner push evidence are eligible. A fork or untrusted head does not automatically get a status. Review external contributions before placing them on a trusted branch. Native jobs have the macOS user's privileges. An isolated working directory and environment are not a security sandbox.

## Reproduce a check

Run `bash scripts/ci.sh` from a checkout on macOS with Xcode command line tools, Python 3 and Node 22+ with npm. Commit your edits first. The script tests an archive of **HEAD**, leaving the developer's build products alone; **uncommitted working-tree edits are not included**—use `make test` while iterating locally. It uses a temporary HOME and build directory, clears inherited credentials and signing variables, and cleans up on exit. It never restarts a provider. The setup and uninstall tests use mock services; they do **not** replace live Gemini acceptance (see `CONTRIBUTING.md` for local E2E).

1. `make test` runs the dependency DAG, design guards, Swift suites and ACP mock tests once.
2. The packaging self-test and Node setup and uninstall tests check the wrappers.
3. A universal, ad-hoc signed npm test package is installed offline under a temporary prefix. Its reported version must match the test version.

The daemon allows 30 minutes per job, runs one job per repository at a time and cancels obsolete heads. It supplies PATH, a private HOME and TMPDIR, CI and LANG. It does not expose PR base/head metadata. Automatic jobs therefore run the full suite, including docs changes. For a local PR comparison with both commits available, use:

```sh
EVENT_NAME=pull_request BASE_SHA="$(git rev-parse origin/main)" \
  HEAD_SHA="$(git rev-parse HEAD)" bash scripts/ci.sh
```

Only a nonempty three-dot diff entirely covered by [the docs allowlist](../scripts/ci_detect_docs_only.sh) skips the suite. The English README and license are package inputs. Missing history, a mismatched head, a non-PR event or an empty comparison runs full CI.

## Operate the daemon

Install a trusted build of local-ci at a persistent location such as `~/.local/bin/local-ci`. Ensure the PATH used for `local-ci start` includes Git, gh, Node, npm and system tools. The daemon uses the owner's existing GitHub CLI session. Builds do not need a token.

```sh
local-ci doctor                     # offline PATH check
gh api user --jq .login             # verify the owner separately
local-ci list
local-ci status
local-ci logs 6                     # replace 6 with the run number
launchctl print "gui/$(id -u)/io.local-ci.agent"
```

For a fresh registration **after the migration merges**, from this repository with one GitHub remote:

```sh
local-ci add "bash scripts/ci.sh" --trust-owner
local-ci start                      # only if the service is stopped
```

During migration the installed registration uses a frozen copy of the same script only for the original main commit `7433555262e9a2218e506a4401912804d903690d`, which predates the script. Every other commit uses the checked-out script. After merge, the fallback is inert. To simplify the registration, wait for all this project's jobs and reports to finish, run `local-ci remove carleft/gemini-task-acp`, then add it as above. A changed command may cause the current tips to run again.

If a status is missing, check that the Mac is awake, the user is logged in, the service is running, and the branch meets the trust policy. Check the CLI login and status delivery before retrying. Pending deliveries retry independently. For a test failure, inspect the local log, fix the cause and push a new commit. For a stopped service use `local-ci start`. Changing the service PATH or binary may require `local-ci stop` then `local-ci start` at a quiet time. Stop removes the login item and affects **all** projects. Do not disable a required check to work around a missing result.

[release.yml](../.github/workflows/release.yml) remains on GitHub Actions for release tags and manual release dispatches. It owns signing and publishing. Daily CI neither publishes nor needs release credentials.
