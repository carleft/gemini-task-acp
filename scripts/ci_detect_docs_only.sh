#!/usr/bin/env bash
set -euo pipefail

if [[ "${EVENT_NAME:-}" != "pull_request" ]]; then
  echo "Push or non-PR event: running full CI."
  echo "code=true" >> "$GITHUB_OUTPUT"
  exit 0
fi
if [[ -z "${BASE_SHA:-}" || -z "${HEAD_SHA:-}" ]]; then
  echo "Missing PR base/head SHA: failing closed."
  echo "code=true" >> "$GITHUB_OUTPUT"
  exit 0
fi
if ! git diff --no-renames --name-only -z "${BASE_SHA}...${HEAD_SHA}" > "$RUNNER_TEMP/changed-files.nul" 2>/dev/null; then
  if ! git fetch --no-tags origin "$BASE_SHA" "$HEAD_SHA" >/dev/null 2>&1 \
    || ! git diff --no-renames --name-only -z "${BASE_SHA}...${HEAD_SHA}" > "$RUNNER_TEMP/changed-files.nul" 2>/dev/null; then
    echo "git fetch/diff failed: failing closed."
    echo "code=true" >> "$GITHUB_OUTPUT"
    exit 0
  fi
fi
count=0
code=false
while IFS= read -r -d '' path; do
  count=$((count + 1))
  case "$path" in
    docs/*|CHANGELOG.md|CODE_OF_CONDUCT.md|CONTRIBUTING.md|SECURITY.md|SUPPORT.md|AGENTS.md|README.zh-CN.md)
      ;;
    *)
      echo "Non-docs change detected: $path"
      code=true
      break
      ;;
  esac
done < "$RUNNER_TEMP/changed-files.nul"
if [[ "$count" -eq 0 ]]; then
  echo "Empty diff: failing closed."
  code=true
fi
echo "code=${code}" >> "$GITHUB_OUTPUT"
