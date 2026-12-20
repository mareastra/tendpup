// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"bufio"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
)

type status struct {
	source string
	active bool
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
	out, err := exec.Command("systemd-analyze", "--user", "unit-paths").Output()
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
	out, err := exec.Command("systemctl", "--user", "show", "--property=LoadState,ActiveState,SourcePath,FragmentPath", "--", unit).Output()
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
	source := props["SourcePath"]
	if isGeneratorDir(filepath.Dir(props["FragmentPath"])) {
		if source != "" {
			return status{source, props["ActiveState"] == "active"}, nil
		}
	}
	return status{}, fmt.Errorf("%s conflicts with existing service %q", unit, props["FragmentPath"])
}

func (systemd) action(verb string, units ...string) error {
	args := append([]string{"--user", verb, "--"}, units...)
	if err := exec.Command("systemctl", args...).Run(); err != nil {
		return fmt.Errorf("systemctl --user %s %s: %w", verb, strings.Join(units, " "), err)
	}
	return nil
}

func quadletRoots(home string) []string {
	roots := []string{filepath.Join(home, ".config/containers/systemd")}
	if runtime := os.Getenv("XDG_RUNTIME_DIR"); runtime != "" {
		roots = append(roots, filepath.Join(runtime, "containers/systemd"))
	}
	return append(roots, "/etc/containers/systemd/users", "/usr/share/containers/systemd/users")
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
			return err
		}
		if ancestors[real] {
			return nil
		}
		ancestors[real] = true
		defer delete(ancestors, real)
		entries, err := os.ReadDir(dir)
		if err != nil {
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
				return err
			}
		}
		return nil
	}
	for _, root := range roots {
		if _, err := os.Stat(root); errors.Is(err, fs.ErrNotExist) {
			continue
		} else if err != nil {
			return err
		}
		if err := walk(root, root == "/etc/containers/systemd/users" || root == "/usr/share/containers/systemd/users"); err != nil {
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
