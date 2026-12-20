# SPDX-License-Identifier: MPL-2.0
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
GO ?= go
CGO_ENABLED := 0
export CGO_ENABLED

.PHONY: build test vet release clean

build:
	$(GO) build -trimpath -ldflags "-X main.version=$(VERSION)" -o dist/quadletward ./cmd/quadletward

test:
	$(GO) test ./...

vet:
	$(GO) vet ./...

release:
	@set -eu; \
	case "$(VERSION)" in \
	v[0-9][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9].[0-9][0-9]) \
		matches=$$(grep -c '^VERSION="$${QUADLETWARD_VERSION:-[^"]*}"$$' deploy/install.sh || true); \
		if [ "$$matches" != "1" ]; then \
			echo "release: deploy/install.sh must contain exactly one default VERSION line (found $$matches)" >&2; exit 1; \
		fi; \
		default_version=$$(sed -n 's/^VERSION="$${QUADLETWARD_VERSION:-\([^"]*\)}"$$/\1/p' deploy/install.sh); \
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
		stage="dist/release/quadletward-$(VERSION)-linux-$$arch"; \
		rm -rf "$$stage"; mkdir -p "$$stage"; \
		GOOS=linux GOARCH=$$arch $(GO) build -trimpath -ldflags "-X main.version=$(VERSION)" -o "$$stage/quadletward" ./cmd/quadletward; \
		cp deploy/systemd/quadletward.service deploy/systemd/quadletward.timer deploy/install.sh deploy/config.json.example LICENSE "$$stage/"; \
		(cd "$$stage" && sha256sum quadletward quadletward.service quadletward.timer install.sh config.json.example > SHA256SUMS); \
		COPYFILE_DISABLE=1 tar -czf "dist/quadletward-$(VERSION)-linux-$$arch.tar.gz" -C dist/release "quadletward-$(VERSION)-linux-$$arch"; \
		echo "built dist/quadletward-$(VERSION)-linux-$$arch.tar.gz"; \
	done; \
	(cd dist && sha256sum "quadletward-$(VERSION)-linux-amd64.tar.gz" "quadletward-$(VERSION)-linux-arm64.tar.gz" > SHA256SUMS); \
	echo "built dist/SHA256SUMS"

clean:
	rm -rf dist
