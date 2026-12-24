#!/usr/bin/env bash
# Build a macOS release archive for gemini-task-acp.
#
# Version hook (temporary compile tree only; Sources/ is never modified):
#   Product.version is `static let version = "<semver>"` in
#   Sources/GeminiTaskACPKit/Support/Product.swift. This script copies the Swift
#   sources into a temp directory and rewrites that assignment to --version.
#   When Product.swift references ProductVersionOverride, it also writes
#   ProductVersionOverride.swift (`static let value = "<semver>"`) and
#   compiles with -D GEMINI_TASK_ACP_VERSION_OVERRIDE, so a later
#   `#if GEMINI_TASK_ACP_VERSION_OVERRIDE` branch can read that value.
#   swiftc -D defines a compilation condition, not a string, so the temp
#   rewrite is what actually changes Product.version today.
#
# Usage:
#   scripts/build-release.sh --version <semver> [--arch arm64|x86_64|universal]
#                            [--out-dir <dir>] [--sign-identity <id>]
#                            [--keychain <path>] [--dry-run]
#
# Default --arch is universal. Default --out-dir is dist.
# GEMINI_TASK_ACP_MACOS_TARGET overrides the deployment target (default 14.0).
# The archive is <out-dir>/gemini-task-acp-v<version>-darwin-<arch>.tar.gz
# plus <tarball>.sha256. The tarball contains gemini-task-acp and LICENSE.

set -euo pipefail

VERSION=""
ARCH="universal"
OUT_DIR="dist"
SIGN_IDENTITY=""
KEYCHAIN=""
DRY_RUN=0
MACOS_TARGET="${GEMINI_TASK_ACP_MACOS_TARGET:-14.0}"
NCPU="$(sysctl -n hw.ncpu 2>/dev/null || true)"
[[ "$NCPU" =~ ^[0-9]+$ && "$NCPU" -gt 0 ]] || NCPU=4
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
WORK=""
ARM64_PID=""
X86_64_PID=""

die() {
  echo "build-release: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: scripts/build-release.sh --version <semver> [--arch arm64|x86_64|universal]
                                [--out-dir <dir>] [--sign-identity <id>]
                                [--keychain <path>] [--dry-run]

Compiles Sources into a temp directory (never .build/) with
swiftc -O -whole-module-optimization -num-threads <ncpu> -swift-version 5
  -framework Cocoa -framework ApplicationServices -framework Security
  -framework LocalAuthentication -lsqlite3
  (universal builds with ncpu >= 3 compile arm64 and x86_64 concurrently
  using max(1, (ncpu + 1) / 2) threads per slice),
then writes gemini-task-acp-v<version>-darwin-<arch>.tar.gz and <tarball>.sha256.
EOF
}

kill_slice_pids() {
  local pid
  for pid in "$ARM64_PID" "$X86_64_PID"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  for pid in "$ARM64_PID" "$X86_64_PID"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null || true
    fi
  done
  ARM64_PID=""
  X86_64_PID=""
}

cleanup() {
  kill_slice_pids
  if [[ -n "${WORK}" && -d "${WORK}" ]]; then
    rm -rf "${WORK}"
  fi
}

