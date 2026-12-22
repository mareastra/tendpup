// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode"
)

func TestSystemdInspect(t *testing.T) {
	bin := t.TempDir()
	script := filepath.Join(bin, "systemctl")
	write(t, script, "#!/bin/sh\nprintf '%s' \"$SYSTEMCTL_OUT\"\nexit \"$SYSTEMCTL_EXIT\"\n")
	if err := os.Chmod(script, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+":"+os.Getenv("PATH"))

	source := "/home/u/.config/containers/systemd/tendpup/app/web.container"
	for _, tc := range []struct {
		name, output, exit string
		want               status
		wantErr            string
	}{
		{
			name:   "not-found stale active",
			output: "LoadState=not-found\nActiveState=active\nSourcePath=\nFragmentPath=\n",
			exit:   "1",
		},
		{
			name:   "not-found inactive",
			output: "LoadState=not-found\nActiveState=inactive\nSourcePath=\nFragmentPath=\n",
			exit:   "1",
		},
		{
			name:    "not-found with fragment still errors",
			output:  "LoadState=not-found\nActiveState=inactive\nSourcePath=\nFragmentPath=/tmp/web.service\n",
			exit:    "1",
			wantErr: "inspect web.service",
		},
		{
			name:   "loaded generator",
			output: "LoadState=loaded\nActiveState=active\nSourcePath=" + source + "\nFragmentPath=/run/user/1000/systemd/generator/web.service\n",
			exit:   "0",
			want:   status{source: source, active: true},
		},
		{
			name:   "loaded generator activating",
			output: "LoadState=loaded\nActiveState=activating\nSourcePath=" + source + "\nFragmentPath=/run/user/1000/systemd/generator/web.service\n",
			exit:   "0",
			want:   status{source: source, active: true, busy: true},
		},
		{
			name:   "loaded generator reloading",
			output: "LoadState=loaded\nActiveState=reloading\nSourcePath=" + source + "\nFragmentPath=/run/user/1000/systemd/generator/web.service\n",
			exit:   "0",
			want:   status{source: source, active: true, busy: true},
		},
		{
			name:   "loaded generator deactivating",
			output: "LoadState=loaded\nActiveState=deactivating\nSourcePath=" + source + "\nFragmentPath=/run/user/1000/systemd/generator/web.service\n",
			exit:   "0",
			want:   status{source: source, active: true, busy: true},
		},
		{
			name:   "loaded generator failed",
			output: "LoadState=loaded\nActiveState=failed\nSourcePath=" + source + "\nFragmentPath=/run/user/1000/systemd/generator/web.service\n",
			exit:   "0",
			want:   status{source: source, active: false},
		},
		{
			name:   "loaded generator invocation id",
			output: "LoadState=loaded\nActiveState=active\nSourcePath=" + source + "\nFragmentPath=/run/user/1000/systemd/generator/web.service\nInvocationID=abc123\nActiveEnterTimestampMonotonic=999\n",
			exit:   "0",
			want:   status{source: source, active: true, invocation: "abc123"},
		},
		{
			name:   "loaded generator timestamp fallback",
			output: "LoadState=loaded\nActiveState=active\nSourcePath=" + source + "\nFragmentPath=/run/user/1000/systemd/generator/web.service\nInvocationID=\nActiveEnterTimestampMonotonic=456789\n",
			exit:   "0",
			want:   status{source: source, active: true, invocation: "456789"},
		},
		{
			name:   "loaded generator activating invocation",
			output: "LoadState=loaded\nActiveState=activating\nSourcePath=" + source + "\nFragmentPath=/run/user/1000/systemd/generator/web.service\nInvocationID=busyinv\nActiveEnterTimestampMonotonic=111\n",
			exit:   "0",
			want:   status{source: source, active: true, busy: true, invocation: "busyinv"},
		},
		{
			name:    "loaded native conflict",
			output:  "LoadState=loaded\nActiveState=inactive\nSourcePath=/home/u/.config/containers/systemd/web.container\nFragmentPath=/home/u/.config/systemd/user/web.service\n",
			exit:    "0",
			wantErr: "conflicts with existing service",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("SYSTEMCTL_OUT", tc.output)
			t.Setenv("SYSTEMCTL_EXIT", tc.exit)
			got, err := (systemd{}).inspect("web.service")
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("inspect error = %v, want containing %q", err, tc.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if got != tc.want {
				t.Fatalf("inspect = %+v, want %+v", got, tc.want)
			}
		})
	}
}

