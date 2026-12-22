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
	t              *testing.T
	e              engine
	m              *testManager
	c              config.Config
	commitID       string
	pullStarts     []string
	pullUnits      []string
	pullMarkers    []string
	pullStates     map[string]pullObservation
	pullStartFail  map[string]error
	pullStateCalls map[string]int
	pullStateErr   map[string]error
	lastPullUnit   string
}

func setup(t *testing.T) *sandbox {
	t.Helper()
	root := t.TempDir()
	search := filepath.Join(root, "units")
	m := &testManager{root: filepath.Join(search, "tendpup"), units: map[string]status{}}
	s := &sandbox{
		t:              t,
		m:              m,
		c:              config.Config{Repo: t.TempDir(), Root: "bundles"},
		pullStates:     map[string]pullObservation{},
		pullStartFail:  map[string]error{},
		pullStateCalls: map[string]int{},
		pullStateErr:   map[string]error{},
	}
	s.e = engine{
		state:   filepath.Join(root, "state"),
		owned:   m.root,
		search:  []string{search},
		manager: m,
		log:     io.Discard,
	}
	s.git("init", "-b", "main")
	return s
}

func (s *sandbox) enablePulls() {
	s.e.pullStart = func(image, unit, marker string) error {
		s.pullStarts = append(s.pullStarts, image)
		s.pullUnits = append(s.pullUnits, unit)
		s.pullMarkers = append(s.pullMarkers, marker)
		s.lastPullUnit = unit
		if err := s.pullStartFail[image]; err != nil {
			return err
		}
		s.pullStates[unit] = pullObservation{state: pullRunning}
		return nil
	}
	s.e.pullState = func(unit string) (pullObservation, error) {
		s.pullStateCalls[unit]++
		if err := s.pullStateErr[unit]; err != nil {
			return pullObservation{}, err
		}
		if obs, ok := s.pullStates[unit]; ok {
			return obs, nil
		}
		return pullObservation{state: pullMissing}, nil
	}
}

func (s *sandbox) unitFor(image string) string {
	s.t.Helper()
	if s.commitID == "" {
		s.t.Fatal("no commit recorded")
	}
	return pullUnit(pullKey(s.commitID, image))
}

func (s *sandbox) completePull(image string) {
	s.t.Helper()
	s.pullStates[s.unitFor(image)] = pullObservation{state: pullSucceeded}
}

func (s *sandbox) failPull(image, detail string) {
	s.t.Helper()
	s.pullStates[s.unitFor(image)] = pullObservation{state: pullFailed, detail: detail}
}

func (s *sandbox) completeLast(t *testing.T) {
	t.Helper()
	if s.lastPullUnit == "" {
		t.Fatal("no pull started")
	}
	s.pullStates[s.lastPullUnit] = pullObservation{state: pullSucceeded}
}

