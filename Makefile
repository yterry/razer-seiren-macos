VERSION ?= 0.0.0-dev

.PHONY: build test app release-unsigned release-signed notarize clean

build:
	swift build -c release

test:
	bash scripts/test-notarize.sh
	bash scripts/test-release-checksum.sh
	bash scripts/test-release-notes.sh
	bash scripts/test-release-version.sh
	bash scripts/test-verify-release.sh
	bash scripts/test-update-tap.sh
	bash scripts/test-check-driver-version.sh
	bash scripts/check-driver-version.sh
	bash scripts/test-driver-scripts.sh
	bash scripts/test-driver.sh
	bash scripts/test-device-registry.sh
	swift test

## app: assemble dist/Seiren.app (+ zip + sha256). Ad-hoc signed unless SIGN_ID set.
app:
	VERSION=$(VERSION) scripts/package.sh

## release-unsigned: ad-hoc .app for GitHub Releases (Gatekeeper bypass needed).
release-unsigned: app

## release-signed: Developer ID build. Requires SIGN_ID="Developer ID Application: ...".
release-signed:
	VERSION=$(VERSION) SIGN_ID="$(SIGN_ID)" scripts/package.sh

## notarize: notarize + staple the signed app (requires a paid Developer ID).
notarize: release-signed
	VERSION=$(VERSION) scripts/notarize.sh

clean:
	rm -rf .build dist
