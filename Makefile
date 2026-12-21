# SwiftPM's manifest library on this machine doesn't match its compiler.
# gemini-task-acp has no third-party dependencies, so swiftc is the build.

SWIFT := swiftc
KIT := $(shell find Sources/GeminiTaskACPKit -name '*.swift' | sort)
APP := Sources/gemini-task-acp/main.swift
TESTS := $(shell find Tests -name '*.swift' | sort)
OUT := .build/gemini-task-acp
TEST_BIN := .build/gemini-task-acp-tests
CODESIGN_IDENTITY ?= $(GEMINI_TASK_ACP_CODESIGN_IDENTITY)
RESTART_SCRIPT := scripts/restart-gemini-task-acp.mjs
T3_PORT ?= 3773

.PHONY: all test restart clean inspect inspect-cli inspect-follow trace-on trace-off trace-clear inspect-trace inspect-trace-follow

all: $(OUT)

$(OUT): $(KIT) $(APP)
	mkdir -p .build
	$(SWIFT) -O -swift-version 5 -framework Cocoa -framework ApplicationServices -framework Security -framework LocalAuthentication -lsqlite3 $(KIT) $(APP) -o $(OUT)
ifneq ($(strip $(CODESIGN_IDENTITY)),)
	./scripts/codesign-local.sh --binary $(OUT) --identity "$(CODESIGN_IDENTITY)"
endif

$(TEST_BIN): $(KIT) $(TESTS)
	mkdir -p .build
	$(SWIFT) -swift-version 5 -framework Cocoa -framework ApplicationServices -framework Security -framework LocalAuthentication -lsqlite3 $(KIT) $(TESTS) -o $(TEST_BIN)

test: $(OUT) $(TEST_BIN)
	$(TEST_BIN)
	python3 scripts/test_acp_mock.py

restart: $(OUT)
ifneq ($(strip $(CODESIGN_IDENTITY)),)
	@if ! codesign -dvv "$(OUT)" 2>&1 | grep -qxF -- "Authority=$(CODESIGN_IDENTITY)"; then \
		./scripts/codesign-local.sh --binary "$(OUT)" --identity "$(CODESIGN_IDENTITY)"; \
	fi
else
	@if codesign -dvv "$(OUT)" 2>&1 | grep -q '^Signature=adhoc'; then \
		echo "warning: CODESIGN_IDENTITY is empty; restarting with an ad-hoc signed binary (Keychain may prompt)" >&2; \
	fi
endif
	./$(RESTART_SCRIPT) --port "$(or $(strip $(T3_PORT)),3773)"

clean:
	rm -rf .build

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
