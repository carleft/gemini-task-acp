# SwiftPM's manifest library on this machine doesn't match its compiler.
# gemini-task-acp has no third-party dependencies, so swiftc is the build.

SWIFT := swiftc
KIT := $(shell find Sources/GeminiTaskACPKit -name '*.swift' | sort)
APP := Sources/gemini-task-acp/main.swift
TESTS := $(shell find Tests -name '*.swift' | sort)
OUT := .build/gemini-task-acp
DEBUG_APP := .build/gemini-task-acp-debug
TEST_BIN := .build/gemini-task-acp-tests
OBJ_ROOT := .build/obj
DEBUG_OBJ_DIR := $(OBJ_ROOT)/debug-app
TEST_OBJ_DIR := $(OBJ_ROOT)/tests
NCPU := $(or $(shell sysctl -n hw.ncpu 2>/dev/null),4)
FRAMEWORKS := -framework Cocoa -framework ApplicationServices -framework Security -framework LocalAuthentication -lsqlite3
CODESIGN_IDENTITY ?= $(GEMINI_TASK_ACP_CODESIGN_IDENTITY)
ifeq ($(strip $(CODESIGN_IDENTITY)),)
CODESIGN_IDENTITY := $(strip $(GEMINI_TASK_ACP_CODESIGN_IDENTITY))
endif
RESTART_SCRIPT := scripts/restart-gemini-task-acp.mjs
T3_PORT ?= 3773
NPM_VERSION ?= 0.0.0-dev.1
NPM_OUT_DIR ?= dist
TRACE_LOG_DIR := $(or $(strip $(GEMINI_TASK_ACP_LOG_DIR)),$(HOME)/.config/gemini-task-acp)
TRACE_DIR := $(or $(strip $(GEMINI_TASK_ACP_TRACE_DIR)),$(TRACE_LOG_DIR)/traces)

.PHONY: all sign test test-suite restart clean npm-pack check-guards FORCE trace-on trace-off trace-clear

all: sign

$(OUT): $(KIT) $(APP)
	mkdir -p .build
	$(SWIFT) -O -whole-module-optimization -num-threads $(NCPU) -swift-version 5 $(FRAMEWORKS) $(KIT) $(APP) -o $(OUT)

sign: $(OUT)
ifneq ($(strip $(CODESIGN_IDENTITY)),)
	./scripts/codesign-local.sh --ensure --binary "$(OUT)" --identity "$(CODESIGN_IDENTITY)"
else
	@if codesign -dvv "$(OUT)" 2>&1 | grep -q '^Signature=adhoc'; then \
		echo "warning: CODESIGN_IDENTITY is empty; $(OUT) is ad-hoc signed (Keychain will re-prompt after each rebuild)" >&2; \
	fi
endif

# Source-list stamps only change when files are added or removed, so the
# incremental build reruns and prunes stale objects on add/remove.
$(DEBUG_OBJ_DIR)/sources.txt: FORCE
	@mkdir -p $(DEBUG_OBJ_DIR)
	@printf '%s\n' $(KIT) $(APP) > $@.tmp
	@if cmp -s $@.tmp $@; then rm -f $@.tmp; else mv $@.tmp $@; fi

$(TEST_OBJ_DIR)/sources.txt: FORCE
	@mkdir -p $(TEST_OBJ_DIR)
	@printf '%s\n' $(KIT) $(TESTS) > $@.tmp
	@if cmp -s $@.tmp $@; then rm -f $@.tmp; else mv $@.tmp $@; fi

