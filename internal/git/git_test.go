// SPDX-License-Identifier: MPL-2.0
package git

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func must(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@t", "GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@t")
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v: %s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

func TestFetchRemoteHEAD(t *testing.T) {
	src := t.TempDir()
	must(t, src, "init", "-b", "first")
	must(t, src, "commit", "--allow-empty", "-m", "first")
	r := Repo(filepath.Join(t.TempDir(), "cache"))
	first, err := r.Fetch(src)
	if err != nil {
		t.Fatal(err)
	}
	if err := r.RecordSuccess(first); err != nil {
		t.Fatal(err)
	}
	must(t, src, "checkout", "--orphan", "other")
	must(t, src, "commit", "--allow-empty", "-m", "other")
	other, err := r.Fetch(src)
	if err != nil || other == first || other != must(t, src, "rev-parse", "HEAD") {
		t.Fatalf("fetch after default-branch switch: %s %v", other, err)
	}
	if last, err := r.LastSuccess(); err != nil || last != first {
		t.Fatalf("fetch advanced deployment baseline: %s %v", last, err)
	}
}
