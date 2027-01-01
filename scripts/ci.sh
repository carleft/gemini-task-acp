#!/usr/bin/env bash
# Run from a repository checkout. Test the committed snapshot, never a developer's .build.
set -euo pipefail
umask 077

root=$(git rev-parse --show-toplevel)
cd "$root"
head=$(git rev-parse --verify HEAD)
work=$(mktemp -d "${TMPDIR:-/tmp}/gta-ci.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
work=$(cd "$work" && pwd -P)
echo "CI checkout $head at $root"
echo "CI temporary directory $work"

# Only a trusted PR event with the exact checked-out head may skip the suite.
# local-ci currently supplies neither event nor base, so its jobs run in full.
if [[ ${EVENT_NAME:-} == pull_request && ${HEAD_SHA:-} == "$head" &&
      ${BASE_SHA:-} =~ ^[0-9a-f]{40}$ ]]; then
  RUNNER_TEMP="$work" GITHUB_OUTPUT="$work/changes" bash scripts/ci_detect_docs_only.sh
  if grep -qx 'code=false' "$work/changes"; then
    echo "Docs-only PR detected; skipping tests, packaging and npm smoke."
    exit 0
  fi
fi

mkdir -p "$work"/{src,home,tmp,state,logs,traces,gemini}
git archive --format=tar "$head" | tar -xf - -C "$work/src"
cd "$work/src"

# This also isolates direct invocations from local signing, npm and shell settings.
env -i PATH="$PATH" HOME="$work/home" CFFIXED_USER_HOME="$work/home" \
  TMPDIR="$work/tmp" CI=true LANG=en_US.UTF-8 GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0 \
  GEMINI_TASK_ACP_AUTO_WAKE=0 \
  GEMINI_TASK_ACP_STATE_DIR="$work/state" GEMINI_TASK_ACP_LOG_DIR="$work/logs" \
  GEMINI_TASK_ACP_TRACE_DIR="$work/traces" GEMINI_TASK_ACP_TRACE_CONTENT=0 \
  GEMINI_TASK_ACP_ACCOUNT_CONFIG="$work/gemini/account_config" \
  GEMINI_TASK_ACP_CHAT_STORE="$work/gemini/ChatInfo2.store" \
  GEMINI_TASK_ACP_PLIST="$work/gemini/com.google.GeminiMacOS.plist" \
  T3CODE_HOME="$work/home/.t3" npm_config_userconfig=/dev/null \
  /bin/bash -euo pipefail -s -- "$work" <<'CHECKS'
work=$1
echo '== make test (DAG, guards, Swift suites, ACP mock) =='
make test
echo '== Packaging self-test =='
python3 scripts/render-packaging.py --self-test
echo '== T3 setup and uninstall =='
node --test scripts/test_setup_t3.mjs scripts/test_uninstall_t3.mjs
echo '== Universal npm smoke =='
version=0.0.0-ci.1
scripts/pack-npm.sh --version "$version" --out-dir "$work/pack"
npm install --offline --ignore-scripts --prefix "$work/install" --no-audit --no-fund \
  "$work/pack/gemini-task-acp-$version.tgz"
actual=$("$work/install/node_modules/.bin/gemini-task-acp" --version)
echo "Installed: $actual"
[[ "$actual" == "gemini-task-acp $version" ]] || { echo "Unexpected installed version" >&2; exit 1; }
echo 'Full CI passed.'
CHECKS