$(DEBUG_APP): $(DEBUG_OBJ_DIR)/sources.txt $(KIT) $(APP) scripts/gen_output_file_map.py
	@mkdir -p $(DEBUG_OBJ_DIR)
	python3 scripts/gen_output_file_map.py --build-dir $(DEBUG_OBJ_DIR) --module GeminiTaskACPApp --files-from $(DEBUG_OBJ_DIR)/sources.txt
	$(SWIFT) -c -incremental -enable-batch-mode -j $(NCPU) -swift-version 5 -module-name GeminiTaskACPApp -output-file-map $(DEBUG_OBJ_DIR)/output-file-map.json $(KIT) $(APP)
	$(SWIFT) -swift-version 5 -o $@ $(DEBUG_OBJ_DIR)/*.o $(FRAMEWORKS)

$(TEST_BIN): $(TEST_OBJ_DIR)/sources.txt $(KIT) $(TESTS) scripts/gen_output_file_map.py
	@mkdir -p $(TEST_OBJ_DIR)
	python3 scripts/gen_output_file_map.py --build-dir $(TEST_OBJ_DIR) --module GeminiTaskACPTests --files-from $(TEST_OBJ_DIR)/sources.txt
	$(SWIFT) -c -incremental -enable-batch-mode -j $(NCPU) -swift-version 5 -module-name GeminiTaskACPTests -output-file-map $(TEST_OBJ_DIR)/output-file-map.json $(KIT) $(TESTS)
	$(SWIFT) -swift-version 5 -o $@ $(TEST_OBJ_DIR)/*.o $(FRAMEWORKS)

check-guards:
	python3 scripts/check_architecture_dag.py
	python3 scripts/check_design_guards.py
	python3 scripts/check_test_guards.py

test: check-guards
	@$(MAKE) --no-print-directory $(TEST_BIN) $(DEBUG_APP)
	@python3 scripts/run_unit_shards.py --binary $(TEST_BIN) & unit_pid=$$!; \
	python3 scripts/test_acp_mock.py --binary $(DEBUG_APP) & mock_pid=$$!; \
	status=0; \
	wait $$unit_pid || status=1; \
	wait $$mock_pid || status=1; \
	exit $$status

test-suite: $(TEST_BIN)
	@if [ -z "$(strip $(SUITE))" ]; then \
		echo "usage: make test-suite SUITE=<name[,name2...]>" >&2; \
		exit 2; \
	fi
	$(TEST_BIN) --suite "$(SUITE)"

restart: sign
	./$(RESTART_SCRIPT) --port "$(or $(strip $(T3_PORT)),3773)"

clean:
	rm -rf .build

FORCE:

npm-pack:
	./scripts/pack-npm.sh --version "$(NPM_VERSION)" --out-dir "$(NPM_OUT_DIR)"

trace-on:
	@if [ -L "$(TRACE_LOG_DIR)" ]; then \
		echo "error: refusing to use symlink log directory $(TRACE_LOG_DIR)" >&2; exit 1; \
	fi
	@mkdir -p -m 0700 "$(TRACE_LOG_DIR)" && chmod 0700 "$(TRACE_LOG_DIR)"
	@toggle="$(TRACE_LOG_DIR)/trace-content.enabled"; \
	if [ -L "$$toggle" ] || { [ -e "$$toggle" ] && [ ! -f "$$toggle" ]; }; then \
		echo "error: refusing to write non-regular file $$toggle" >&2; exit 1; \
	fi; \
	(umask 077 && : > "$$toggle") && chmod 0600 "$$toggle" && echo "TurnTrace enabled: $$toggle"

trace-off:
	@if [ -L "$(TRACE_LOG_DIR)" ]; then \
		echo "error: refusing to use symlink log directory $(TRACE_LOG_DIR)" >&2; exit 1; \
	fi
	@toggle="$(TRACE_LOG_DIR)/trace-content.enabled"; \
	if [ -L "$$toggle" ] || { [ -e "$$toggle" ] && [ ! -f "$$toggle" ]; }; then \
		echo "error: refusing to remove non-regular file $$toggle" >&2; exit 1; \
	fi; \
	rm -f "$$toggle" && echo "TurnTrace disabled: $$toggle"

trace-clear:
	@if [ -L "$(TRACE_LOG_DIR)" ]; then \
		echo "error: refusing to use symlink log directory $(TRACE_LOG_DIR)" >&2; exit 1; \
	fi
	@last="$(TRACE_LOG_DIR)/last-trace.jsonl"; \
	if [ -L "$$last" ] || { [ -e "$$last" ] && [ ! -f "$$last" ]; }; then \
		echo "error: refusing to remove non-regular file $$last" >&2; exit 1; \
	fi; \
	rm -f "$$last"
	@if [ -L "$(TRACE_DIR)" ]; then \
		echo "error: refusing to clear symlink trace directory $(TRACE_DIR)" >&2; exit 1; \
	elif [ -d "$(TRACE_DIR)" ]; then \
		find "$(TRACE_DIR)" -maxdepth 1 -type f -name '*.jsonl' -delete; \
	fi
	@echo "TurnTrace files cleared in $(TRACE_LOG_DIR) and $(TRACE_DIR)"