func (s *sandbox) failLast(t *testing.T, detail string) {
	t.Helper()
	if s.lastPullUnit == "" {
		t.Fatal("no pull started")
	}
	s.pullStates[s.lastPullUnit] = pullObservation{state: pullFailed, detail: detail}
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
	out, err := exec.Command("git", "-C", s.c.Repo, "rev-parse", "HEAD").Output()
	if err != nil {
		s.t.Fatal(err)
	}
	s.commitID = strings.TrimSpace(string(out))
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

func (s *sandbox) resetTick() {
	s.m.actions = nil
	s.pullStarts = nil
	s.pullUnits = nil
	s.pullMarkers = nil
	s.lastPullUnit = ""
	s.pullStateCalls = map[string]int{}
}

func (s *sandbox) attempt() error {
	s.t.Helper()
	s.resetTick()
	return s.e.sync(s.c)
}

func (s *sandbox) sync(want ...string) {
	s.t.Helper()
	s.resetTick()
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

func (s *sandbox) lastSuccess() string {
	s.t.Helper()
	r := git.Repo(filepath.Join(s.e.state, "repo.git"))
	last, err := r.LastSuccess()
	if err != nil {
		s.t.Fatal(err)
	}
	return last
}

func TestPullReadyMarkerDeploysWhenUnitGone(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "app/web.container"), "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	commit := s.commitID
	image := "localhost/app:v1"
	key := pullKey(commit, image)
	marker := pullMarkerPath(s.e.state, commit, key)
	if err := os.MkdirAll(filepath.Dir(marker), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(marker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	unit := s.unitFor(image)
	// Simulate the host: the pull unit succeeded, touched the marker and was
	// garbage-collected by the user manager, so systemctl show says not-found.
	s.pullStates[unit] = pullObservation{state: pullMissing}

	s.sync("daemon-reload", "start web.service")
	if len(s.pullStarts) != 0 {
		t.Fatalf("GC'd successful pull restarted: %q", s.pullStarts)
	}
	if calls := s.pullStateCalls[unit]; calls != 0 {
		t.Fatalf("marker hit queried pull state %d times", calls)
	}
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "app/web.container")); err != nil || string(b) != "[Container]\nImage=localhost/app:v1\n" {
		t.Fatalf("marker did not deploy container: %q %v", b, err)
	}
	// The pending start is confirmed on the next tick, which advances the commit.
	s.sync()
	if last := s.lastSuccess(); last != commit {
		t.Fatalf("last-success = %q, want %q", last, commit)
	}
}

func TestPullFailureDefersGroupAndRetries(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	container := filepath.Join(root, "app/web.container")
	write(t, container, "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/app:v1"}) {
		t.Fatalf("initial pulls = %q", s.pullStarts)
	}
	if last := s.lastSuccess(); last != "" {
		t.Fatalf("waiting tick advanced last-success: %q", last)
	}
	s.completeLast(t)
	s.sync("daemon-reload", "start web.service")
	s.sync()
	before := s.lastSuccess()
	if before == "" {
		t.Fatal("initial deployment did not record success")
	}

	write(t, container, "[Container]\nImage=localhost/app:v2\n")
	s.commit()
	s.pullStartFail["localhost/app:v2"] = errors.New("injected pull failure")
	err := s.attempt()
	if err == nil || !strings.Contains(err.Error(), `pull group "app"`) || !strings.Contains(err.Error(), "injected pull failure") {
		t.Fatalf("sync error = %v, want pull failure for app", err)
	}
	if !slices.Equal(s.pullStarts, []string{"localhost/app:v2"}) {
		t.Fatalf("failed pulls = %q", s.pullStarts)
	}
	if len(s.m.actions) != 0 {
		t.Fatalf("pull failure changed services: %q", s.m.actions)
	}
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "app/web.container")); err != nil || string(b) != "[Container]\nImage=localhost/app:v1\n" {
		t.Fatalf("pull failure replaced installed file: %q %v", b, err)
	}
	if unit := s.m.units["web.service"]; !unit.active {
		t.Fatalf("old unit stopped on pull failure: %+v", unit)
	}
	if after := s.lastSuccess(); after != before {
		t.Fatalf("pull failure advanced last-success: %q", after)
	}

	delete(s.pullStartFail, "localhost/app:v2")
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/app:v2"}) {
		t.Fatalf("retry pulls = %q", s.pullStarts)
	}
	s.completeLast(t)
	s.sync("daemon-reload", "restart web.service")
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "app/web.container")); err != nil || string(b) != "[Container]\nImage=localhost/app:v2\n" {
		t.Fatalf("retry did not install file: %q %v", b, err)
	}
	s.sync()
}

