// SPDX-License-Identifier: MPL-2.0
// Package git reads tracked files directly from Git objects, never a working copy.
package git

import (
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"strings"
	"time"
)

// Repo is the path to tendpup's bare object store.
type Repo string

const success = "refs/tendpup/last-success"

// Git tree entry modes.
const (
	ModeDir  = "040000"
	ModeFile = "100644"
	ModeExec = "100755"
)

var (
	fetchTimeout = 60 * time.Second
	localTimeout = 15 * time.Second
)

// subcommand returns the Git subcommand from args, skipping options and the
// value of --git-dir, so diagnostics never echo remotes or other arguments.
func subcommand(args []string) string {
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--git-dir" {
			i++
			continue
		}
		if strings.HasPrefix(a, "-") {
			continue
		}
		return a
	}
	return ""
}

func runTimeout(timeout time.Duration, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, "git", args...)
	cmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
	// Git diagnostics can contain credentials from the URL or transport.
	out, err := cmd.Output()
	if err != nil && errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return nil, fmt.Errorf("git %s timeout after %s: %w", subcommand(args), timeout, context.DeadlineExceeded)
	}
	return out, err
}

func run(args ...string) ([]byte, error) {
	return runTimeout(localTimeout, args...)
}

func (r Repo) git(args ...string) ([]byte, error) {
	return run(append([]string{"--git-dir", string(r)}, args...)...)
}

func (r Repo) gitTimeout(timeout time.Duration, args ...string) ([]byte, error) {
	return runTimeout(timeout, append([]string{"--git-dir", string(r)}, args...)...)
}

func exitedWith(err error, code int) bool {
	var exit *exec.ExitError
	return errors.As(err, &exit) && exit.ExitCode() == code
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
	if _, err := r.gitTimeout(fetchTimeout, "fetch", "--no-tags", "--", remote, "HEAD"); err != nil {
		return "", fmt.Errorf("git fetch default branch: %w", err)
	}
	out, err := r.git("rev-parse", "--verify", "FETCH_HEAD^{commit}")
	if err != nil {
		return "", fmt.Errorf("resolve fetched commit: %w", err)
	}
	return strings.TrimSpace(string(out)), nil
}

func (r Repo) LastSuccess() (string, error) {
	if _, err := os.Stat(string(r)); errors.Is(err, fs.ErrNotExist) {
		return "", nil
	} else if err != nil {
		return "", err
	}
	// rev-parse reports the recorded object ID even for a dangling ref (unlike
	// for-each-ref, which ignores broken refs), so callers can repair it. A
	// missing ref exits 1.
	out, err := r.git("rev-parse", "--verify", "--quiet", success)
	if err != nil {
		if exitedWith(err, 1) {
			return "", nil
		}
		return "", fmt.Errorf("read last-successful commit: %w", err)
	}
	return strings.TrimSpace(string(out)), nil
}

func (r Repo) ClearSuccess() error {
	if _, err := r.git("update-ref", "-d", success); err != nil {
		return fmt.Errorf("clear last-successful commit: %w", err)
	}
	return nil
}

func (r Repo) RecordSuccess(commit string) error {
	_, err := r.git("update-ref", success, commit)
	if err != nil {
		return fmt.Errorf("record last-successful commit: %w", err)
	}
	return nil
}

// ValidObjectID reports whether id is a 40- or 64-character hex object ID.
func ValidObjectID(id string) bool {
	if len(id) != 40 && len(id) != 64 {
		return false
	}
	_, err := hex.DecodeString(id)
	return err == nil
}

// ObjectExists reports whether id resolves to an object of kind. A missing or
// invalid object is not an error; other Git failures are returned.
func (r Repo) ObjectExists(id, kind string) (bool, error) {
	if id == "" {
		return false, nil
	}
	if !ValidObjectID(id) {
		// Still fail on an unusable repository rather than hiding it as a
		// malformed recorded ID.
		if _, err := r.git("rev-parse", "--git-dir"); err != nil {
			return false, fmt.Errorf("check %s %.12s: %w", kind, id, err)
		}
		return false, nil
	}
	out, err := r.git("rev-parse", "--verify", "--quiet", "--end-of-options", id+"^{"+kind+"}")
	if err != nil {
		if exitedWith(err, 1) {
			return false, nil
		}
		return false, fmt.Errorf("check %s %.12s: %w", kind, id, err)
	}
	return strings.TrimSpace(string(out)) != "", nil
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
		if len(fields) != 3 || string(fields[0]) != ModeDir {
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
