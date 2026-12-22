// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// Per-verb systemd timeouts. start/restart use --no-block and only wait for
// the enqueue RPC, so long image pulls never hold sync.lock: pending state is
// persisted before enqueue and later ticks confirm a new invocation ID. stop
// still blocks (TimeoutStopSec defaults to 90s; allow 100s). Quadlet
// TimeoutStartSec is assumed to be at most 270s, cancelling a stuck pull before
// Podman's external 300s pull cap; cached layers resume on the next tick.
var (
	queryTimeout        = 15 * time.Second
	daemonReloadTimeout = 30 * time.Second
	stopTimeout         = 100 * time.Second
	startTimeout        = 30 * time.Second
	restartTimeout      = 30 * time.Second
)

func actionTimeout(verb string) time.Duration {
	switch verb {
	case "start":
		return startTimeout
	case "restart":
		return restartTimeout
	case "stop":
		return stopTimeout
	case "daemon-reload":
		return daemonReloadTimeout
	default:
		return queryTimeout
	}
}

var systemQuadletRoots = []string{
	"/etc/containers/systemd/users",
	"/usr/share/containers/systemd/users",
}

type status struct {
	source     string
	active     bool
	busy       bool
	invocation string
}

func isActiveState(state string) bool {
	switch state {
	case "active", "activating", "reloading", "deactivating":
		return true
	}
	return false
}

type manager interface {
	checkNative(map[string]bool) error
	inspect(string) (status, error)
	action(string, ...string) error
}

func isGeneratorDir(name string) bool {
	switch filepath.Base(name) {
	case "generator", "generator.early", "generator.late":
		return true
	}
	return false
}

func conflictErr(name, path string) error {
	return fmt.Errorf("%s conflicts with %q", name, path)
}

type systemd struct{}

// A generator can shadow a vendor unit, and the live manager may not yet
// know about a newly written native unit. Inspect the native lookup paths
// as well as the manager's current view before touching the deployment.
func (systemd) checkNative(names map[string]bool) error {
	if len(names) == 0 {
		return nil
	}
	out, err := commandOutput("systemd-analyze", "--user", "unit-paths")
	if err != nil {
		return fmt.Errorf("discover user unit paths: %w", err)
	}
	for _, dir := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		if !filepath.IsAbs(dir) {
			return errors.New("expected an absolute systemd user unit path")
		}
		if isGeneratorDir(dir) {
			continue // Generator ownership is identified via SourcePath.
		}
		for name := range names {
			path := filepath.Join(dir, name)
			if _, err := os.Lstat(path); err == nil {
				return conflictErr(name, path)
			} else if !errors.Is(err, fs.ErrNotExist) {
				return err
			}
		}
	}
	return nil
}

func (systemd) inspect(unit string) (status, error) {
	out, err := commandOutput("systemctl", "--user", "show", "--property=LoadState,ActiveState,SourcePath,FragmentPath,InvocationID,ActiveEnterTimestampMonotonic", "--", unit)
	props := map[string]string{}
	for _, line := range strings.Split(string(out), "\n") {
		k, v, ok := strings.Cut(line, "=")
		if ok {
			props[k] = v
		}
	}
	// A fresh mirror has no generated units yet, and deleting stale Quadlet
	// sources can leave a stale ActiveState behind. systemctl show exits
	// nonzero for not-found units, so tolerate a missing fragment before the
	// error check, but keep rejecting an inconsistent not-found with a path.
	if props["LoadState"] == "not-found" && props["FragmentPath"] == "" {
		return status{}, nil
	}
	if err != nil {
		return status{}, fmt.Errorf("inspect %s: %w", unit, err)
	}
	if props["LoadState"] != "loaded" {
		return status{}, fmt.Errorf("cannot manage %s (load state %q)", unit, props["LoadState"])
	}
	activeState := props["ActiveState"]
	invocation := props["InvocationID"]
	if invocation == "" {
		invocation = props["ActiveEnterTimestampMonotonic"]
	}
	busy := isActiveState(activeState) && activeState != "active"
	source := props["SourcePath"]
	if isGeneratorDir(filepath.Dir(props["FragmentPath"])) {
		if source != "" {
			return status{source: source, active: isActiveState(activeState), busy: busy, invocation: invocation}, nil
		}
	}
	return status{}, fmt.Errorf("%s conflicts with existing service %q", unit, props["FragmentPath"])
}

func (systemd) action(verb string, units ...string) error {
	args := []string{"--user"}
	if verb == "start" || verb == "restart" {
		args = append(args, "--no-block")
	}
	args = append(args, verb, "--")
	args = append(args, units...)
	timeout := actionTimeout(verb)
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, "systemctl", args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	err := cmd.Run()
	if err == nil {
		return nil
	}
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		err = fmt.Errorf("timeout after %s: %w", timeout, context.DeadlineExceeded)
	}
	if msg := sanitizeStderr(stderr.String()); msg != "" {
		return fmt.Errorf("systemctl --user %s %s: %s: %w", verb, strings.Join(units, " "), msg, err)
	}
	return fmt.Errorf("systemctl --user %s %s: %w", verb, strings.Join(units, " "), err)
}

func commandOutput(name string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), queryTimeout)
	defer cancel()
	out, err := exec.CommandContext(ctx, name, args...).Output()
	if err != nil && errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return out, fmt.Errorf("%s timeout after %s: %w", name, queryTimeout, context.DeadlineExceeded)
	}
	return out, err
}

