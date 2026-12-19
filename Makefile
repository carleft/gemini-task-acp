# SwiftPM's manifest library on this machine doesn't match its compiler.
# gemini-task-acp has no third-party dependencies, so swiftc is the build.

SWIFT := swiftc
KIT := $(shell find Sources/GeminiTaskACPKit -name '*.swift' | sort)
APP := Sources/gemini-task-acp/main.swift
TESTS := $(shell find Tests -name '*.swift' | sort)
OUT := .build/gemini-task-acp
TEST_BIN := .build/gemini-task-acp-tests

.PHONY: all test clean

all: $(OUT)

$(OUT): $(KIT) $(APP)
	mkdir -p .build
	$(SWIFT) -O -swift-version 5 -framework Cocoa -framework ApplicationServices -framework Security -framework LocalAuthentication -lsqlite3 $(KIT) $(APP) -o $(OUT)

$(TEST_BIN): $(KIT) $(TESTS)
	mkdir -p .build
	$(SWIFT) -swift-version 5 -framework Cocoa -framework ApplicationServices -framework Security -framework LocalAuthentication -lsqlite3 $(KIT) $(TESTS) -o $(TEST_BIN)

test: $(OUT) $(TEST_BIN)
	$(TEST_BIN)
	python3 scripts/test_acp_mock.py

clean:
	rm -rf .build
