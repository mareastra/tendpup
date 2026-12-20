// SPDX-License-Identifier: MPL-2.0
package main

import "testing"

func TestCLI(t *testing.T) {
	for _, args := range [][]string{
		nil, {"status"}, {"history"}, {"sync", "--scheduled"}, {"sync", "--dry-run"},
		{"sync", "--config", "alt"}, {"--config", "", "sync"}, {"--config", "a", "--config", "b", "sync"},
		{"--config", "a", "version"},
	} {
		if code := run(args); code != 2 {
			t.Errorf("run(%q) = %d, want usage error", args, code)
		}
	}
	for _, args := range [][]string{{"version"}, {"--help"}, {"--config", "absent", "sync", "--help"}} {
		if code := run(args); code != 0 {
			t.Errorf("run(%q) = %d", args, code)
		}
	}
}
