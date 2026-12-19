#!/usr/bin/env bash
# Sign a local gemini-task-acp binary with a self-signed Code Signing identity
# so macOS Keychain ACL prompts stay stable across repeated `make` rebuilds.
#
# Usage:
#   scripts/codesign-local.sh [--binary PATH] [--identity NAME]
#   scripts/codesign-local.sh --check [--binary PATH]
#   scripts/codesign-local.sh --setup-guide
#   scripts/codesign-local.sh --help
#
# Environment:
#   GEMINI_TASK_ACP_CODESIGN_IDENTITY  Default identity name (see --identity).

set -euo pipefail

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
BINARY="${ROOT}/.build/gemini-task-acp"
IDENTITY="${GEMINI_TASK_ACP_CODESIGN_IDENTITY:-gemini-task-acp-local}"
MODE="sign"

die() {
  echo "codesign-local: $*" >&2
  exit 1
}

print_setup_guide() {
  cat <<'EOF'
Local self-signed codesign setup (one-time)

Why: Unsigned or ad-hoc signed binaries get a Designated Requirement (DR) that
pins cdhash. Each rebuild changes cdhash, so macOS treats the binary as new and
re-prompts Keychain ACL. A stable self-signed certificate makes the DR reference
your certificate subject instead, so rebuilds do not re-trigger prompts.

Steps:
  1. Open Keychain Access (Applications → Utilities → Keychain Access).
  2. Menu: Keychain Access → Certificate Assistant → Create a Certificate…
  3. Name: gemini-task-acp-local (or match GEMINI_TASK_ACP_CODESIGN_IDENTITY).
  4. Identity Type: Self Signed Root
  5. Certificate Type: Code Signing
  6. Click Create, then Done (defaults are fine).
  7. Optional: double-click the cert → Trust → When using this certificate: Always Trust
     (only needed if verify/sign fails due to trust; local dev often works without this).

Use with make:
  export GEMINI_TASK_ACP_CODESIGN_IDENTITY=gemini-task-acp-local
  make

Or:
  make CODESIGN_IDENTITY=gemini-task-acp-local

Check signature / DR:
  scripts/codesign-local.sh --check
EOF
}

print_help() {
  cat <<EOF
Usage: scripts/codesign-local.sh [OPTIONS]

Sign the gemini-task-acp binary for local E2E testing (avoids repeated Keychain ACL prompts).

Options:
  --binary PATH   Binary to sign (default: .build/gemini-task-acp)
  --identity NAME Codesign identity (default: \${GEMINI_TASK_ACP_CODESIGN_IDENTITY:-gemini-task-acp-local})
  --check         Inspect signature and Designated Requirement (no signing)
  --setup-guide   Print one-time Keychain self-signed cert instructions
  --help          Show this help

Default action: verify identity exists, sign, verify --strict, print DR.
EOF
}

dr_uses_cdhash() {
  local dr="$1"
  case "$dr" in
    *cdhash*) return 0 ;;
    *) return 1 ;;
  esac
}

report_dr() {
  local path="$1"
  local dr
  dr="$(codesign -d -r - "$path" 2>&1)" || die "could not read Designated Requirement for $path"
  echo "$dr"
  if dr_uses_cdhash "$dr"; then
    echo "codesign-local: warning: Designated Requirement still references cdhash (Keychain may re-prompt on rebuild)." >&2
    echo "codesign-local: hint: use a named self-signed Code Signing certificate; run --setup-guide" >&2
  else
    echo "codesign-local: DR appears certificate-subject based (stable across rebuilds)."
  fi
}

run_check() {
  [[ -f "$BINARY" ]] || die "binary not found: $BINARY (build with make first)"
  echo "=== codesign -dv ==="
  codesign -dv "$BINARY" 2>&1 || true
  echo ""
  echo "=== Designated Requirement ==="
  report_dr "$BINARY"
}

identity_exists() {
  local name="$1"
  security find-identity -v -p codesigning 2>/dev/null | grep -Fq " \"$name\""
}

run_sign() {
  [[ -f "$BINARY" ]] || die "binary not found: $BINARY (build with make first)"
  if ! identity_exists "$IDENTITY"; then
    die "codesigning identity not found: \"$IDENTITY\"

Run: scripts/codesign-local.sh --setup-guide"
  fi
  codesign --force --sign "$IDENTITY" "$BINARY"
  codesign --verify --strict "$BINARY"
  echo "codesign-local: signed and verified: $BINARY"
  echo ""
  echo "=== Designated Requirement ==="
  report_dr "$BINARY"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --binary)
      [[ $# -ge 2 ]] || die "--binary requires a path"
      BINARY="$2"
      shift 2
      ;;
    --identity)
      [[ $# -ge 2 ]] || die "--identity requires a name"
      IDENTITY="$2"
      shift 2
      ;;
    --check)
      MODE="check"
      shift
      ;;
    --setup-guide)
      print_setup_guide
      exit 0
      ;;
    --help|-h)
      print_help
      exit 0
      ;;
    *)
      die "unknown option: $1 (try --help)"
      ;;
  esac
done

case "$MODE" in
  check) run_check ;;
  sign) run_sign ;;
  *) die "internal error: unknown mode $MODE" ;;
esac