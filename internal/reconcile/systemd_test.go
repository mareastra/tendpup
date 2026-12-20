// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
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
