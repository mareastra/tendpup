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