func stripANSI(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); {
		if s[i] != 0x1b {
			b.WriteByte(s[i])
			i++
			continue
		}
		i++
		if i >= len(s) {
			break
		}
		switch s[i] {
		case '[':
			i++
			for i < len(s) && (s[i] < 0x40 || s[i] > 0x7e) {
				i++
			}
			if i < len(s) {
				i++
			}
		case ']':
			i++
			for i < len(s) {
				if s[i] == 0x07 {
					i++
					break
				}
				if s[i] == 0x1b && i+1 < len(s) && s[i+1] == '\\' {
					i += 2
					break
				}
				i++
			}
		default:
			if s[i] >= 0x20 && s[i] <= 0x2f {
				for i < len(s) && s[i] >= 0x20 && s[i] <= 0x2f {
					i++
				}
				if i < len(s) {
					i++
				}
			} else {
				i++
			}
		}
	}
	return b.String()
}

func sanitizeStderr(raw string) string {
	s := stripANSI(raw)
	var b strings.Builder
	space := false
	for _, r := range s {
		if unicode.IsControl(r) || unicode.IsSpace(r) {
			if b.Len() > 0 {
				space = true
			}
			continue
		}
		if space {
			b.WriteByte(' ')
			space = false
		}
		b.WriteRune(r)
	}
	out := b.String()
	const maxStderrBytes = 512
	if len(out) > maxStderrBytes {
		out = out[:maxStderrBytes]
		for len(out) > 0 && !utf8.ValidString(out) {
			out = out[:len(out)-1]
		}
	}
	return out
}

func quadletRoots(home string) []string {
	configHome := os.Getenv("XDG_CONFIG_HOME")
	if !filepath.IsAbs(configHome) {
		configHome = filepath.Join(home, ".config")
	}
	roots := []string{filepath.Join(configHome, "containers/systemd")}
	if runtime := os.Getenv("XDG_RUNTIME_DIR"); runtime != "" {
		roots = append(roots, filepath.Join(runtime, "containers/systemd"))
	}
	return append(roots, systemQuadletRoots...)
}

func isSystemRoot(path string) bool {
	clean := filepath.Clean(path)
	for _, root := range systemQuadletRoots {
		root = filepath.Clean(root)
		if clean == root || strings.HasPrefix(clean, root+string(filepath.Separator)) {
			return true
		}
	}
	return false
}

func isSystemRootDir(path string) bool {
	clean := filepath.Clean(path)
	for _, root := range systemQuadletRoots {
		if clean == filepath.Clean(root) {
			return true
		}
	}
	return false
}

func skipPermission(path string, err error) bool {
	return errors.Is(err, fs.ErrPermission) && isSystemRoot(path)
}

// The manager sees only the winning (already generated) unit. Look at
// other Quadlet definitions too: a shadowed or newly installed sibling
// would otherwise be invisible before daemon-reload. Follow directory links
// as the generator does, without recursing into another user's UID tree.
func checkExternal(roots []string, owned string, names map[string]bool) error {
	if len(names) == 0 {
		return nil
	}
	ancestors := map[string]bool{}
	var walk func(string, bool) error
	walk = func(dir string, uidRoot bool) error {
		real, err := filepath.EvalSymlinks(dir)
		if err != nil {
			if skipPermission(dir, err) {
				return nil
			}
			return err
		}
		if ancestors[real] {
			return nil
		}
		ancestors[real] = true
		defer delete(ancestors, real)
		entries, err := os.ReadDir(dir)
		if err != nil {
			if skipPermission(dir, err) {
				return nil
			}
			return err
		}
		for _, d := range entries {
			path := filepath.Join(dir, d.Name())
			if path == owned {
				continue
			}
			if uidRoot {
				if uid, err := strconv.Atoi(d.Name()); err == nil && uid != os.Getuid() {
					continue
				}
			}
			info, err := os.Stat(path)
			if errors.Is(err, fs.ErrNotExist) && d.Type()&fs.ModeSymlink != 0 {
				continue
			}
			if err != nil {
				if skipPermission(path, err) {
					continue
				}
				return err
			}
			if info.IsDir() {
				if err := walk(path, false); err != nil {
					return err
				}
				continue
			}
			name := serviceFor(path)
			if name == "" {
				continue
			}
			if names[name] {
				return conflictErr(name, path)
			}
			if !info.Mode().IsRegular() {
				return fmt.Errorf("not a regular Quadlet: %q", path)
			}
			if err := checkExternalNames(path, names); err != nil {
				if skipPermission(path, err) {
					continue
				}
				return err
			}
		}
		return nil
	}
	for _, root := range roots {
		if _, err := os.Stat(root); errors.Is(err, fs.ErrNotExist) {
			continue
		} else if err != nil {
			if skipPermission(root, err) {
				continue
			}
			return err
		}
		if err := walk(root, isSystemRootDir(root)); err != nil {
			return err
		}
	}
	return nil
}

func checkExternalNames(path string, names map[string]bool) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	s := bufio.NewScanner(f)
	for s.Scan() {
		key, value, ok := strings.Cut(s.Text(), "=")
		if !ok {
			continue
		}
		key = strings.TrimSpace(key)
		if !isNameOverrideKey(key) {
			continue
		}
		for _, field := range strings.Fields(value) {
			name := strings.Trim(field, `"'`)
			if key == "ServiceName" {
				name += ".service"
			}
			if names[name] {
				return conflictErr(name, path)
			}
		}
	}
	return s.Err()
}
