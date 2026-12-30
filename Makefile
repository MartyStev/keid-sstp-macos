# Keid — SSTP VPN client for the macOS menu bar.

.PHONY: test test-swift test-helpers test-tools test-tls check-deps sstpc app dmg icon clean

# Recent Command Line Tools include Swift Testing but may lack the
# _Testing_Foundation overlay. These suites use only the base framework.
CLT_FRAMEWORKS := /Library/Developer/CommandLineTools/Library/Developer/Frameworks
XCODE_DEV := $(firstword $(wildcard /Applications/Xcode*.app/Contents/Developer))
test: test-helpers test-swift test-tools

test-tools:
	python3 -B -m unittest discover -s Tests/Scripts

## Integration tests use only a temporary loopback server and a test certificate.
test-tls:
	sh scripts/build-sstpc.sh --check || sh scripts/build-sstpc.sh
	python3 -B scripts/test_tls.py

check-deps:
	python3 -B scripts/check_dependencies.py

test-swift:
	@if xcrun --find xctest >/dev/null 2>&1; then \
		swift test; \
	elif [ -n "$(XCODE_DEV)" ]; then \
		DEVELOPER_DIR="$(XCODE_DEV)" swift test; \
	elif [ -d "$(CLT_FRAMEWORKS)/Testing.framework" ]; then \
		swift test --disable-xctest --enable-swift-testing \
			-Xswiftc "-F$(CLT_FRAMEWORKS)" -Xlinker -rpath -Xlinker "$(CLT_FRAMEWORKS)" \
			-Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays; \
	else \
		echo "Swift Testing is missing. Install Xcode or newer Command Line Tools." >&2; \
		exit 1; \
	fi

test-helpers:
	sh scripts/test-helpers.sh
	@# the helper runs as root: static checks are worth it (brew install shellcheck)
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck -s sh helper/sstp-helper helper/install-helper.sh scripts/*.sh && echo "shellcheck: clean"; \
	else \
		echo "SKIPPED: shellcheck is not installed (brew install shellcheck)."; \
	fi

## Static universal sstpc (OpenSSL + libevent, pinned and checksummed sources).
sstpc:
	sh scripts/build-sstpc.sh

## build/Keid.app, universal, ad-hoc signed unless CODESIGN_IDENTITY is set.
app: test-helpers
	sh scripts/build-app.sh

## build/Keid-<version>.dmg (+ .sha256), notarized when NOTARY_PROFILE is set.
dmg: app
	sh scripts/make-dmg.sh

## Redraws the README images: docs/icon.png and docs/social-preview.png.
icon:
	swift scripts/make-icon.swift build/AppIcon.iconset
	cp build/AppIcon.iconset/icon_256x256@2x.png docs/icon.png
	swift scripts/make-social-preview.swift docs/icon.png docs/social-preview.png

clean:
	rm -rf .build build/*.app build/*.dmg build/*.sha256 build/dmg build/AppIcon.iconset