on_signal() {
  local code="$1"
  kill_slice_pids
  exit "$code"
}
trap cleanup EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || die "missing value for --version"
      VERSION="$2"
      shift 2
      ;;
    --arch)
      [[ $# -ge 2 ]] || die "missing value for --arch"
      ARCH="$2"
      shift 2
      ;;
    --out-dir)
      [[ $# -ge 2 ]] || die "missing value for --out-dir"
      OUT_DIR="$2"
      shift 2
      ;;
    --sign-identity)
      [[ $# -ge 2 ]] || die "missing value for --sign-identity"
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    --keychain)
      [[ $# -ge 2 ]] || die "missing value for --keychain"
      KEYCHAIN="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "unknown argument: $1"
      ;;
  esac
done

[[ -n "$VERSION" ]] || die "missing --version"
if [[ "$VERSION" == v* ]]; then
  VERSION="${VERSION#v}"
fi
# SemVer 2.0.0: hyphens are allowed inside prerelease and build identifiers.
# Empty identifiers and consecutive dots are not. Numeric identifiers cannot
# have leading zeros (build metadata can).
semver_re='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-((0|[1-9][0-9]*|[0-9]*[a-zA-Z-][0-9a-zA-Z-]*)(\.(0|[1-9][0-9]*|[0-9]*[a-zA-Z-][0-9a-zA-Z-]*))*))?(\+([0-9a-zA-Z-]+(\.[0-9a-zA-Z-]+)*))?$'
if [[ ! "$VERSION" =~ $semver_re ]]; then
  die "version must be semver (optional leading v): ${VERSION}"
fi

case "$ARCH" in
  arm64|x86_64|universal) ;;
  *) die "unsupported arch: ${ARCH} (use arm64, x86_64, or universal)" ;;
esac

command -v python3 >/dev/null 2>&1 || die "python3 is required to apply the version hook"
OUT_REAL="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$OUT_DIR")"
case "$OUT_REAL" in
  */.build|*/.build/*)
    die "refusing to write into .build/ (${OUT_DIR})"
    ;;
esac

KIT="${ROOT}/Sources/GeminiTaskACPKit"
MAIN_SWIFT="${ROOT}/Sources/gemini-task-acp/main.swift"
PRODUCT_REL="Support/Product.swift"
PRODUCT_SWIFT="${KIT}/${PRODUCT_REL}"
[[ -d "$KIT" ]] || die "missing ${KIT}"
[[ -f "$MAIN_SWIFT" ]] || die "missing ${MAIN_SWIFT}"
[[ -f "$PRODUCT_SWIFT" ]] || die "missing ${PRODUCT_SWIFT}"
[[ -f "$ROOT/LICENSE" ]] || die "missing LICENSE: ${ROOT}/LICENSE"

ARCHIVE_NAME="gemini-task-acp-v${VERSION}-darwin-${ARCH}.tar.gz"
IDENTIFIER="com.github.carleft.gemini-task-acp"

apply_version() {
  local product_path="$1"
  local compile_dir="$2"
  local mode="$3"
  python3 - "$product_path" "$compile_dir" "$VERSION" "$mode" "$ROOT" <<'PY'
import pathlib, re, sys

product_path = pathlib.Path(sys.argv[1])
compile_dir_arg = sys.argv[2]
version = sys.argv[3]
mode = sys.argv[4]
repo = pathlib.Path(sys.argv[5]).resolve()

if not re.fullmatch(
    r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)"
    r"(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?"
    r"(?:\+([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?",
    version,
):
    sys.exit("build-release: refusing to embed an unsafe version string")

version_re = re.compile(r'(static let version(?:\s*:\s*String)?\s*=\s*")[^"]*(")')
value_re = re.compile(r'(static let value(?:\s*:\s*String)?\s*=\s*")[^"]*(")')

def replace(text, pattern):
    return pattern.subn(lambda match: match.group(1) + version + match.group(2), text, count=1)

product_text = product_path.read_text()
actions = []
if version_re.search(product_text):
    actions.append("Product.version")
if "ProductVersionOverride" in product_text:
    actions.append("ProductVersionOverride")

if mode == "check":
    if not actions:
        sys.stderr.write(
            "build-release: no version hook matched in Product.swift.\n"
            "Expected `static let version = \"<semver>\"`,\n"
            "or a ProductVersionOverride reference for generated ProductVersionOverride.swift.\n"
        )
        sys.exit(1)
    print("version hook: " + ", ".join(actions) + ' -> "' + version + '"')
    print("compile flag: -D GEMINI_TASK_ACP_VERSION_OVERRIDE")
    sys.exit(0)

if mode != "write":
    sys.exit("build-release: unknown version-hook mode")
if not compile_dir_arg:
    sys.exit("build-release: missing temporary compile directory")

compile_dir = pathlib.Path(compile_dir_arg).resolve()
sources = (repo / "Sources").resolve()
build_dir = (repo / ".build").resolve()
try:
    product_path.resolve().relative_to(sources)
    sys.exit("build-release: refusing to modify Sources/")
except ValueError:
    pass
if build_dir in compile_dir.parents or compile_dir == build_dir:
    sys.exit("build-release: refusing to use .build/")
try:
    product_path.resolve().relative_to(compile_dir)
except ValueError:
    sys.exit("build-release: Product.swift is not in the temporary compile directory")

changed = 0
updated, count = replace(product_text, version_re)
if count:
    product_path.write_text(updated)
    changed += count
    print('version hook: rewrote Product.swift static let version = "' + version + '"')

override_path = compile_dir / "ProductVersionOverride.swift"
if override_path.exists():
    override_text = override_path.read_text()
    updated, count = replace(override_text, value_re)
    if count:
        override_path.write_text(updated)
        changed += count
        print('version hook: rewrote ProductVersionOverride.value = "' + version + '"')
elif "ProductVersionOverride" in product_text:
    override_path.write_text(
        "// Generated by scripts/build-release.sh for this compilation only.\n"
        "enum ProductVersionOverride {\n"
        '    static let value = "' + version + '"\n'
        "}\n"
    )
    changed += 1
    print('version hook: generated ProductVersionOverride.swift value = "' + version + '"')

if changed == 0:
    sys.stderr.write(
        "build-release: version hook matched but nothing was rewritten.\n"
        "Expected `static let version = \"<semver>\"` in the temporary Product.swift,\n"
        "or ProductVersionOverride.value.\n"
    )
    sys.exit(1)
PY
}

print_swiftc() {
  local arch="$1"
  local out_bin="$2"
  local threads="${3:-$NCPU}"
  local target="${arch}-apple-macosx${MACOS_TARGET}"
  printf 'swiftc -O -whole-module-optimization -num-threads %s -swift-version 5 -target %s -sdk $(xcrun --show-sdk-path --sdk macosx) -D GEMINI_TASK_ACP_VERSION_OVERRIDE -framework Cocoa -framework ApplicationServices -framework Security -framework LocalAuthentication -lsqlite3 -o %s <temp>/kit/**/*.swift <temp>/app/main.swift\n' \
    "$threads" "$target" "$out_bin"
}

run_swiftc() {
  local arch="$1"
  local out_bin="$2"
  local threads="${3:-$NCPU}"
  local exec_mode="${4:-}"
  local target="${arch}-apple-macosx${MACOS_TARGET}"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    print_swiftc "$arch" "$out_bin" "$threads"
    return 0
  fi
  local -a cmd
  cmd=(
    swiftc -O -whole-module-optimization -num-threads "$threads" -swift-version 5
    -target "$target"
    -sdk "$SDK"
    -D GEMINI_TASK_ACP_VERSION_OVERRIDE
    -framework Cocoa
    -framework ApplicationServices
    -framework Security
    -framework LocalAuthentication
    -lsqlite3
    -o "$out_bin"
    "${SWIFT_SOURCES[@]}"
  )
  if [[ "$exec_mode" == "exec" ]]; then
    exec "${cmd[@]}"
  fi
  "${cmd[@]}"
}

pid_alive() {
  local pid="$1"
  local stat
  [[ -n "$pid" ]] || return 1
  stat="$(ps -o stat= -p "$pid" 2>/dev/null || true)"
  stat="${stat#"${stat%%[![:space:]]*}"}"
  [[ -n "$stat" && "${stat#Z}" == "$stat" ]]
}

build_universal_parallel() {
  local arm64_bin="$1"
  local x86_64_bin="$2"
  local slice_threads=$(( (NCPU + 1) / 2 ))
  if [[ "$slice_threads" -lt 1 ]]; then
    slice_threads=1
  fi
  local arm64_log="${WORK}/swiftc-arm64.log"
  local x86_64_log="${WORK}/swiftc-x86_64.log"
  local arm64_rc=0
  local x86_64_rc=0
  local arm64_done=0
  local x86_64_done=0

  run_swiftc arm64 "$arm64_bin" "$slice_threads" exec >"$arm64_log" 2>&1 &
  ARM64_PID=$!
  run_swiftc x86_64 "$x86_64_bin" "$slice_threads" exec >"$x86_64_log" 2>&1 &
  X86_64_PID=$!

  while [[ "$arm64_done" -eq 0 && "$x86_64_done" -eq 0 ]]; do
    if ! pid_alive "$ARM64_PID"; then
      wait "$ARM64_PID" || arm64_rc=$?
      arm64_done=1
      if [[ "$arm64_rc" -ne 0 ]] && pid_alive "$X86_64_PID"; then
        kill -TERM "$X86_64_PID" 2>/dev/null || true
      fi
      break
    fi
    if ! pid_alive "$X86_64_PID"; then
      wait "$X86_64_PID" || x86_64_rc=$?
      x86_64_done=1
      if [[ "$x86_64_rc" -ne 0 ]] && pid_alive "$ARM64_PID"; then
        kill -TERM "$ARM64_PID" 2>/dev/null || true
      fi
      break
    fi
    sleep 0.2
  done

  if [[ "$arm64_done" -eq 0 ]]; then
    wait "$ARM64_PID" || arm64_rc=$?
  fi
  if [[ "$x86_64_done" -eq 0 ]]; then
    wait "$X86_64_PID" || x86_64_rc=$?
  fi
  ARM64_PID=""
  X86_64_PID=""

  if [[ "$arm64_rc" -ne 0 || "$x86_64_rc" -ne 0 ]]; then
    echo "build-release: === arm64 slice log (exit ${arm64_rc}) ===" >&2
    if [[ -f "$arm64_log" ]]; then
      cat "$arm64_log" >&2
    fi
    echo "build-release: === x86_64 slice log (exit ${x86_64_rc}) ===" >&2
    if [[ -f "$x86_64_log" ]]; then
      cat "$x86_64_log" >&2
    fi
    die "universal build failed (arm64 exit=${arm64_rc}, x86_64 exit=${x86_64_rc})"
  fi

  if [[ -s "$arm64_log" ]]; then
    echo "build-release: === arm64 slice log ===" >&2
    cat "$arm64_log" >&2
  fi
  if [[ -s "$x86_64_log" ]]; then
    echo "build-release: === x86_64 slice log ===" >&2
    cat "$x86_64_log" >&2
  fi
}

sign_bin() {
  local bin="$1"
  if [[ -z "$SIGN_IDENTITY" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf 'codesign --force --sign - --identifier %q %q\n' "$IDENTIFIER" "$bin"
      return 0
    fi
    codesign --force --sign - --identifier "$IDENTIFIER" "$bin"
    codesign --verify --strict --verbose=2 "$bin"
    return 0
  fi
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf 'codesign --force --sign %q --options runtime --timestamp --identifier %q' \
      "$SIGN_IDENTITY" "$IDENTIFIER"
    if [[ -n "$KEYCHAIN" ]]; then
      printf ' --keychain %q' "$KEYCHAIN"
    fi
    printf ' %q\n' "$bin"
    return 0
  fi
  local -a args
  args=(--force --sign "$SIGN_IDENTITY" --options runtime --timestamp --identifier "$IDENTIFIER")
  if [[ -n "$KEYCHAIN" ]]; then
    args+=(--keychain "$KEYCHAIN")
  fi
  codesign "${args[@]}" "$bin"
  codesign --verify --strict --verbose=2 "$bin"
}

if [[ "$DRY_RUN" -eq 1 ]]; then
  apply_version "$PRODUCT_SWIFT" "" check
  echo "macos target: ${MACOS_TARGET}"
  case "$ARCH" in
    universal)
      print_swiftc arm64 "gemini-task-acp-arm64"
      print_swiftc x86_64 "gemini-task-acp-x86_64"
      echo "lipo -create gemini-task-acp-arm64 gemini-task-acp-x86_64 -output gemini-task-acp"
      ;;
    *)
      print_swiftc "$ARCH" "gemini-task-acp"
      ;;
  esac
  sign_bin "gemini-task-acp"
  echo "archive: ${OUT_DIR}/${ARCHIVE_NAME}"
  echo "checksum: ${OUT_DIR}/${ARCHIVE_NAME}.sha256"
  exit 0
fi

command -v swiftc >/dev/null 2>&1 || die "swiftc not found"
command -v tar >/dev/null 2>&1 || die "tar not found"
command -v shasum >/dev/null 2>&1 || die "shasum not found"
command -v codesign >/dev/null 2>&1 || die "codesign not found"
if [[ "$ARCH" == "universal" ]]; then
  command -v lipo >/dev/null 2>&1 || die "lipo not found"
fi
if ! SDK="$(xcrun --show-sdk-path --sdk macosx)"; then
  die "unable to locate the macOS SDK (xcrun --show-sdk-path --sdk macosx)"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/gemini-task-acp-release.XXXXXX")"
case "$WORK" in
  */.build|*/.build/*) die "temporary directory is inside .build/" ;;
esac
# Kit sources and main.swift stay in separate directories so a kit file named
# main.swift cannot be overwritten by the executable entry point.
KIT_COMPILE="${WORK}/kit"
APP_DIR="${WORK}/app"
STAGE="${WORK}/stage"
mkdir -p "$KIT_COMPILE" "$APP_DIR" "$STAGE" "$OUT_DIR"

while IFS= read -r src; do
  [[ -n "$src" ]] || continue
  rel="${src#"${KIT}/"}"
  dest="${KIT_COMPILE}/${rel}"
  mkdir -p "$(dirname "$dest")"
  cp "$src" "$dest"
done < <(find "$KIT" -name '*.swift' | sort)

cp "$MAIN_SWIFT" "$APP_DIR/main.swift"
apply_version "${KIT_COMPILE}/${PRODUCT_REL}" "$KIT_COMPILE" write

SWIFT_SOURCES=()
while IFS= read -r src; do
  [[ -n "$src" ]] || continue
  SWIFT_SOURCES+=("$src")
done < <(find "$KIT_COMPILE" -name '*.swift' | sort)
SWIFT_SOURCES+=("$APP_DIR/main.swift")

FINAL="${STAGE}/gemini-task-acp"
case "$ARCH" in
  universal)
    if [[ "$NCPU" -ge 3 ]]; then
      build_universal_parallel "${WORK}/gemini-task-acp-arm64" "${WORK}/gemini-task-acp-x86_64"
    else
      run_swiftc arm64 "${WORK}/gemini-task-acp-arm64"
      run_swiftc x86_64 "${WORK}/gemini-task-acp-x86_64"
    fi
    lipo -create "${WORK}/gemini-task-acp-arm64" "${WORK}/gemini-task-acp-x86_64" -output "$FINAL"
    ;;
  *)
    run_swiftc "$ARCH" "$FINAL"
    ;;
esac
chmod 0755 "$FINAL"
sign_bin "$FINAL"
cp "$ROOT/LICENSE" "$STAGE/LICENSE"

ARCHIVE="${OUT_DIR}/${ARCHIVE_NAME}"
COPYFILE_DISABLE=1 tar -czf "$ARCHIVE" -C "$STAGE" gemini-task-acp LICENSE
digest="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
printf '%s  %s\n' "$digest" "$(basename "$ARCHIVE")" > "${ARCHIVE}.sha256"
echo "$ARCHIVE"
echo "${ARCHIVE}.sha256"
