# SealedSeal – build and tests. Xcode is taken from /Applications/Xcode.app unless DEVELOPER_DIR is set.
export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer

# Packages to test; can be overridden: make test TEST_PACKAGES=Packages/SealedSealCore
TEST_PACKAGES ?= $(patsubst %/Package.swift,%,$(sort $(wildcard Packages/*/Package.swift)))
# Folders with Swift code that exist (Apps and Spikes come later).
SWIFT_DIRS := $(wildcard Apps Packages Spikes)
JOBS ?= 4

.PHONY: test lint format clean

test:
	@set -e; for p in $(TEST_PACKAGES); do \
		echo "== $$p"; scripts/safetest.sh swift test --package-path $$p -j $(JOBS); \
	done

lint:
ifneq ($(SWIFT_DIRS),)
	swiftlint lint --strict
	swift-format lint --strict -r $(SWIFT_DIRS)
else
	@echo "No Swift code yet."
endif

format:
ifneq ($(SWIFT_DIRS),)
	swift-format format -i -r $(SWIFT_DIRS)
endif

clean:
	rm -rf Packages/*/.build
