// SPDX-License-Identifier: MPL-2.0
package config

import (
	"os"
	"path/filepath"
	"testing"
)

func TestConfig(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	path := filepath.Join(home, ".config/quadletward/config.json")
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		json string
		ok   bool
	}{
		{`{"repo":"git@host:repo","root":"."}`, true},
		{`{"repo":"git@host:repo","root":"apps/bundles"}`, true},
		{`{"repo":"git@host:repo","root":"../other"}`, false},
		{`{"repo":"git@host:repo","root":"/bundles"}`, false},
		{`{"repo":"git@host:repo","root":"bundles","branch":"main"}`, false},
		{`{"repo":"git@host:repo"}`, false},
		{`{"source":{"url":"legacy"}}`, false},
		{`{"repo":"git@host:repo","root":"."} {}`, false},
	} {
		if err := os.WriteFile(path, []byte(tc.json), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := Load(""); (err == nil) != tc.ok {
			t.Errorf("Load(%s): %v", tc.json, err)
		}
	}
}