func TestPullFailureDefersOnlyFailedGroup(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/alpha:v1\n")
	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/beta:v1\n")
	write(t, filepath.Join(root, "alpha/data"), "1")
	write(t, filepath.Join(root, "beta/data"), "1")
	s.commit()
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/alpha:v1", "localhost/beta:v1"}) {
		t.Fatalf("initial pulls = %q", s.pullStarts)
	}
	s.completePull("localhost/alpha:v1")
	s.completePull("localhost/beta:v1")
	s.sync("daemon-reload", "start a.service", "start b.service")
	s.sync()
	before := s.lastSuccess()

	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/alpha:v2\n")
	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/beta:v2\n")
	write(t, filepath.Join(root, "alpha/data"), "2")
	write(t, filepath.Join(root, "beta/data"), "2")
	s.commit()
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/alpha:v2", "localhost/beta:v2"}) {
		t.Fatalf("v2 pulls = %q", s.pullStarts)
	}
	s.completePull("localhost/alpha:v2")
	s.failPull("localhost/beta:v2", "beta pull failed")
	err := s.attempt()
	if err == nil || !strings.Contains(err.Error(), `pull group "beta"`) || strings.Contains(err.Error(), `pull group "alpha"`) {
		t.Fatalf("sync error = %v, want only beta pull failure", err)
	}
	if want := []string{"daemon-reload", "restart a.service"}; !slices.Equal(s.m.actions, want) {
		t.Fatalf("actions = %q, want %q", s.m.actions, want)
	}
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "alpha/data")); err != nil || string(b) != "2" {
		t.Fatalf("healthy group not mirrored: %q %v", b, err)
	}
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "beta/b.container")); err != nil || string(b) != "[Container]\nImage=localhost/beta:v1\n" {
		t.Fatalf("failed group container changed: %q %v", b, err)
	}
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "beta/data")); err != nil || string(b) != "1" {
		t.Fatalf("failed group data changed: %q %v", b, err)
	}
	if unit := s.m.units["b.service"]; !unit.active {
		t.Fatalf("failed group unit stopped: %+v", unit)
	}
	if after := s.lastSuccess(); after != before {
		t.Fatalf("failed group advanced last-success: %q", after)
	}

	// Manual recovery of the failed unit makes the next tick deploy beta.
	s.completePull("localhost/beta:v2")
	s.sync("daemon-reload", "restart b.service")
	s.sync()
}

func TestPullAllGroupImagesBeforeStart(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "app/z.container"), "[Container]\nImage=localhost/z\n")
	write(t, filepath.Join(root, "app/a.container"), "[Container]\nImage=localhost/a\n")
	write(t, filepath.Join(root, "app/m.container"), "[Container]\nImage=localhost/a\n")
	s.commit()
	s.sync()
	if want := []string{"localhost/a", "localhost/z"}; !slices.Equal(s.pullStarts, want) {
		t.Fatalf("pull starts = %q, want %q", s.pullStarts, want)
	}
	if len(s.m.actions) != 0 {
		t.Fatalf("services changed while pulls were starting: %q", s.m.actions)
	}
	s.completePull("localhost/a")
	s.completePull("localhost/z")
	s.sync("daemon-reload", "start a.service", "start m.service", "start z.service")
	s.sync()
}

func TestPullOnlyOnContainerChange(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	container := filepath.Join(root, "app/web.container")
	write(t, container, "[Container]\nImage=localhost/test\n")
	write(t, filepath.Join(root, "app/data"), "1")
	s.commit()
	initialUnit := s.unitFor("localhost/test")
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/test"}) {
		t.Fatalf("initial pulls = %q", s.pullStarts)
	}
	s.completeLast(t)
	s.sync("daemon-reload", "start web.service")
	s.sync()

	write(t, filepath.Join(root, "app/data"), "2")
	s.commit()
	s.sync("daemon-reload", "restart web.service")
	if len(s.pullStarts) != 0 {
		t.Fatalf("data-only change pulled images: %q", s.pullStarts)
	}
	s.sync()

	write(t, container, "[Container]\nImage=localhost/test\n# changed\n")
	s.commit()
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/test"}) {
		t.Fatalf("container change pulls = %q", s.pullStarts)
	}
	if len(s.pullUnits) != 1 || s.pullUnits[0] == initialUnit {
		t.Fatalf("same tag new commit reused unit %q, want a new key", initialUnit)
	}
	s.completeLast(t)
	s.sync("daemon-reload", "restart web.service")
	s.sync()
}

