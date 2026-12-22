// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

var pullTimeout = 15 * time.Minute

// podmanStartPull starts a transient user unit so image pulls happen in the
// background while old containers keep running. RuntimeMaxSec bounds the
// service's total runtime regardless of Type, so a stalled pull is terminated
// (SIGTERM, then SIGKILL after TimeoutStopSec) instead of waiting forever.
// The wrapper touches the ready marker only after podman pull succeeds:
// successful transient units are garbage-collected immediately by the user
// manager, so the marker (not unit state) is the source of truth. Failed
// units stay loaded and are retained for diagnosis/retry.
func podmanStartPull(image, unit, marker string) error {
	if err := os.MkdirAll(filepath.Dir(marker), 0o700); err != nil {
		return fmt.Errorf("create pull marker directory: %w", err)
	}
	timeout := strconv.Itoa(int(pullTimeout.Seconds())) + "s"
	ctx, cancel := context.WithTimeout(context.Background(), queryTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, "systemd-run", "--user", "--unit="+unit,
		"--property=RuntimeMaxSec="+timeout, "--",
		"/bin/sh", "-c", `podman pull -- "$1" && touch -- "$2"`, "tendpup-pull", image, marker)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	err := cmd.Run()
	if err == nil {
		return nil
	}
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		err = fmt.Errorf("timeout after %s: %w", queryTimeout, context.DeadlineExceeded)
	}
	if msg := sanitizeStderr(stderr.String()); msg != "" {
		return fmt.Errorf("systemd-run %q: %s: %w", unit, msg, err)
	}
	return fmt.Errorf("systemd-run %q: %w", unit, err)
}

func podmanPullState(unit string) (pullObservation, error) {
	out, err := commandOutput("systemctl", "--user", "show",
		"--property=LoadState,ActiveState,Result,ExecMainStatus", "--", unit)
	props := map[string]string{}
	for _, line := range strings.Split(string(out), "\n") {
		k, v, ok := strings.Cut(line, "=")
		if ok {
			props[k] = v
		}
	}
	// systemctl show exits nonzero for units that do not exist yet. Tolerate
	// that before checking the command error, like inspect does. A successful
	// transient unit is GC'd immediately, so callers check the ready marker
	// before querying state; not-found here means never started (or failed to
	// start).
	if props["LoadState"] == "not-found" {
		return pullObservation{state: pullMissing}, nil
	}
	if err != nil {
		return pullObservation{}, fmt.Errorf("pull state %s: %w", unit, err)
	}
	if props["LoadState"] != "loaded" {
		return pullObservation{}, fmt.Errorf("unexpected pull state for %s: LoadState=%q", unit, props["LoadState"])
	}
	active := props["ActiveState"]
	switch active {
	case "active", "activating", "reloading", "deactivating":
		return pullObservation{state: pullRunning}, nil
	case "inactive":
		if props["Result"] == "success" {
			return pullObservation{state: pullSucceeded}, nil
		}
		return pullObservation{state: pullFailed, detail: fmt.Sprintf("Result=%s ExecMainStatus=%s", props["Result"], props["ExecMainStatus"])}, nil
	case "failed":
		return pullObservation{state: pullFailed, detail: fmt.Sprintf("Result=%s ExecMainStatus=%s", props["Result"], props["ExecMainStatus"])}, nil
	default:
		return pullObservation{}, fmt.Errorf("unexpected pull state for %s: ActiveState=%q Result=%q ExecMainStatus=%q", unit, active, props["Result"], props["ExecMainStatus"])
	}
}