func TestQuadletRootsXDGConfigHome(t *testing.T) {
	home := "/home/u"
	t.Setenv("XDG_RUNTIME_DIR", "")
	for _, tc := range []struct {
		name, xdg, want string
	}{
		{"absolute", "/custom/config", "/custom/config/containers/systemd"},
		{"unset", "", home + "/.config/containers/systemd"},
		{"relative-fallback", "relative/config", home + "/.config/containers/systemd"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("XDG_CONFIG_HOME", tc.xdg)
			roots := quadletRoots(home)
			if roots[0] != tc.want {
				t.Fatalf("roots[0] = %q, want %q", roots[0], tc.want)
			}
			if len(roots) != 3 || roots[1] != "/etc/containers/systemd/users" || roots[2] != "/usr/share/containers/systemd/users" {
				t.Fatalf("system roots changed: %q", roots)
			}
		})
	}
}

func TestCheckExternalPermissions(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("permission checks are meaningless as root")
	}
	oldRoots := systemQuadletRoots
	t.Cleanup(func() { systemQuadletRoots = oldRoots })
	names := map[string]bool{"web.service": true}
	owned := "/nonexistent/tendpup"

	t.Run("unreadable system root skipped", func(t *testing.T) {
		root := t.TempDir()
		systemQuadletRoots = []string{root}
		if err := os.Chmod(root, 0o000); err != nil {
			t.Fatal(err)
		}
		defer os.Chmod(root, 0o755)
		if err := checkExternal([]string{root}, owned, names); err != nil {
			t.Fatalf("unreadable system root: %v", err)
		}
	})

	t.Run("unreadable system subdir skipped", func(t *testing.T) {
		root := t.TempDir()
		systemQuadletRoots = []string{root}
		locked := filepath.Join(root, "locked")
		if err := os.Mkdir(locked, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(locked, 0o000); err != nil {
			t.Fatal(err)
		}
		defer os.Chmod(locked, 0o755)
		if err := checkExternal([]string{root}, owned, names); err != nil {
			t.Fatalf("unreadable system subdir: %v", err)
		}
	})

	t.Run("unreadable user root errors", func(t *testing.T) {
		root := t.TempDir()
		systemQuadletRoots = []string{"/etc/containers/systemd/users", "/usr/share/containers/systemd/users"}
		if err := os.Chmod(root, 0o000); err != nil {
			t.Fatal(err)
		}
		defer os.Chmod(root, 0o755)
		err := checkExternal([]string{root}, owned, names)
		if !errors.Is(err, os.ErrPermission) {
			t.Fatalf("unreadable user root error = %v, want permission error", err)
		}
	})
}

func TestActionSanitizesStderr(t *testing.T) {
	bin := t.TempDir()
	script := filepath.Join(bin, "systemctl")
	write(t, script, "#!/bin/sh\nprintf '%s' \"$SYSTEMCTL_ERR\" >&2\nexit \"${SYSTEMCTL_EXIT:-0}\"\n")
	if err := os.Chmod(script, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+":"+os.Getenv("PATH"))
	t.Setenv("SYSTEMCTL_EXIT", "1")
	t.Setenv("SYSTEMCTL_ERR", "\x1b[31mboom\x1b[0m\nline\t\x01end")

	err := (systemd{}).action("start", "web.service")
	if err == nil {
		t.Fatal("action succeeded, want error")
	}
	msg := err.Error()
	if !strings.Contains(msg, "systemctl --user start web.service") {
		t.Fatalf("missing verb/unit context: %q", msg)
	}
	if !strings.Contains(msg, "boom line end") {
		t.Fatalf("sanitized stderr missing: %q", msg)
	}
	if strings.ContainsRune(msg, 0x1b) || strings.ContainsRune(msg, '\n') || strings.IndexFunc(msg, unicode.IsControl) >= 0 {
		t.Fatalf("error contains raw control characters: %q", msg)
	}
}

