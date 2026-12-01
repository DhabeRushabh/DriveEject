APP_NAME     := DriveEject
BUNDLE_ID    := io.driveeject.app
PLIST_LABEL  := io.driveeject.watch
TARGET       := arm64-apple-macos14.0
PREFIX_APP   := /Applications/$(APP_NAME).app
LAUNCH_AGENT := $(HOME)/Library/LaunchAgents/$(PLIST_LABEL).plist
BUILD_APP    := build/$(APP_NAME).app
BUILD_BIN    := $(BUILD_APP)/Contents/MacOS/$(APP_NAME)
ARCHIVE      := build/$(APP_NAME)-arm64.zip

SOURCES := Sources/DriveManager.swift Sources/AppDelegate.swift Sources/main.swift
SWIFT_FLAGS := -O -whole-module-optimization -warnings-as-errors -target $(TARGET) \
	-import-objc-header Sources/SystemSleepBridge.h \
	-framework AppKit -framework DiskArbitration -framework IOKit

.PHONY: all build test install uninstall dist clean

all: build

build: $(BUILD_BIN)

$(BUILD_BIN): $(SOURCES) Sources/SystemSleepBridge.h Info.plist Resources/AppIcon.icns
	@test "$$(uname -m)" = "arm64" || { echo "Error: $(APP_NAME) requires Apple Silicon (arm64)." >&2; exit 1; }
	@rm -rf "$(BUILD_APP)"
	@mkdir -p "$(BUILD_APP)/Contents/MacOS" "$(BUILD_APP)/Contents/Resources"
	@cp Info.plist "$(BUILD_APP)/Contents/Info.plist"
	@cp Resources/AppIcon.icns "$(BUILD_APP)/Contents/Resources/AppIcon.icns"
	swiftc $(SWIFT_FLAGS) $(SOURCES) -o "$(BUILD_BIN)"
	"$(BUILD_BIN)" --self-test
	codesign --force --deep --sign - -r='designated => identifier "$(BUNDLE_ID)"' "$(BUILD_APP)"

test: build
	./tests/e2e_test.sh build

install: build
	pkill -x $(APP_NAME) 2>/dev/null || true
	rm -rf "$(PREFIX_APP)"
	cp -R "$(BUILD_APP)" "$(PREFIX_APP)"
	@mkdir -p "$(HOME)/Library/LaunchAgents"
	@sed -e 's|__LABEL__|$(PLIST_LABEL)|g' -e 's|__BIN__|$(PREFIX_APP)/Contents/MacOS/$(APP_NAME)|g' \
		Resources/launchagent.plist.in > "$(LAUNCH_AGENT)"
	launchctl bootout "gui/$$(id -u)" "$(LAUNCH_AGENT)" 2>/dev/null || true
	launchctl enable "gui/$$(id -u)/$(PLIST_LABEL)" 2>/dev/null || true
	launchctl bootstrap "gui/$$(id -u)" "$(LAUNCH_AGENT)"
	"$(PREFIX_APP)/Contents/MacOS/$(APP_NAME)" --watch

uninstall:
	pkill -x $(APP_NAME) 2>/dev/null || true
	launchctl bootout "gui/$$(id -u)" "$(LAUNCH_AGENT)" 2>/dev/null || true
	rm -rf "$(PREFIX_APP)" "$(LAUNCH_AGENT)" "$(HOME)/Library/Preferences/$(BUNDLE_ID).plist"

dist: build
	ditto -c -k --keepParent "$(BUILD_APP)" "$(ARCHIVE)"
	shasum -a 256 "$(ARCHIVE)"

clean:
	rm -rf build
