# SwiftPM's manifest library on this machine doesn't match its compiler.
# gemini-task-acp has no third-party dependencies, so swiftc is the build.

SWIFT := swiftc
KIT := $(shell find Sources/GeminiTaskACPKit -name '*.swift' | sort)
APP := Sources/gemini-task-acp/main.swift
TESTS := $(shell find Tests -name '*.swift' | sort)
OUT := .build/gemini-task-acp
TEST_BIN := .build/gemini-task-acp-tests
CODESIGN_IDENTITY ?= $(GEMINI_TASK_ACP_CODESIGN_IDENTITY)
ifeq ($(strip $(CODESIGN_IDENTITY)),)
CODESIGN_IDENTITY := $(strip $(GEMINI_TASK_ACP_CODESIGN_IDENTITY))
endif
RESTART_SCRIPT := scripts/restart-gemini-task-acp.mjs
T3_PORT ?= 3773
NPM_VERSION ?= 0.0.0-dev.1
NPM_OUT_DIR ?= dist

.PHONY: all sign test restart clean npm-pack inspect inspect-cli inspect-follow trace-on trace-off trace-clear inspect-trace inspect-trace-follow

all: sign

$(OUT): $(KIT) $(APP)
	mkdir -p .build
	$(SWIFT) -O -swift-version 5 -framework Cocoa -framework ApplicationServices -framework Security -framework LocalAuthentication -lsqlite3 $(KIT) $(APP) -o $(OUT)

sign: $(OUT)
ifneq ($(strip $(CODESIGN_IDENTITY)),)
	./scripts/codesign-local.sh --ensure --binary "$(OUT)" --identity "$(CODESIGN_IDENTITY)"
else
	@if codesign -dvv "$(OUT)" 2>&1 | grep -q '^Signature=adhoc'; then \
		echo "warning: CODESIGN_IDENTITY is empty; $(OUT) is ad-hoc signed (Keychain will re-prompt after each rebuild)" >&2; \
	fi
endif

$(TEST_BIN): $(KIT) $(TESTS)
	mkdir -p .build
	$(SWIFT) -swift-version 5 -framework Cocoa -framework ApplicationServices -framework Security -framework LocalAuthentication -lsqlite3 $(KIT) $(TESTS) -o $(TEST_BIN)

test: sign $(TEST_BIN)
	python3 scripts/check_architecture_dag.py
	python3 scripts/check_design_guards.py
	$(TEST_BIN)
	python3 scripts/test_acp_mock.py

restart: sign
	./$(RESTART_SCRIPT) --port "$(or $(strip $(T3_PORT)),3773)"

clean:
	rm -rf .build

npm-pack:
	./scripts/pack-npm.sh --version "$(NPM_VERSION)" --out-dir "$(NPM_OUT_DIR)"

inspect:
	python3 scripts/acp_inspector.py

inspect-cli:
	python3 scripts/acp_inspector.py --latest

inspect-follow:
	python3 scripts/acp_inspector.py --follow

trace-on:
	python3 scripts/acp_inspector.py --trace-on

trace-off:
	python3 scripts/acp_inspector.py --trace-off

trace-clear:
	python3 scripts/acp_inspector.py --trace-clear

inspect-trace:
	python3 scripts/acp_inspector.py --trace-latest

inspect-trace-follow:
	python3 scripts/acp_inspector.py --trace-follow
