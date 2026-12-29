VERSION ?= 0.0.0-dev

.PHONY: build test test-scripts app release-unsigned release-signed notarize clean

build:
	swift build -c release

## test-scripts: every check that needs no XCTest, so it runs with only the Command Line Tools.
## scripts/run-checks.sh runs them four at a time.
test-scripts:
	bash scripts/run-checks.sh \
	  scripts/test-package.sh \
	  scripts/test-notarize.sh \
	  scripts/test-release-checksum.sh \
	  scripts/test-release-notes.sh \
	  scripts/test-release-version.sh \
	  scripts/test-verify-release.sh \
	  scripts/test-notices.sh \
	  scripts/test-update-tap.sh \
	  scripts/test-check-driver-version.sh \
	  scripts/check-driver-version.sh \
	  scripts/test-driver-scripts.sh \
	  scripts/test-driver.sh \
	  scripts/test-device-registry.sh \
	  scripts/test-makefile.sh \
	  scripts/test-run-checks.sh

test: test-scripts
	swift test

## app: assemble dist/Seiren.app (+ zip + sha256). Ad-hoc signed unless SIGN_ID set.
app:
	VERSION=$(VERSION) scripts/package.sh

## release-unsigned: ad-hoc .app for GitHub Releases (Gatekeeper bypass needed).
release-unsigned: app

## release-signed: Developer ID build. Requires SIGN_ID="Developer ID Application: ...".
release-signed:
	$(if $(strip $(SIGN_ID)),,$(error SIGN_ID is required, such as SIGN_ID="Developer ID Application: Name (TEAMID)"))
	VERSION=$(VERSION) SIGN_ID="$(SIGN_ID)" scripts/package.sh

## notarize: notarize + staple the signed app (requires a paid Developer ID).
notarize: release-signed
	VERSION=$(VERSION) scripts/notarize.sh

clean:
	rm -rf .build dist