func TestPullNeverSkipsPrePull(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "app/local.container"), "[Container]\nImage=localhost/local\nPull=never\n")
	s.pullStartFail["localhost/local"] = errors.New("must not pull Pull=never image")
	s.commit()
	s.sync("daemon-reload", "start local.service")
	if len(s.pullStarts) != 0 {
		t.Fatalf("Pull=never image was pulled: %q", s.pullStarts)
	}
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "app/local.container")); err != nil || !strings.Contains(string(b), "Pull=never") {
		t.Fatalf("Pull=never container not installed: %q %v", b, err)
	}
	s.sync()
}

func TestPullFailureDefersMovedContainer(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	old := filepath.Join(root, "alpha/web.container")
	write(t, old, "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	s.sync()
	s.completeLast(t)
	s.sync("daemon-reload", "start web.service")
	s.sync()
	before := s.lastSuccess()

	if err := os.RemoveAll(filepath.Join(root, "alpha")); err != nil {
		t.Fatal(err)
	}
	write(t, filepath.Join(root, "beta/web.container"), "[Container]\nImage=localhost/app:v2\n")
	s.commit()
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/app:v2"}) {
		t.Fatalf("moved pull starts = %q", s.pullStarts)
	}
	if len(s.m.actions) != 0 {
		t.Fatalf("waiting move changed services: %q", s.m.actions)
	}
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "alpha/web.container")); err != nil || string(b) != "[Container]\nImage=localhost/app:v1\n" {
		t.Fatalf("old moved container file changed: %q %v", b, err)
	}
	if _, err := os.Stat(filepath.Join(s.e.owned, "beta/web.container")); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("waiting target file exists: %v", err)
	}
	if unit := s.m.units["web.service"]; !unit.active || unit.source != filepath.Join(s.e.owned, "alpha/web.container") {
		t.Fatalf("old moved unit touched: %+v", unit)
	}
	if after := s.lastSuccess(); after != before {
		t.Fatalf("waiting move advanced last-success: %q", after)
	}

	s.completeLast(t)
	s.sync("daemon-reload", "restart web.service")
	if _, err := os.Stat(filepath.Join(s.e.owned, "alpha/web.container")); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("old moved file not removed on deploy: %v", err)
	}
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "beta/web.container")); err != nil || string(b) != "[Container]\nImage=localhost/app:v2\n" {
		t.Fatalf("moved container not installed on deploy: %q %v", b, err)
	}
	s.sync()
}

func TestPullFailureDefersRemovedUnit(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	web := filepath.Join(root, "app/web.container")
	worker := filepath.Join(root, "app/worker.container")
	write(t, web, "[Container]\nImage=localhost/app:v1\n")
	write(t, worker, "[Container]\nImage=localhost/worker:v1\n")
	s.commit()
	s.sync()
	s.completePull("localhost/app:v1")
	s.completePull("localhost/worker:v1")
	s.sync("daemon-reload", "start web.service", "start worker.service")
	s.sync()
	before := s.lastSuccess()

	if err := os.Remove(web); err != nil {
		t.Fatal(err)
	}
	write(t, worker, "[Container]\nImage=localhost/worker:v2\n")
	s.commit()
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/worker:v2"}) {
		t.Fatalf("removed-unit pull starts = %q", s.pullStarts)
	}
	if len(s.m.actions) != 0 {
		t.Fatalf("waiting removed unit stopped/changed services: %q", s.m.actions)
	}
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "app/web.container")); err != nil || string(b) != "[Container]\nImage=localhost/app:v1\n" {
		t.Fatalf("deleted unit file removed while waiting: %q %v", b, err)
	}
	if unit := s.m.units["web.service"]; !unit.active {
		t.Fatalf("deleted unit stopped while waiting: %+v", unit)
	}
	if after := s.lastSuccess(); after != before {
		t.Fatalf("waiting tick advanced last-success: %q", after)
	}

	s.completeLast(t)
	s.sync("stop web.service", "daemon-reload", "restart worker.service")
	if _, err := os.Stat(filepath.Join(s.e.owned, "app/web.container")); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("deleted unit file not removed on deploy: %v", err)
	}
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "app/worker.container")); err != nil || string(b) != "[Container]\nImage=localhost/worker:v2\n" {
		t.Fatalf("remaining container not updated on deploy: %q %v", b, err)
	}
	s.sync()
}

