// SPDX-License-Identifier: MPL-2.0
package git

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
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

func TestObjectExists(t *testing.T) {
	src := t.TempDir()
	must(t, src, "init", "-b", "main")
	must(t, src, "commit", "--allow-empty", "-m", "first")
	r := Repo(filepath.Join(t.TempDir(), "cache"))
	commit, err := r.Fetch(src)
	if err != nil {
		t.Fatal(err)
	}
	if ok, err := r.ObjectExists(commit, "commit"); err != nil || !ok {
		t.Fatalf("existing commit: %v %v", ok, err)
	}
	if ok, err := r.ObjectExists(strings.Repeat("0", 40), "commit"); err != nil || ok {
		t.Fatalf("missing commit: %v %v", ok, err)
	}
	if ok, err := r.ObjectExists("not-a-hash", "commit"); err != nil || ok {
		t.Fatalf("malformed commit: %v %v", ok, err)
	}
	if _, err := (Repo(filepath.Join(t.TempDir(), "missing"))).ObjectExists(strings.Repeat("0", 40), "commit"); err == nil {
		t.Fatal("unrelated Git error was swallowed")
	}
	if _, err := (Repo(filepath.Join(t.TempDir(), "missing"))).ObjectExists("not-a-hash", "commit"); err == nil {
		t.Fatal("malformed ID hid missing repo")
	}
}

func TestTimeouts(t *testing.T) {
	bin := t.TempDir()
	script := filepath.Join(bin, "git")
	if err := os.WriteFile(script, []byte("#!/bin/sh\nexec sleep 5\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+":"+os.Getenv("PATH"))
	oldFetch, oldLocal := fetchTimeout, localTimeout
	fetchTimeout, localTimeout = 100*time.Millisecond, 100*time.Millisecond
	t.Cleanup(func() {
		fetchTimeout, localTimeout = oldFetch, oldLocal
	})

	start := time.Now()
	if _, err := run("status"); err == nil || !strings.Contains(err.Error(), "timeout") || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("local op error = %v, want timeout", err)
	}
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("local op timeout took %s", elapsed)
	}

	start = time.Now()
	fetchErr := func() error {
		_, err := (Repo(t.TempDir())).Fetch("https://user:secret-token@example.invalid/repo")
		return err
	}()
	if fetchErr == nil || !strings.Contains(fetchErr.Error(), "timeout") || !errors.Is(fetchErr, context.DeadlineExceeded) {
		t.Fatalf("fetch error = %v, want timeout", fetchErr)
	}
	if strings.Contains(fetchErr.Error(), "secret-token") {
		t.Fatalf("fetch timeout error leaked credentials: %v", fetchErr)
	}
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("fetch timeout took %s", elapsed)
	}
}
