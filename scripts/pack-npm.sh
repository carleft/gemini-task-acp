#!/usr/bin/env bash
# Build a universal ad-hoc binary and pack a self-contained npm tarball (.tgz).
#
# Usage:
#   scripts/pack-npm.sh [--version <semver>] [--out-dir <dir>]
#
# Defaults:
#   --version 0.0.0-dev.1
#   --out-dir dist

set -euo pipefail

VERSION="${NPM_VERSION:-0.0.0-dev.1}"
OUT_DIR="${NPM_OUT_DIR:-dist}"
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
WORK=""

die() {
  echo "pack-npm: $*" >&2
  exit 1
}

cleanup() {
  if [[ -n "${WORK}" && -d "${WORK}" ]]; then
    rm -rf "${WORK}"
  fi
}
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || die "missing value for --version"
      VERSION="$2"
      shift 2
      ;;
    --out-dir)
      [[ $# -ge 2 ]] || die "missing value for --out-dir"
      OUT_DIR="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: scripts/pack-npm.sh [--version <semver>] [--out-dir <dir>]"
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

VERSION="${VERSION#v}"
command -v npm >/dev/null 2>&1 || die "npm not found"
command -v tar >/dev/null 2>&1 || die "tar not found"
command -v python3 >/dev/null 2>&1 || die "python3 not found"

# Keep local test tarballs ad-hoc signed so behavior matches external users.
unset GEMINI_TASK_ACP_CODESIGN_IDENTITY
unset CODESIGN_IDENTITY

OUT_REAL="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$OUT_DIR")"
case "$OUT_REAL" in
  */.build|*/.build/*) die "refusing to write into .build/ (${OUT_DIR})" ;;
esac

mkdir -p "$OUT_DIR"
OUT_ABS="$(CDPATH= cd -- "$OUT_DIR" && pwd)"

"$ROOT/scripts/build-release.sh" \
  --version "$VERSION" \
  --arch universal \
  --out-dir "$OUT_ABS"

ARCHIVE="${OUT_ABS}/gemini-task-acp-v${VERSION}-darwin-universal.tar.gz"
SHA_FILE="${ARCHIVE}.sha256"
[[ -f "$ARCHIVE" ]] || die "missing archive: ${ARCHIVE}"
[[ -f "$SHA_FILE" ]] || die "missing checksum: ${SHA_FILE}"
tar -tzf "$ARCHIVE" | grep -Fxq 'LICENSE' || die "archive did not contain LICENSE"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/gemini-task-acp-pack-npm.XXXXXX")"
tar -xzf "$ARCHIVE" -C "$WORK" gemini-task-acp
BIN="${WORK}/gemini-task-acp"
[[ -f "$BIN" ]] || die "archive did not contain gemini-task-acp"

python3 "$ROOT/scripts/render-packaging.py" \
  --version "$VERSION" \
  --sha256 "$(cat "$SHA_FILE")" \
  --binary "$BIN" \
  --out "${OUT_ABS}/packaging"

NPM_DIR="${OUT_ABS}/packaging/npm"
TGZ_NAME="$(cd "$NPM_DIR" && npm pack --pack-destination "$OUT_ABS" | tail -n 1)"
echo "${OUT_ABS}/${TGZ_NAME}"