func TestPullFailureKeepsAppliedStateForRevert(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	container := filepath.Join(root, "app/web.container")
	write(t, container, "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	s.sync()
	s.completeLast(t)
	s.sync("daemon-reload", "start web.service")
	s.sync()
	before := s.lastSuccess()
	if before == "" {
		t.Fatal("initial deployment did not record success")
	}

	write(t, container, "[Container]\nImage=localhost/app:v2\n")
	s.commit()
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/app:v2"}) {
		t.Fatalf("v2 pull starts = %q", s.pullStarts)
	}
	if after := s.lastSuccess(); after != before {
		t.Fatalf("waiting tick advanced last-success: %q, want %q", after, before)
	}

	write(t, container, "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	revert := s.commitID
	s.sync()
	if len(s.pullStarts) != 0 {
		t.Fatalf("revert to applied tree pulled images: %q", s.pullStarts)
	}
	if len(s.m.actions) != 0 {
		t.Fatalf("revert to applied tree changed services: %q", s.m.actions)
	}
	if after := s.lastSuccess(); after != revert {
		t.Fatalf("revert tick last-success = %q, want revert commit %q", after, revert)
	}
	if b, err := os.ReadFile(filepath.Join(s.e.owned, "app/web.container")); err != nil || string(b) != "[Container]\nImage=localhost/app:v1\n" {
		t.Fatalf("revert changed installed file: %q %v", b, err)
	}
}

func TestPullAllImagesStartEvenIfOneFails(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "app/a.container"), "[Container]\nImage=localhost/a\n")
	write(t, filepath.Join(root, "app/b.container"), "[Container]\nImage=localhost/b\n")
	s.pullStartFail["localhost/a"] = errors.New("a failed")
	s.commit()
	err := s.attempt()
	if err == nil || !strings.Contains(err.Error(), `pull group "app"`) || !strings.Contains(err.Error(), "a failed") {
		t.Fatalf("sync error = %v, want pull failure for app", err)
	}
	if want := []string{"localhost/a", "localhost/b"}; !slices.Equal(s.pullStarts, want) {
		t.Fatalf("pulls = %q, want all images started even after failure", s.pullStarts)
	}
	if len(s.m.actions) != 0 {
		t.Fatalf("failed pull changed services: %q", s.m.actions)
	}

	delete(s.pullStartFail, "localhost/a")
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/a"}) {
		t.Fatalf("retry pulls = %q, want only missing image restarted", s.pullStarts)
	}
	s.completePull("localhost/a")
	s.completePull("localhost/b")
	s.sync("daemon-reload", "start a.service", "start b.service")
	s.sync()
}

func TestPullDeduplicatesAcrossGroups(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/shared\n")
	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/shared\n")
	s.commit()
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/shared"}) {
		t.Fatalf("pulls = %q, want shared image started once", s.pullStarts)
	}
	s.completeLast(t)
	s.sync("daemon-reload", "start a.service", "start b.service")
	s.sync()
}

