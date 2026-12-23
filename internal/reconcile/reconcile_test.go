// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"errors"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"tendpup/internal/config"
	"tendpup/internal/git"
)

type testManager struct {
	root    string
	units   map[string]status
	actions []string
	fail    string
	seq     int
}

func (m *testManager) checkNative(map[string]bool) error   { return nil }
func (m *testManager) inspect(unit string) (status, error) { return m.units[unit], nil }

func (m *testManager) action(verb string, units ...string) error {
	line := strings.Join(append([]string{verb}, units...), " ")
	m.actions = append(m.actions, line)
	if line == m.fail {
		return errors.New("injected systemd failure")
	}
	if verb == "daemon-reload" {
		next := map[string]status{}
		err := filepath.WalkDir(m.root, func(path string, d fs.DirEntry, err error) error {
			if err == nil && !d.IsDir() && filepath.Ext(path) == ".container" {
				unit := serviceFor(path)
				next[unit] = status{source: path, active: m.units[unit].active, busy: m.units[unit].busy, invocation: m.units[unit].invocation}
			}
			return err
		})
		m.units = next
		return err
	}
	for _, unit := range units {
		st := m.units[unit]
		if verb == "stop" {
			st.active = false
			st.busy = false
		} else {
			m.seq++
			st.active = true
			st.busy = false
			st.invocation = "inv-" + strconv.Itoa(m.seq)
		}
		m.units[unit] = st
	}
	return nil
}

type sandbox struct {
	t *testing.T
	e engine
	m *testManager
	c config.Config
}

func setup(t *testing.T) *sandbox {
	t.Helper()
	root := t.TempDir()
	search := filepath.Join(root, "units")
	m := &testManager{root: filepath.Join(search, "tendpup"), units: map[string]status{}}
	s := &sandbox{t, engine{filepath.Join(root, "state"), m.root, []string{search}, m, io.Discard}, m, config.Config{Repo: t.TempDir(), Root: "bundles"}}
	s.git("init", "-b", "main")
	return s
}

func (s *sandbox) git(args ...string) {
	s.t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = s.c.Repo
	cmd.Env = append(os.Environ(), "GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@t", "GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@t")
	if out, err := cmd.CombinedOutput(); err != nil {
		s.t.Fatalf("git %v: %v: %s", args, err, out)
	}
}

func (s *sandbox) commit() {
	s.t.Helper()
	s.git("add", "-A")
	s.git("commit", "-m", "deploy")
}

