#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# Standalone tendpup check: shell syntax/lint, vet, format, and tests.
# This is the full local gate; `make test` runs only `go test ./...`
# (see README). Vet and tests are delegated to the Makefile
# targets (single source) instead of being re-implemented here.
set -euo pipefail
cd -- "$(dirname -- "$0")"

echo "=== sh -n (install.sh/uninstall.sh are #!/bin/sh) + bash -n (bash scripts) ==="
sh -n deploy/install.sh
sh -n deploy/uninstall.sh
bash -n deploy/testlib.sh
bash -n deploy/install_test.sh
bash -n deploy/uninstall_test.sh
bash -n check.sh

echo "=== install.sh shell test harness (fake systemctl/uname) ==="
bash deploy/install_test.sh
echo "=== uninstall.sh shell test harness (fake systemctl/id) ==="
bash deploy/uninstall_test.sh
echo "=== shellcheck (required: deploy/install.sh deploy/uninstall.sh deploy/testlib.sh deploy/install_test.sh deploy/uninstall_test.sh) ==="
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck deploy/install.sh deploy/uninstall.sh deploy/testlib.sh deploy/install_test.sh deploy/uninstall_test.sh
  echo "shellcheck: clean"
else
  echo "shellcheck: required but not found (install shellcheck, e.g. via mise)" >&2
  exit 1
fi

echo "=== make vet ==="
make vet

echo "=== gofmt -l (must be empty) ==="
unformatted="$(gofmt -l cmd internal)"
if [ -n "$unformatted" ]; then
  echo "gofmt: unformatted files:" >&2
  echo "$unformatted" >&2
  exit 1
fi

echo "=== make test ==="
make test