func TestPullFailureDoesNotBlockPendingGroup(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/alpha:v1\n")
	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/beta:v1\n")
	s.commit()
	s.sync()
	s.completePull("localhost/alpha:v1")
	s.completePull("localhost/beta:v1")
	s.sync("daemon-reload", "start a.service", "start b.service")

	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/beta:v2\n")
	s.commit()
	s.pullStartFail["localhost/beta:v2"] = errors.New("beta pull failed")
	err := s.attempt()
	if err == nil || !strings.Contains(err.Error(), `pull group "beta"`) {
		t.Fatalf("sync error = %v, want pull failure for beta", err)
	}
	if !slices.Equal(s.pullStarts, []string{"localhost/beta:v2"}) {
		t.Fatalf("pulls = %q, want only changed beta image", s.pullStarts)
	}
	if len(s.m.actions) != 0 {
		t.Fatalf("failed beta changed services: %q", s.m.actions)
	}
	statePath := filepath.Join(s.e.state, "groups.json")
	st, _, err := loadState(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if _, pending := st.Pending["alpha"]; pending || st.Groups["alpha"] == "" {
		t.Fatalf("pending alpha did not complete during beta failure: %+v", st)
	}
}

func TestPullWaitingTickReturnsNil(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	var log strings.Builder
	s.e.log = &log
	write(t, filepath.Join(s.c.Repo, "bundles/app/web.container"), "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/app:v1"}) {
		t.Fatalf("pulls = %q", s.pullStarts)
	}
	if last := s.lastSuccess(); last != "" {
		t.Fatalf("waiting tick advanced last-success: %q", last)
	}
	if _, err := os.Stat(filepath.Join(s.e.owned, "app/web.container")); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("waiting tick mirrored files: %v", err)
	}
	if !strings.Contains(log.String(), "sync waiting") {
		t.Fatalf("waiting tick log = %q", log.String())
	}
}

func TestPullFailedSecondTickDoesNotRestart(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	write(t, filepath.Join(s.c.Repo, "bundles/app/web.container"), "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	s.sync()
	s.failLast(t, "pull failed")

	for i := 0; i < 2; i++ {
		err := s.attempt()
		if err == nil || !strings.Contains(err.Error(), `pull group "app"`) || !strings.Contains(err.Error(), "pull failed") {
			t.Fatalf("tick %d error = %v, want pull failure", i+1, err)
		}
		if len(s.pullStarts) != 0 {
			t.Fatalf("tick %d restarted failed unit: %q", i+1, s.pullStarts)
		}
		if len(s.m.actions) != 0 {
			t.Fatalf("tick %d changed services: %q", i+1, s.m.actions)
		}
	}
}

func TestPullSupersededCommitNewUnitOldStillRunning(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "app/web.container"), "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	oldUnit := s.unitFor("localhost/app:v1")
	s.sync()
	if s.pullStates[oldUnit].state != pullRunning {
		t.Fatalf("old unit state = %+v", s.pullStates[oldUnit])
	}

	write(t, filepath.Join(root, "app/web.container"), "[Container]\nImage=localhost/app:v2\n")
	s.commit()
	newUnit := s.unitFor("localhost/app:v2")
	if newUnit == oldUnit {
		t.Fatalf("new commit reused unit %q", oldUnit)
	}
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/app:v2"}) {
		t.Fatalf("new commit pulls = %q", s.pullStarts)
	}
	if s.pullStates[oldUnit].state != pullRunning {
		t.Fatalf("old running unit changed: %+v", s.pullStates[oldUnit])
	}
	if s.pullStates[newUnit].state != pullRunning {
		t.Fatalf("new unit state = %+v", s.pullStates[newUnit])
	}
}