func TestSystemdTimeout(t *testing.T) {
	bin := t.TempDir()
	for _, name := range []string{"systemctl", "systemd-analyze"} {
		path := filepath.Join(bin, name)
		write(t, path, "#!/bin/sh\nexec sleep 5\n")
		if err := os.Chmod(path, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", bin+":"+os.Getenv("PATH"))

	oldQuery, oldReload, oldStop, oldStart, oldRestart := queryTimeout, daemonReloadTimeout, stopTimeout, startTimeout, restartTimeout
	t.Cleanup(func() {
		queryTimeout, daemonReloadTimeout, stopTimeout, startTimeout, restartTimeout = oldQuery, oldReload, oldStop, oldStart, oldRestart
	})
	queryTimeout = 100 * time.Millisecond
	daemonReloadTimeout = 100 * time.Millisecond
	stopTimeout = 100 * time.Millisecond
	startTimeout = 100 * time.Millisecond
	restartTimeout = 100 * time.Millisecond

	checks := []struct {
		name string
		fn   func() error
	}{
		{"inspect", func() error { _, err := (systemd{}).inspect("web.service"); return err }},
		{"checkNative", func() error { return (systemd{}).checkNative(map[string]bool{"web.service": true}) }},
		{"action start", func() error { return (systemd{}).action("start", "web.service") }},
		{"action restart", func() error { return (systemd{}).action("restart", "web.service") }},
		{"action stop", func() error { return (systemd{}).action("stop", "web.service") }},
		{"action daemon-reload", func() error { return (systemd{}).action("daemon-reload") }},
	}
	for _, tc := range checks {
		t.Run(tc.name, func(t *testing.T) {
			start := time.Now()
			err := tc.fn()
			if err == nil || !strings.Contains(err.Error(), "timeout") || !strings.Contains(err.Error(), "100ms") || !errors.Is(err, context.DeadlineExceeded) {
				t.Fatalf("%s error = %v, want timeout after 100ms", tc.name, err)
			}
			if elapsed := time.Since(start); elapsed > 2*time.Second {
				t.Fatalf("%s timeout took %s", tc.name, elapsed)
			}
		})
	}
}

func TestActionTimeoutPerVerb(t *testing.T) {
	if queryTimeout != 15*time.Second || daemonReloadTimeout != 30*time.Second || stopTimeout != 100*time.Second || startTimeout != 30*time.Second || restartTimeout != 30*time.Second {
		t.Fatalf("unexpected default timeouts: query=%s daemon-reload=%s stop=%s start=%s restart=%s", queryTimeout, daemonReloadTimeout, stopTimeout, startTimeout, restartTimeout)
	}
	for name, d := range map[string]time.Duration{
		"query": queryTimeout, "daemon-reload": daemonReloadTimeout, "stop": stopTimeout, "start": startTimeout, "restart": restartTimeout,
	} {
		if d <= 0 || d > 300*time.Second {
			t.Fatalf("%s timeout = %s, want (0, 300s]", name, d)
		}
	}
	for verb, want := range map[string]time.Duration{
		"start": startTimeout, "restart": restartTimeout, "stop": stopTimeout, "daemon-reload": daemonReloadTimeout,
	} {
		if got := actionTimeout(verb); got != want {
			t.Fatalf("actionTimeout(%q) = %s, want %s", verb, got, want)
		}
	}
	if actionTimeout("unknown") != queryTimeout {
		t.Fatalf("unknown verb timeout = %s, want queryTimeout %s", actionTimeout("unknown"), queryTimeout)
	}

	bin := t.TempDir()
	script := filepath.Join(bin, "systemctl")
	write(t, script, "#!/bin/sh\nexec sleep 2\n")
	if err := os.Chmod(script, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+":"+os.Getenv("PATH"))

	oldQuery, oldReload, oldStop, oldStart, oldRestart := queryTimeout, daemonReloadTimeout, stopTimeout, startTimeout, restartTimeout
	t.Cleanup(func() {
		queryTimeout, daemonReloadTimeout, stopTimeout, startTimeout, restartTimeout = oldQuery, oldReload, oldStop, oldStart, oldRestart
	})
	queryTimeout = 100 * time.Millisecond
	daemonReloadTimeout = 5 * time.Second
	stopTimeout = 5 * time.Second
	startTimeout = 5 * time.Second
	restartTimeout = 5 * time.Second

	start := time.Now()
	if err := (systemd{}).action("restart", "web.service"); err != nil {
		t.Fatalf("action restart: %v", err)
	}
	if elapsed := time.Since(start); elapsed < 2*time.Second {
		t.Fatalf("action restart returned after %s, want >= 2s", elapsed)
	}

	start = time.Now()
	_, err := (systemd{}).inspect("web.service")
	if err == nil || !strings.Contains(err.Error(), "timeout") || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("inspect error = %v, want timeout", err)
	}
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("inspect timeout took %s", elapsed)
	}
}

func TestActionNoBlockArgv(t *testing.T) {
	bin := t.TempDir()
	script := filepath.Join(bin, "systemctl")
	write(t, script, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$SYSTEMCTL_ARGV\"\n")
	if err := os.Chmod(script, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+":"+os.Getenv("PATH"))
	argvFile := filepath.Join(t.TempDir(), "argv")
	t.Setenv("SYSTEMCTL_ARGV", argvFile)

	for _, tc := range []struct {
		name, verb string
		units      []string
		want       []string
	}{
		{"start", "start", []string{"web.service"}, []string{"--user", "--no-block", "start", "--", "web.service"}},
		{"restart", "restart", []string{"a.service", "b.service"}, []string{"--user", "--no-block", "restart", "--", "a.service", "b.service"}},
		{"stop", "stop", []string{"web.service"}, []string{"--user", "stop", "--", "web.service"}},
		{"daemon-reload", "daemon-reload", nil, []string{"--user", "daemon-reload", "--"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := (systemd{}).action(tc.verb, tc.units...); err != nil {
				t.Fatal(err)
			}
			data, err := os.ReadFile(argvFile)
			if err != nil {
				t.Fatal(err)
			}
			got := strings.Split(strings.TrimSuffix(string(data), "\n"), "\n")
			if !slices.Equal(got, tc.want) {
				t.Fatalf("argv = %q, want %q", got, tc.want)
			}
		})
	}
}