func write(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func (s *sandbox) sync(want ...string) {
	s.t.Helper()
	s.m.actions = nil
	if err := s.e.sync(s.c); err != nil {
		s.t.Fatal(err)
	}
	if !slices.Equal(s.m.actions, want) {
		s.t.Fatalf("systemd actions %q, want %q", s.m.actions, want)
	}
}

func (s *sandbox) rejected(containing string) {
	s.t.Helper()
	s.m.actions = nil
	if err := s.e.sync(s.c); err == nil || !strings.Contains(err.Error(), containing) {
		s.t.Fatalf("expected sync failure containing %q, got %v", containing, err)
	}
	if len(s.m.actions) != 0 {
		s.t.Fatalf("changed services during preflight: %q", s.m.actions)
	}
}

func TestGroupRetryDriftAndPrune(t *testing.T) {
	s := setup(t)
	root := filepath.Join(s.c.Repo, "bundles")
	for _, path := range []string{"stack/a.container", "stack/b.container", "other/c.container"} {
		write(t, filepath.Join(root, path), "[Container]\nImage=localhost/test\n")
	}
	write(t, filepath.Join(root, "stack/etc/conf"), "A")
	write(t, filepath.Join(root, "README.md"), "keep this root")
	s.commit()
	s.sync("daemon-reload", "start a.service", "start b.service", "start c.service")
	s.sync()

	// Failure after installation leaves the old commit intact. A retry must
	// restart both active peers even though all their files now match Git.
	r := git.Repo(filepath.Join(s.e.state, "repo.git"))
	before, err := r.LastSuccess()
	if err != nil {
		t.Fatal(err)
	}
	write(t, filepath.Join(root, "stack/etc/conf"), "B")
	s.commit()
	s.m.fail = "restart b.service"
	if err := s.e.sync(s.c); err == nil {
		t.Fatal("failed restart reported success")
	}
	if after, err := r.LastSuccess(); err != nil || after != before {
		t.Fatalf("failure advanced marker: %s %v", after, err)
	}
	s.m.fail = ""
	s.sync("daemon-reload", "restart a.service", "restart b.service")
	s.sync()

	dest := filepath.Join(s.e.owned, "stack/etc/conf")
	write(t, dest, "X")
	s.sync("daemon-reload", "restart a.service", "restart b.service")
	if b, err := os.ReadFile(dest); err != nil || string(b) != "B" {
		t.Fatalf("drift not restored: %q %v", b, err)
	}
	st := s.m.units["c.service"]
	st.active = false
	s.m.units["c.service"] = st
	s.sync("start c.service")

	outside := filepath.Join(s.e.search[0], "infra/front.network")
	write(t, outside, "[Network]")
	for _, group := range []string{"stack", "other"} {
		if err := os.RemoveAll(filepath.Join(root, group)); err != nil {
			t.Fatal(err)
		}
	}
	s.commit()
	s.sync("stop a.service", "stop b.service", "stop c.service", "daemon-reload")
	if entries, err := os.ReadDir(s.e.owned); err != nil || len(entries) != 0 {
		t.Fatalf("empty root was not mirrored: %v %v", entries, err)
	}
	if b, err := os.ReadFile(outside); err != nil || string(b) != "[Network]" {
		t.Fatalf("pruned sibling: %q %v", b, err)
	}
}

func TestInvalidLayoutDoesNotMutate(t *testing.T) {
	s := setup(t)
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "app/web.container"), "original")
	s.commit()
	s.sync("daemon-reload", "start web.service")
	write(t, filepath.Join(root, "app/web.container"), "replacement")
	for _, tc := range []struct{ path, content, reason string }{
		{"app/nested/bad.network", "", "bad.network"},
		{"bad.volume", "", "bad.volume"},
		{"app/nested/bad.container", "", "nested/bad.container"},
		{"typo/thing.contaner", "", "no direct .container"},
		{"duplicate/web.container", "", "collision"},
		{"app/alias.container", "[Install]\nAlias=outside.service", "overrides"},
	} {
		write(t, filepath.Join(root, tc.path), tc.content)
		s.commit()
		s.rejected(tc.reason)
		if err := os.Remove(filepath.Join(root, tc.path)); err != nil {
			t.Fatal(err)
		}
	}
	s.c.Root = "missing"
	s.rejected("missing")
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "app/web.container")); err != nil || string(b) != "original" {
		t.Fatalf("validation replaced installed files: %q %v", b, err)
	}
}

func TestInstalledDirectoryLinkDoesNotTouchExternalData(t *testing.T) {
	s := setup(t)
	write(t, filepath.Join(s.c.Repo, "bundles/app/web.container"), "[Container]")
	write(t, filepath.Join(s.c.Repo, "bundles/app/config/value"), "from Git")
	s.commit()
	outside := t.TempDir()
	write(t, filepath.Join(outside, "value"), "private")
	app := filepath.Join(s.e.owned, "app")
	if err := os.MkdirAll(app, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(app, "config")); err != nil {
		t.Fatal(err)
	}
	s.sync("daemon-reload", "start web.service")
	for path, want := range map[string]string{filepath.Join(outside, "value"): "private", filepath.Join(app, "config/value"): "from Git"} {
		if b, err := os.ReadFile(path); err != nil || string(b) != want {
			t.Fatalf("%s = %q, %v", path, b, err)
		}
	}
}

func TestUnloadedNativeServiceCollision(t *testing.T) {
	s := setup(t)
	write(t, filepath.Join(s.c.Repo, "bundles/app/web.container"), "[Container]")
	s.commit()
	bin, native := t.TempDir(), t.TempDir()
	write(t, filepath.Join(native, "web.service"), "[Service]")
	analyze := filepath.Join(bin, "systemd-analyze")
	write(t, analyze, "#!/bin/sh\nprintf '%s\\n' \"$NATIVE\"\n")
	if err := os.Chmod(analyze, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("NATIVE", native)
	t.Setenv("PATH", bin+":"+os.Getenv("PATH"))
	s.e.manager = systemd{}
	s.rejected("web.service conflicts")
	if _, err := os.Stat(s.e.owned); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("native conflict did not leave deployment untouched: %v", err)
	}
}

func TestCollisionsAndLock(t *testing.T) {
	s := setup(t)
	write(t, filepath.Join(s.c.Repo, "bundles/app/web.container"), "[Container]")
	s.commit()
	foreign := filepath.Join(s.e.search[0], "legacy/web.container")
	write(t, foreign, "[Container]")
	s.rejected("conflicts")
	if err := os.Remove(foreign); err != nil {
		t.Fatal(err)
	}
	s.m.units["web.service"] = status{source: "/elsewhere/web.container", active: true}
	s.rejected("conflicts")
	f, err := lock(s.e.state)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	s.rejected("sync already running")
	if _, err := os.Stat(s.e.owned); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("rejected sync created destination: %v", err)
	}
}