func TestPullSameTagNewCommitRepulls(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	container := filepath.Join(root, "app/web.container")
	write(t, container, "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	oldUnit := s.unitFor("localhost/app:v1")
	s.sync()
	s.completeLast(t)
	s.sync("daemon-reload", "start web.service")
	s.sync()

	write(t, container, "[Container]\nImage=localhost/app:v1\n# bump\n")
	s.commit()
	newUnit := s.unitFor("localhost/app:v1")
	if newUnit == oldUnit {
		t.Fatalf("new commit reused unit %q", oldUnit)
	}
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/app:v1"}) {
		t.Fatalf("new commit pulls = %q", s.pullStarts)
	}
	if len(s.pullUnits) != 1 || s.pullUnits[0] != newUnit {
		t.Fatalf("pull units = %q, want %q", s.pullUnits, newUnit)
	}
	s.completeLast(t)
	s.sync("daemon-reload", "restart web.service")
	s.sync()
}

func TestPullWaitingAndFailedReturnsError(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/alpha\n")
	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/beta\n")
	s.pullStartFail["localhost/beta"] = errors.New("beta pull failed")
	s.commit()
	err := s.attempt()
	if err == nil || !strings.Contains(err.Error(), `pull group "beta"`) || !strings.Contains(err.Error(), "beta pull failed") {
		t.Fatalf("sync error = %v, want beta pull failure", err)
	}
	if want := []string{"localhost/alpha", "localhost/beta"}; !slices.Equal(s.pullStarts, want) {
		t.Fatalf("pulls = %q, want %q", s.pullStarts, want)
	}
	if len(s.m.actions) != 0 {
		t.Fatalf("waiting+failed changed services: %q", s.m.actions)
	}
	if obs := s.pullStates[s.unitFor("localhost/alpha")]; obs.state != pullRunning {
		t.Fatalf("alpha unit state = %+v, want running", obs)
	}
}

func TestPullWaitingAndPendingReturnsNil(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/alpha:v1\n")
	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/beta:v1\n")
	s.commit()
	s.sync()
	s.completePull("localhost/alpha:v1")
	s.completePull("localhost/beta:v1")
	s.sync("daemon-reload", "start a.service", "start b.service")
	s.sync()
	before := s.lastSuccess()

	write(t, filepath.Join(root, "alpha/a.container"), "[Container]\nImage=localhost/alpha:v2\n")
	write(t, filepath.Join(root, "beta/b.container"), "[Container]\nImage=localhost/beta:v2\n")
	s.commit()
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/alpha:v2", "localhost/beta:v2"}) {
		t.Fatalf("v2 pulls = %q", s.pullStarts)
	}
	s.completePull("localhost/alpha:v2")
	s.sync("daemon-reload", "restart a.service")
	if after := s.lastSuccess(); after != before {
		t.Fatalf("waiting+pending advanced last-success: %q", after)
	}
	statePath := filepath.Join(s.e.state, "groups.json")
	st, _, err := loadState(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if _, pending := st.Pending["alpha"]; !pending {
		t.Fatalf("alpha pending not persisted: %+v", st)
	}
}

func TestPullPrunesOldCommitMarkersAndRevertRepulls(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	container := filepath.Join(root, "app/web.container")
	write(t, container, "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	commitA := s.commitID
	s.sync()
	s.completeLast(t)
	s.sync("daemon-reload", "start web.service")
	s.sync()
	if ok, err := pullMarkerExists(s.e.state, commitA, pullKey(commitA, "localhost/app:v1")); err != nil || !ok {
		t.Fatalf("commit A marker = %v, %v", ok, err)
	}

	write(t, container, "[Container]\nImage=localhost/app:v2\n")
	s.commit()
	commitB := s.commitID
	s.sync()
	if _, err := os.Stat(filepath.Join(s.e.state, "pulls", commitA)); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("old commit marker dir survived: %v", err)
	}
	s.completeLast(t)
	s.sync("daemon-reload", "restart web.service")
	s.sync()
	if ok, err := pullMarkerExists(s.e.state, commitB, pullKey(commitB, "localhost/app:v2")); err != nil || !ok {
		t.Fatalf("commit B marker = %v, %v", ok, err)
	}

	write(t, container, "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	commitC := s.commitID
	s.sync()
	if !slices.Equal(s.pullStarts, []string{"localhost/app:v1"}) {
		t.Fatalf("revert pulls = %q, want v1 repulled", s.pullStarts)
	}
	if _, err := os.Stat(filepath.Join(s.e.state, "pulls", commitB)); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("commit B marker dir survived: %v", err)
	}
	s.completeLast(t)
	s.sync("daemon-reload", "restart web.service")
	s.sync()
	if ok, err := pullMarkerExists(s.e.state, commitC, pullKey(commitC, "localhost/app:v1")); err != nil || !ok {
		t.Fatalf("commit C marker = %v, %v", ok, err)
	}
}

