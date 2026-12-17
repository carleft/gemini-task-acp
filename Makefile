# SwiftPM's manifest library on this machine doesn't match its compiler.
# gemdex has no third-party dependencies, so swiftc is the build.

SWIFT := swiftc
SOURCES := $(shell find Sources -name '*.swift' | sort)
OUT := .build/gemdex

.PHONY: all clean

all: $(OUT)

$(OUT): $(SOURCES)
	mkdir -p .build
	$(SWIFT) -O -swift-version 5 -framework Cocoa -framework ApplicationServices -lsqlite3 $(SOURCES) -o $(OUT)

clean:
	rm -rf .build
