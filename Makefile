# SPDX-License-Identifier: MPL-2.0
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
GO ?= go
CGO_ENABLED := 0
export CGO_ENABLED

.PHONY: build test vet release clean

build:
	$(GO) build -trimpath -ldflags "-X main.version=$(VERSION)" -o dist/tendpup ./cmd/tendpup

test:
	$(GO) test ./...

vet:
	$(GO) vet ./...

release:
	@set -eu; \
	case "$(VERSION)" in \
	v[0-9][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9].[0-9][0-9]) \
		matches=$$(grep -c '^VERSION="$${TENDPUP_VERSION:-[^"]*}"$$' deploy/install.sh || true); \
		if [ "$$matches" != "1" ]; then \
			echo "release: deploy/install.sh must contain exactly one default VERSION line (found $$matches)" >&2; exit 1; \
		fi; \
		default_version=$$(sed -n 's/^VERSION="$${TENDPUP_VERSION:-\([^"]*\)}"$$/\1/p' deploy/install.sh); \
		if [ "$$default_version" != "$(VERSION)" ]; then \
			echo "release: VERSION=$(VERSION) differs from deploy/install.sh default $$default_version; bump deploy/install.sh and deploy/install_test.sh (README.md has no release tag)" >&2; exit 1; \
		fi; \
		if [ ! -r README.md ]; then echo "release: README.md missing or unreadable" >&2; exit 1; fi; \
		readme_tags=$$(grep -oE '\bv[0-9]{4}\.[0-9]{2}\.[0-9]{2}\.[0-9]{2}\b' README.md | sort -u || true); \
		if [ -n "$$readme_tags" ]; then \
			echo "release: README.md must not contain digit-form release tags (found: $$(printf '%s' "$$readme_tags" | tr '\n' ' ')); remove literal tags and use vYYYY.MM.DD.NN" >&2; exit 1; \
		fi; \
		;; \
	esac; \
	for arch in amd64 arm64; do \
		stage="dist/release/tendpup-$(VERSION)-linux-$$arch"; \
		rm -rf "$$stage"; mkdir -p "$$stage"; \
		GOOS=linux GOARCH=$$arch $(GO) build -trimpath -ldflags "-X main.version=$(VERSION)" -o "$$stage/tendpup" ./cmd/tendpup; \
		cp deploy/systemd/tendpup.service deploy/systemd/tendpup.timer deploy/install.sh deploy/uninstall.sh deploy/config.json.example LICENSE "$$stage/"; \
		(cd "$$stage" && sha256sum config.json.example install.sh tendpup tendpup.service tendpup.timer uninstall.sh > SHA256SUMS); \
		COPYFILE_DISABLE=1 tar -czf "dist/tendpup-$(VERSION)-linux-$$arch.tar.gz" -C dist/release "tendpup-$(VERSION)-linux-$$arch"; \
		echo "built dist/tendpup-$(VERSION)-linux-$$arch.tar.gz"; \
	done; \
	(cd dist && sha256sum "tendpup-$(VERSION)-linux-amd64.tar.gz" "tendpup-$(VERSION)-linux-arm64.tar.gz" > SHA256SUMS); \
	echo "built dist/SHA256SUMS"

clean:
	rm -rf dist
