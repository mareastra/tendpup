// SPDX-License-Identifier: MPL-2.0
// Package git reads tracked files directly from Git objects, never a working copy.
package git

import (
	"bytes"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"strings"
)

// Repo is the path to quadletward's bare object store.
type Repo string

const success = "refs/quadletward/last-success"

func run(args ...string) ([]byte, error) {
	cmd := exec.Command("git", args...)
	cmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
	// Git diagnostics can contain credentials from the URL or transport.
	return cmd.Output()
}

func (r Repo) git(args ...string) ([]byte, error) {
	return run(append([]string{"--git-dir", string(r)}, args...)...)
}

func (r Repo) Fetch(remote string) (string, error) {
	if _, err := os.Stat(string(r)); errors.Is(err, fs.ErrNotExist) {
		if _, err := run("init", "--bare", string(r)); err != nil {
			return "", fmt.Errorf("git init: %w", err)
		}
	} else if err != nil {
		return "", err
	}
	// Fetch HEAD itself every time: the remote may change its default branch.
	if _, err := r.git("fetch", "--no-tags", "--", remote, "HEAD"); err != nil {
		return "", fmt.Errorf("git fetch default branch: %w", err)
	}
	out, err := r.git("rev-parse", "--verify", "FETCH_HEAD^{commit}")
	if err != nil {
		return "", fmt.Errorf("resolve fetched commit: %w", err)
	}
	return strings.TrimSpace(string(out)), nil
}

func (r Repo) LastSuccess() (string, error) {
	// for-each-ref succeeds with no output when the ref doesn't exist.
	out, err := r.git("for-each-ref", "--format=%(objectname)", success)
	if err != nil {
		return "", fmt.Errorf("read last-successful commit: %w", err)
	}
	return strings.TrimSpace(string(out)), nil
}

func (r Repo) RecordSuccess(commit string) error {
	_, err := r.git("update-ref", success, commit)
	if err != nil {
		return fmt.Errorf("record last-successful commit: %w", err)
	}
	return nil
}

type Entry struct {
	Path string
	Mode string
	ID   string
}

var ErrRoot = errors.New("root is missing or is not a directory")

func (r Repo) Entries(commit, root string) ([]Entry, error) {
	tree := commit
	if root != "." {
		entry, err := r.git("--literal-pathspecs", "ls-tree", "-z", commit, "--", root)
		if err != nil {
			return nil, fmt.Errorf("find root %q at %.12s: %w", root, commit, err)
		}
		header, _, _ := bytes.Cut(entry, []byte{'\t'})
		fields := bytes.Fields(header)
		if len(fields) != 3 || string(fields[0]) != "040000" {
			return nil, fmt.Errorf("%q: %w", root, ErrRoot)
		}
		tree = string(fields[2])
	}
	out, err := r.git("ls-tree", "-rtz", tree)
	if err != nil {
		return nil, fmt.Errorf("cannot read root %q at %.12s: %w", root, commit, err)
	}
	var entries []Entry
	for len(out) > 0 {
		line, rest, ok := bytes.Cut(out, []byte{0})
		header, name, tab := bytes.Cut(line, []byte{'\t'})
		fields := bytes.Fields(header)
		if !ok || !tab || len(fields) != 3 || !fs.ValidPath(string(name)) {
			return nil, errors.New("invalid path in Git tree")
		}
		entries = append(entries, Entry{string(name), string(fields[0]), string(fields[2])})
		out = rest
	}
	return entries, nil
}

func (r Repo) Blob(id string) ([]byte, error) {
	out, err := r.git("cat-file", "blob", id)
	if err != nil {
		return nil, fmt.Errorf("read Git blob: %w", err)
	}
	return out, nil
}