func TestPullMarkerHitSkipsStateQuery(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	root := filepath.Join(s.c.Repo, "bundles")
	write(t, filepath.Join(root, "app/a.container"), "[Container]\nImage=localhost/a\n")
	write(t, filepath.Join(root, "app/b.container"), "[Container]\nImage=localhost/b\n")
	s.commit()
	s.sync()
	unitA := s.unitFor("localhost/a")
	unitB := s.unitFor("localhost/b")
	s.completePull("localhost/a")
	s.failPull("localhost/b", "b failed")
	if err := s.attempt(); err == nil || !strings.Contains(err.Error(), `pull group "app"`) {
		t.Fatalf("sync error = %v, want pull failure for app", err)
	}

	if err := s.attempt(); err == nil || !strings.Contains(err.Error(), `pull group "app"`) {
		t.Fatalf("second tick error = %v, want pull failure for app", err)
	}
	if calls := s.pullStateCalls[unitA]; calls != 0 {
		t.Fatalf("marker hit queried pull state for %s %d times", unitA, calls)
	}
	if calls := s.pullStateCalls[unitB]; calls == 0 {
		t.Fatalf("failed image %s pull state was not queried", unitB)
	}
}

func TestPullStateErrorDefersGroup(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	write(t, filepath.Join(s.c.Repo, "bundles/app/web.container"), "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	unit := s.unitFor("localhost/app:v1")
	s.pullStateErr[unit] = errors.New("state query failed")
	err := s.attempt()
	if err == nil || !strings.Contains(err.Error(), `pull group "app"`) || !strings.Contains(err.Error(), "state query failed") || !strings.Contains(err.Error(), unit) {
		t.Fatalf("sync error = %v, want pull state error naming unit %s", err, unit)
	}
	if len(s.pullStarts) != 0 {
		t.Fatalf("state error started pulls: %q", s.pullStarts)
	}
	if len(s.m.actions) != 0 {
		t.Fatalf("state error changed services: %q", s.m.actions)
	}
	if last := s.lastSuccess(); last != "" {
		t.Fatalf("state error advanced last-success: %q", last)
	}
}

func TestPullMarkerErrorsSurfaced(t *testing.T) {
	s := setup(t)
	s.enablePulls()
	var log strings.Builder
	s.e.log = &log
	write(t, filepath.Join(s.c.Repo, "bundles/app/web.container"), "[Container]\nImage=localhost/app:v1\n")
	s.commit()
	if err := os.MkdirAll(s.e.state, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(s.e.state, "pulls"), []byte("not a directory"), 0o600); err != nil {
		t.Fatal(err)
	}
	err := s.attempt()
	if err == nil || !strings.Contains(err.Error(), `pull group "app"`) {
		t.Fatalf("marker error = %v, want per-group pull failure", err)
	}
	if !strings.Contains(log.String(), "prune pull markers") {
		t.Fatalf("missing prune warning: %q", log.String())
	}
	if len(s.m.actions) != 0 {
		t.Fatalf("marker error changed services: %q", s.m.actions)
	}
}
