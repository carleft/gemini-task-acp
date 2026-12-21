#!/usr/bin/env bash
# Sign a local gemini-task-acp binary with a stable Code Signing identity
# (prefer an Apple Development certificate) so macOS Keychain ACL prompts stay
# stable across repeated `make` rebuilds.
#
# Usage:
#   scripts/codesign-local.sh [--binary PATH] [--identity NAME]
#   scripts/codesign-local.sh --ensure [--binary PATH] [--identity NAME]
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
Local codesign setup (one-time)

Why: macOS Keychain enforces TWO independent ACL checks on "Gemini Safe Storage":
  1. Application Designated Requirement (entry 0): satisfied by a stable
     certificate-subject DR (no cdhash).
  2. Keychain Partition ID (entry 3): macOS assigns `teamid:<TEAMID>` ONLY to
     Apple-issued signing certificates with a real TeamIdentifier (including a
     FREE Apple ID Personal Team "Apple Development" certificate from Xcode).
     Self-signed certificates have `TeamIdentifier=not set`, so macOS falls back
     to `cdhash:<binary-hash>` for partition_id and re-prompts Keychain on EVERY
     rebuild even when entry 0 says (OK).

Recommended (true zero-prompt across rebuilds — free Apple ID works):
  1. Open Xcode → Settings → Accounts → sign in with your Apple ID.
  2. Click "Manage Certificates..." → "+" → "Apple Development".
  3. Find the exact identity name:
       security find-identity -v -p codesigning
     (looks like: "Apple Development: Your Name (XXXXXXXXXX)")
  4. Build & sign with that identity:
       export GEMINI_TASK_ACP_CODESIGN_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)"
       make
  5. Click "Always Allow" ONCE on the first Keychain prompt. Subsequent rebuilds
     keep the same `teamid:<TEAMID>` partition_id and will not re-prompt.

Fallback (self-signed cert — fixes DR only; still re-prompts due to partition_id):
  1. Keychain Access → Certificate Assistant → Create a Certificate…
  2. Name: gemini-task-acp-local, Identity Type: Self Signed Root,
     Certificate Type: Code Signing.

Check signature, DR, and TeamIdentifier:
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
  --ensure        Sign only when the binary is not already signed with the identity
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
  local dr dv
  dr="$(codesign -d -r - "$path" 2>&1)" || die "could not read Designated Requirement for $path"
  dv="$(codesign -dv "$path" 2>&1 || true)"
  echo "$dr"
  if dr_uses_cdhash "$dr"; then
    echo "codesign-local: warning: Designated Requirement still references cdhash (Keychain may re-prompt on rebuild)." >&2
    echo "codesign-local: hint: use an Apple Development certificate; run --setup-guide" >&2
  elif echo "$dv" | grep -q "TeamIdentifier=not set"; then
    echo "codesign-local: DR is certificate-subject based, BUT TeamIdentifier=not set (self-signed cert)." >&2
    echo "codesign-local: warning: macOS Keychain partition_id still falls back to cdhash without a TeamIdentifier, so rebuilds will still re-prompt Keychain." >&2
    echo "codesign-local: hint: use a free Xcode 'Apple Development' cert for a stable teamid partition; run --setup-guide" >&2
  else
    echo "codesign-local: DR and TeamIdentifier are stable across rebuilds (teamid partition_id)."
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

run_ensure() {
  [[ -f "$BINARY" ]] || die "binary not found: $BINARY (build with make first)"
  local current
  current="$(codesign -dvv "$BINARY" 2>&1 || true)"
  if echo "$current" | grep -qxF -- "Authority=$IDENTITY" \
     && ! echo "$current" | grep -q '^Signature=adhoc'; then
    return 0
  fi
  run_sign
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
    --ensure)
      MODE="ensure"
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
  ensure) run_ensure ;;
  sign) run_sign ;;
  *) die "internal error: unknown mode $MODE" ;;
esac