func TestPerGroupFailureRetriesOnlyFailedGroup(t *testing.T) {
	s := setup(t)
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/test\n")
	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/test\n")
	write(t, filepath.Join(root, "alpha/data"), "1")
	write(t, filepath.Join(root, "beta/data"), "1")
	s.commit()
	s.sync("daemon-reload", "start a.service", "start b.service")
	write(t, filepath.Join(root, "alpha/data"), "2")
	write(t, filepath.Join(root, "beta/data"), "2")
	s.commit()
	s.m.fail = "restart b.service"
	s.m.actions = nil
	if err := s.e.sync(s.c); err == nil {
		t.Fatal("failed restart reported success")
	}
	s.m.fail = ""
	s.sync("daemon-reload", "restart b.service")
	s.sync()
}

func TestDriftRestartFailureRetried(t *testing.T) {
	s := setup(t)
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/test\n")
	write(t, filepath.Join(root, "alpha/data"), "1")
	s.commit()
	s.sync("daemon-reload", "start a.service")
	s.sync()
	write(t, filepath.Join(s.e.owned, "alpha/data"), "drift")
	s.m.fail = "restart a.service"
	s.m.actions = nil
	if err := s.e.sync(s.c); err == nil {
		t.Fatal("failed drift restart reported success")
	}
	s.m.fail = ""
	s.sync("daemon-reload", "restart a.service")
	s.sync()
}

func TestUnreachableLastSuccessSelfHeals(t *testing.T) {
	s := setup(t)
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/test\n")
	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/test\n")
	write(t, filepath.Join(root, "alpha/data"), "1")
	write(t, filepath.Join(root, "beta/data"), "1")
	s.commit()
	s.sync("daemon-reload", "start a.service", "start b.service")
	s.sync()
	write(t, filepath.Join(root, "alpha/data"), "2")
	s.commit()
	ref := filepath.Join(s.e.state, "repo.git", "refs", "tendpup", "last-success")
	if err := os.MkdirAll(filepath.Dir(ref), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(ref, []byte(strings.Repeat("0", 40)+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	var log strings.Builder
	s.e.log = &log
	s.sync("daemon-reload", "restart a.service", "restart b.service")
	s.sync()
	if !strings.Contains(log.String(), "unreachable") {
		t.Fatalf("missing unreachable warning: %q", log.String())
	}
	head, err := exec.Command("git", "-C", s.c.Repo, "rev-parse", "HEAD").Output()
	if err != nil {
		t.Fatal(err)
	}
	r := git.Repo(filepath.Join(s.e.state, "repo.git"))
	if last, err := r.LastSuccess(); err != nil || last != strings.TrimSpace(string(head)) {
		t.Fatalf("last-success not healed: %q %v", last, err)
	}
	s.sync()
}

func TestUnreachableGroupStateRedeploysGroup(t *testing.T) {
	s := setup(t)
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/test\n")
	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/test\n")
	write(t, filepath.Join(root, "alpha/data"), "1")
	write(t, filepath.Join(root, "beta/data"), "1")
	s.commit()
	s.sync("daemon-reload", "start a.service", "start b.service")
	s.sync()
	statePath := filepath.Join(s.e.state, "groups.json")
	st, _, err := loadState(statePath)
	if err != nil {
		t.Fatal(err)
	}
	st.Groups["alpha"] = strings.Repeat("1", 40)
	if err := saveState(statePath, st); err != nil {
		t.Fatal(err)
	}
	var log strings.Builder
	s.e.log = &log
	s.sync("daemon-reload", "restart a.service")
	if !strings.Contains(log.String(), "unreachable") {
		t.Fatalf("missing unreachable warning: %q", log.String())
	}
	s.sync()
}

func TestMalformedGroupStateSelfHeals(t *testing.T) {
	s := setup(t)
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/test\n")
	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/test\n")
	write(t, filepath.Join(root, "alpha/data"), "1")
	write(t, filepath.Join(root, "beta/data"), "1")
	s.commit()
	s.sync("daemon-reload", "start a.service", "start b.service")
	s.sync()
	statePath := filepath.Join(s.e.state, "groups.json")
	st, _, err := loadState(statePath)
	if err != nil {
		t.Fatal(err)
	}
	st.Groups["alpha"] = "not-a-hash"
	if err := saveState(statePath, st); err != nil {
		t.Fatal(err)
	}
	var log strings.Builder
	s.e.log = &log
	s.sync("daemon-reload", "restart a.service")
	if !strings.Contains(log.String(), "unreachable") {
		t.Fatalf("missing unreachable warning: %q", log.String())
	}
	s.sync()
}

func TestReservedUnitsRejected(t *testing.T) {
	for _, name := range []string{"tendpup"} {
		s := setup(t)
		write(t, filepath.Join(s.c.Repo, "bundles", name, name+".container"), "[Container]\nImage=localhost/test\n")
		s.commit()
		s.rejected(name + ".service is reserved for tendpup")
		if _, err := os.Stat(s.e.owned); !errors.Is(err, fs.ErrNotExist) {
			t.Fatalf("%s: reserved unit mutated deployment: %v", name, err)
		}
	}
}

func TestDenylistRejectsBeforeMutation(t *testing.T) {
	s := setup(t)
	write(t, filepath.Join(s.c.Repo, "bundles/app/web.container"), "[Container]\nImage=localhost/test\nVolume=/:/host\n")
	s.commit()
	s.rejected("sensitive host mount")
	if _, err := os.Stat(s.e.owned); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("denied container mutated deployment: %v", err)
	}
}

func TestChangedRunningGroupRestarts(t *testing.T) {
	s := setup(t)
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "app/web.container"), "[Container]\nImage=localhost/test\n")
	s.commit()
	s.sync("daemon-reload", "start web.service")
	s.sync()
	write(t, filepath.Join(root, "app/web.container"), "[Container]\nImage=localhost/other\n")
	s.commit()
	s.sync("daemon-reload", "restart web.service")
}

