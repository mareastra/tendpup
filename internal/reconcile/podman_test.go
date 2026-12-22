// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode"
)

func TestPodmanStartPullArgv(t *testing.T) {
	if pullTimeout != 15*time.Minute {
		t.Fatalf("default pullTimeout = %s, want 15m", pullTimeout)
	}
	bin := t.TempDir()
	script := filepath.Join(bin, "systemd-run")
	write(t, script, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$SYSTEMD_RUN_ARGV\"\nif [ -n \"$SYSTEMD_RUN_ERR\" ]; then printf '%s' \"$SYSTEMD_RUN_ERR\" >&2; exit 1; fi\n")
	if err := os.Chmod(script, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+":"+os.Getenv("PATH"))
	argvFile := filepath.Join(t.TempDir(), "argv")
	t.Setenv("SYSTEMD_RUN_ARGV", argvFile)

	unit := "tendpup-pull-0123456789abcdef0123456789abcdef.service"
	marker := filepath.Join(t.TempDir(), "pulls", strings.Repeat("a", 40), "key.ready")
	for _, image := range []string{
		"registry.example/app@sha256:" + strings.Repeat("a", 64),
		"--evil",
	} {
		if err := podmanStartPull(image, unit, marker); err != nil {
			t.Fatalf("start pull %q: %v", image, err)
		}
		data, err := os.ReadFile(argvFile)
		if err != nil {
			t.Fatal(err)
		}
		got := strings.Split(strings.TrimSuffix(string(data), "\n"), "\n")
		want := []string{
			"--user", "--unit=" + unit, "--property=RuntimeMaxSec=900s", "--",
			"/bin/sh", "-c", `podman pull -- "$1" && touch -- "$2"`,
			"tendpup-pull", image, marker,
		}
		if !slices.Equal(got, want) {
			t.Fatalf("systemd-run argv = %q, want %q", got, want)
		}
		if strings.Contains(got[6], image) {
			t.Fatalf("image %q interpolated into script %q", image, got[6])
		}
		for _, forbidden := range []string{"--collect", "--no-block", "--wait"} {
			if slices.Contains(got, forbidden) {
				t.Fatalf("systemd-run argv contains %s: %q", forbidden, got)
			}
		}
		for _, arg := range got {
			if strings.Contains(arg, "TimeoutStartSec") {
				t.Fatalf("systemd-run argv contains TimeoutStartSec: %q", got)
			}
		}
	}
	if info, err := os.Stat(filepath.Dir(marker)); err != nil {
		t.Fatalf("marker directory not created: %v", err)
	} else if info.Mode().Perm() != 0o700 {
		t.Fatalf("marker directory mode = %o, want 700", info.Mode().Perm())
	}

	t.Setenv("SYSTEMD_RUN_ERR", "\x1b[31mboom\x1b[0m\nline\t\x01end")
	err := podmanStartPull("localhost/test:tag", unit, marker)
	if err == nil {
		t.Fatal("failed systemd-run succeeded")
	}
	msg := err.Error()
	if !strings.Contains(msg, unit) || !strings.Contains(msg, "boom line end") {
		t.Fatalf("start pull error = %q", msg)
	}
	if strings.ContainsRune(msg, 0x1b) || strings.ContainsRune(msg, '\n') || strings.IndexFunc(msg, unicode.IsControl) >= 0 {
		t.Fatalf("start pull error contains raw control characters: %q", msg)
	}
}

func TestPodmanPullState(t *testing.T) {
	bin := t.TempDir()
	script := filepath.Join(bin, "systemctl")
	write(t, script, "#!/bin/sh\nprintf '%s' \"$SYSTEMCTL_OUT\"\nexit \"$SYSTEMCTL_EXIT\"\n")
	if err := os.Chmod(script, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+":"+os.Getenv("PATH"))

	unit := "tendpup-pull-abc.service"
	for _, tc := range []struct {
		name, output, exit string
		want               pullObservation
		wantErr            string
	}{
		{
			name:   "not-found nonzero",
			output: "LoadState=not-found\nActiveState=inactive\nResult=\nExecMainStatus=0\n",
			exit:   "1",
			want:   pullObservation{state: pullMissing},
		},
		{
			name:   "active",
			output: "LoadState=loaded\nActiveState=active\nResult=success\nExecMainStatus=0\n",
			exit:   "0",
			want:   pullObservation{state: pullRunning},
		},
		{
			name:   "activating",
			output: "LoadState=loaded\nActiveState=activating\nResult=success\nExecMainStatus=0\n",
			exit:   "0",
			want:   pullObservation{state: pullRunning},
		},
		{
			name:   "reloading",
			output: "LoadState=loaded\nActiveState=reloading\nResult=success\nExecMainStatus=0\n",
			exit:   "0",
			want:   pullObservation{state: pullRunning},
		},
		{
			name:   "deactivating",
			output: "LoadState=loaded\nActiveState=deactivating\nResult=success\nExecMainStatus=0\n",
			exit:   "0",
			want:   pullObservation{state: pullRunning},
		},
		{
			name:   "inactive success",
			output: "LoadState=loaded\nActiveState=inactive\nResult=success\nExecMainStatus=0\n",
			exit:   "0",
			want:   pullObservation{state: pullSucceeded},
		},
		{
			name:   "failed",
			output: "LoadState=loaded\nActiveState=failed\nResult=exit-code\nExecMainStatus=125\n",
			exit:   "0",
			want:   pullObservation{state: pullFailed, detail: "Result=exit-code ExecMainStatus=125"},
		},
		{
			name:   "inactive non-success",
			output: "LoadState=loaded\nActiveState=inactive\nResult=exit-code\nExecMainStatus=1\n",
			exit:   "0",
			want:   pullObservation{state: pullFailed, detail: "Result=exit-code ExecMainStatus=1"},
		},
		{
			name:    "show failure",
			output:  "",
			exit:    "1",
			wantErr: "pull state " + unit,
		},
		{
			name:    "unexpected active state",
			output:  "LoadState=loaded\nActiveState=weird\nResult=success\nExecMainStatus=0\n",
			exit:    "0",
			wantErr: "unexpected pull state",
		},
		{
			name:    "unexpected load state",
			output:  "LoadState=masked\nActiveState=inactive\nResult=success\nExecMainStatus=0\n",
			exit:    "0",
			wantErr: "unexpected pull state",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("SYSTEMCTL_OUT", tc.output)
			t.Setenv("SYSTEMCTL_EXIT", tc.exit)
			got, err := podmanPullState(unit)
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("pull state error = %v, want containing %q", err, tc.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if got != tc.want {
				t.Fatalf("pull state = %+v, want %+v", got, tc.want)
			}
		})
	}
}
