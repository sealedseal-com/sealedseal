# SealedSeal – build and tests. Xcode is taken from /Applications/Xcode.app unless DEVELOPER_DIR is set.
export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer

# Packages to test; can be overridden: make test TEST_PACKAGES=Packages/SealedSealCore
TEST_PACKAGES ?= $(patsubst %/Package.swift,%,$(sort $(wildcard Packages/*/Package.swift)))
# Folders with Swift code that exist (Apps and Spikes come later).
SWIFT_DIRS := $(wildcard Apps Packages Spikes)
JOBS ?= 4
# Tests of SealedSealUI that run at once. Nearly all of them need the main actor: without a limit they all start together
# and wait for it, and the time limit of a test counts that waiting. It does not count the waiting for a turn.
UI_TEST_WIDTH ?= 2
CONFIGURATION ?= Debug
PROJECT := SealedSeal.xcodeproj

.PHONY: test lint format generate build-macos build-ios package-macos clean

# The build system is given because the default one of Xcode 26 does not compile asset catalogs, so pictures are missing.
test:
	@set -e; for p in $(TEST_PACKAGES); do \
		case $$p in *SealedSealUI|*SealedSealUI/) width=$(UI_TEST_WIDTH);; *) width=;; esac; \
		echo "== $$p"; SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$$width scripts/safetest.sh swift test --build-system swiftbuild --package-path $$p -j $(JOBS); \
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

# The project uses the same versions of dependencies as the packages.
generate:
	xcodegen generate --quiet
	mkdir -p $(PROJECT)/project.xcworkspace/xcshareddata/swiftpm
	cp Packages/SealedSealUI/Package.resolved $(PROJECT)/project.xcworkspace/xcshareddata/swiftpm/

# Unsigned unless Config/Local.xcconfig exists; the result is in build/DerivedData/Build/Products.
build-macos: generate
	scripts/safetest.sh xcodebuild build -quiet -project $(PROJECT) -scheme SealedSeal-macOS \
		-configuration $(CONFIGURATION) -destination "platform=macOS" -derivedDataPath build/DerivedData \
		-onlyUsePackageVersionsFromResolvedFile -jobs 3

# For the simulator SDK and never signed; no simulator is started.
build-ios: generate
	scripts/safetest.sh xcodebuild build -quiet -project $(PROJECT) -scheme SealedSeal-iOS \
		-configuration $(CONFIGURATION) -destination "generic/platform=iOS Simulator" \
		-derivedDataPath build/DerivedData -onlyUsePackageVersionsFromResolvedFile -jobs 3 \
		ARCHS=arm64 CODE_SIGNING_ALLOWED=NO

# Signed disk image in build/package; options: make package-macos PACKAGE_FLAGS="--ad-hoc --label alpha"
package-macos:
	scripts/package-macos.sh $(PACKAGE_FLAGS)

clean:
	rm -rf build $(PROJECT)
	rm -rf Packages/*/.build