func TestInvalidInstalledStemRemoved(t *testing.T) {
	s := setup(t)
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "app/web.container"), "[Container]\nImage=localhost/test\n")
	s.commit()
	s.sync("daemon-reload", "start web.service")
	s.sync()
	bad := filepath.Join(s.e.owned, "app/bad!.container")
	write(t, bad, "[Container]\n")
	s.sync("daemon-reload", "restart web.service")
	if _, err := os.Stat(bad); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("invalid installed stem not removed: %v", err)
	}
	s.sync()
}

func TestPendingLifecycle(t *testing.T) {
	s := setup(t)
	write(t, filepath.Join(s.c.Repo, "bundles/app/web.container"), "[Container]\nImage=localhost/test\n")
	s.commit()
	r := git.Repo(filepath.Join(s.e.state, "repo.git"))
	if last, err := r.LastSuccess(); err != nil || last != "" {
		t.Fatalf("initial last-success = %q %v", last, err)
	}

	s.sync("daemon-reload", "start web.service")
	if last, err := r.LastSuccess(); err != nil || last != "" {
		t.Fatalf("pending tick advanced last-success: %q %v", last, err)
	}
	statePath := filepath.Join(s.e.state, "groups.json")
	st, _, err := loadState(statePath)
	if err != nil {
		t.Fatal(err)
	}
	pg, ok := st.Pending["app"]
	if !ok || pg.Tree == "" || len(pg.Invocation) != 1 || pg.Invocation["web.service"] != "" {
		t.Fatalf("pending after tick1 = %+v", st.Pending)
	}

	// Simulate systemd activating (for example an image pull in progress).
	unit := s.m.units["web.service"]
	unit.busy = true
	s.m.units["web.service"] = unit
	s.sync()
	if last, err := r.LastSuccess(); err != nil || last != "" {
		t.Fatalf("busy tick advanced last-success: %q %v", last, err)
	}
	st, _, err = loadState(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := st.Pending["app"]; !ok {
		t.Fatalf("pending lost while busy: %+v", st.Pending)
	}

	// Activation completes with a new invocation.
	unit = s.m.units["web.service"]
	unit.busy = false
	s.m.units["web.service"] = unit
	s.sync()
	head, err := exec.Command("git", "-C", s.c.Repo, "rev-parse", "HEAD").Output()
	if err != nil {
		t.Fatal(err)
	}
	if last, err := r.LastSuccess(); err != nil || last != strings.TrimSpace(string(head)) {
		t.Fatalf("last-success not advanced after completion: %q %v", last, err)
	}
	st, _, err = loadState(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if len(st.Pending) != 0 || st.Groups["app"] == "" {
		t.Fatalf("state after completion: %+v", st)
	}
}

func TestPendingFailedRequeue(t *testing.T) {
	s := setup(t)
	write(t, filepath.Join(s.c.Repo, "bundles/app/web.container"), "[Container]\nImage=localhost/test\n")
	s.commit()
	r := git.Repo(filepath.Join(s.e.state, "repo.git"))
	s.sync("daemon-reload", "start web.service")

	// Simulate the unit failing during its start job.
	unit := s.m.units["web.service"]
	unit.active = false
	unit.busy = false
	s.m.units["web.service"] = unit
	s.sync("start web.service")
	if last, err := r.LastSuccess(); err != nil || last != "" {
		t.Fatalf("requeue tick advanced last-success: %q %v", last, err)
	}
	statePath := filepath.Join(s.e.state, "groups.json")
	st, _, err := loadState(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := st.Pending["app"]; !ok {
		t.Fatalf("pending lost after requeue: %+v", st.Pending)
	}

	s.sync()
	head, err := exec.Command("git", "-C", s.c.Repo, "rev-parse", "HEAD").Output()
	if err != nil {
		t.Fatal(err)
	}
	if last, err := r.LastSuccess(); err != nil || last != strings.TrimSpace(string(head)) {
		t.Fatalf("last-success not advanced after completion: %q %v", last, err)
	}
}

func TestPendingActiveSameInvocationRequeue(t *testing.T) {
	s := setup(t)
	write(t, filepath.Join(s.c.Repo, "bundles/app/web.container"), "[Container]\nImage=localhost/test\n")
	s.commit()
	r := git.Repo(filepath.Join(s.e.state, "repo.git"))
	s.sync("daemon-reload", "start web.service")

	// Simulate the unit active again with the baseline invocation (for example
	// a manual restart that reuses the recorded token). The pending tick must
	// enqueue a restart and stay pending without advancing last-success.
	unit := s.m.units["web.service"]
	unit.active = true
	unit.busy = false
	unit.invocation = ""
	s.m.units["web.service"] = unit
	s.sync("restart web.service")
	if last, err := r.LastSuccess(); err != nil || last != "" {
		t.Fatalf("active-same-invocation tick advanced last-success: %q %v", last, err)
	}
	statePath := filepath.Join(s.e.state, "groups.json")
	st, _, err := loadState(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := st.Pending["app"]; !ok {
		t.Fatalf("pending lost after restart requeue: %+v", st.Pending)
	}
}

func TestEnqueueFailurePreservesRetry(t *testing.T) {
	s := setup(t)
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "app/a.container"), "[Container]\nImage=localhost/test\n")
	write(t, filepath.Join(root, "app/b.container"), "[Container]\nImage=localhost/test\n")
	s.commit()
	r := git.Repo(filepath.Join(s.e.state, "repo.git"))

	s.m.fail = "start b.service"
	s.m.actions = nil
	if err := s.e.sync(s.c); err == nil || !strings.Contains(err.Error(), "injected systemd failure") {
		t.Fatalf("sync error = %v, want injected failure", err)
	}
	if want := []string{"daemon-reload", "start a.service", "start b.service"}; !slices.Equal(s.m.actions, want) {
		t.Fatalf("actions after failed enqueue = %q, want %q", s.m.actions, want)
	}
	statePath := filepath.Join(s.e.state, "groups.json")
	st, _, err := loadState(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if len(st.Pending) != 0 {
		t.Fatalf("pending not removed after enqueue failure: %+v", st.Pending)
	}
	if last, err := r.LastSuccess(); err != nil || last != "" {
		t.Fatalf("failed enqueue advanced last-success: %q %v", last, err)
	}

	s.m.fail = ""
	s.sync("daemon-reload", "restart a.service", "start b.service")
	s.sync()
	head, err := exec.Command("git", "-C", s.c.Repo, "rev-parse", "HEAD").Output()
	if err != nil {
		t.Fatal(err)
	}
	if last, err := r.LastSuccess(); err != nil || last != strings.TrimSpace(string(head)) {
		t.Fatalf("last-success not advanced after retry: %q %v", last, err)
	}
}

func TestLoadStateWithoutPending(t *testing.T) {
	path := filepath.Join(t.TempDir(), "groups.json")
	tree := strings.Repeat("a", 40)
	write(t, path, `{"groups":{"app":"`+tree+`"}}`+"\n")
	st, exists, err := loadState(path)
	if err != nil || !exists {
		t.Fatalf("loadState = %+v %v %v", st, exists, err)
	}
	if st.Pending == nil || len(st.Pending) != 0 {
		t.Fatalf("pending = %#v, want initialized empty map", st.Pending)
	}
	if st.Groups["app"] != tree {
		t.Fatalf("groups = %v", st.Groups)
	}
	st.Pending = nil
	if err := saveState(path, st); err != nil {
		t.Fatal(err)
	}
	st, _, err = loadState(path)
	if err != nil || st.Pending == nil {
		t.Fatalf("load after nil-safe save = %+v %v", st, err)
	}
}
