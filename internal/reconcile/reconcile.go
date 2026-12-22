// SPDX-License-Identifier: MPL-2.0
// Package reconcile mirrors workload groups and drives their user services.
package reconcile

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"

	"tendpup/internal/config"
	"tendpup/internal/git"
)

type engine struct {
	state     string
	owned     string
	search    []string
	manager   manager
	log       io.Writer
	pullStart func(image, unit, marker string) error
	pullState func(unit string) (pullObservation, error)
}

func Sync(cfg config.Config, log io.Writer) error {
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	roots := quadletRoots(home)
	e := engine{
		state:     filepath.Join(home, ".local/state/tendpup"),
		owned:     filepath.Join(roots[0], "tendpup"),
		search:    roots,
		manager:   systemd{},
		log:       log,
		pullStart: podmanStartPull,
		pullState: podmanPullState,
	}
	return e.sync(cfg)
}

func lock(dir string) (*os.File, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(filepath.Join(dir, "sync.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.Close()
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, errors.New("sync already running")
		}
		return nil, err
	}
	return f, nil // close releases the lock; never unlink the lock inode
}

func (e engine) sync(cfg config.Config) error {
	f, err := lock(e.state)
	if err != nil {
		return err
	}
	defer f.Close()
	repo := git.Repo(filepath.Join(e.state, "repo.git"))
	last, err := repo.LastSuccess()
	if err != nil {
		return err
	}
	lastReachable := false
	if last != "" {
		lastReachable, err = repo.ObjectExists(last, "commit")
		if err != nil {
			return err
		}
		if !lastReachable {
			// A dangling last-success ref makes git fetch fail. Clear it now;
			// last still carries the bad ID for the self-heal below.
			if err := repo.ClearSuccess(); err != nil {
				return err
			}
		}
	}
	commit, err := repo.Fetch(cfg.Repo)
	if err != nil {
		return err
	}
	entries, err := repo.Entries(commit, cfg.Root)
	if err != nil {
		return err
	}
	want, err := load(repo, entries)
	if err != nil {
		return err
	}
	statePath := filepath.Join(e.state, "groups.json")
	st, stateExists, err := loadState(statePath)
	if err != nil {
		return err
	}
	var previous []git.Entry
	rootMissing := false
	if last != "" {
		if !lastReachable {
			fmt.Fprintf(e.log, "warning: recorded last-success commit %.12s is unreachable; redeploying desired state\n", last)
			if st.InvalidLast != last {
				st.Groups = map[string]string{}
				st.InvalidLast = last
				stateExists = true
			}
		} else {
			st.InvalidLast = ""
			if last == commit {
				previous = entries
			} else {
				// A changed config may select a root that didn't exist in the old
				// commit. Treat it as a first deployment: restart every group.
				previous, err = repo.Entries(last, cfg.Root)
				if err != nil && !errors.Is(err, git.ErrRoot) {
					return err
				}
				rootMissing = errors.Is(err, git.ErrRoot)
			}
		}
	}
	applied := st.Groups
	if applied == nil {
		applied = map[string]string{}
	}
	if !stateExists || rootMissing {
		applied = groupIDs(previous)
	}
	st.Groups = applied
	for group, tree := range st.malformed {
		warnUnreachableState(e.log, group, tree)
	}
	for group, tree := range applied {
		ok, err := repo.ObjectExists(tree, "tree")
		if err != nil {
			return err
		}
		if !ok {
			warnUnreachableState(e.log, group, tree)
			delete(applied, group)
		}
	}
	for group, pg := range st.Pending {
		tree, ok := want.groups[group]
		if !ok || pg.Tree != tree || len(pg.Invocation) == 0 {
			delete(st.Pending, group)
			continue
		}
		for unit := range pg.Invocation {
			path, ok := want.units[unit]
			if !ok || groupOf(path) != group {
				delete(st.Pending, group)
				break
			}
		}
	}
	p, err := compare(e.owned, want, previous, applied)
	if err != nil {
		return err
	}
	all := p.units
	for unit := range want.units {
		all[unit] = true
	}
	if err := checkExternal(e.search, e.owned, all); err != nil {
		return err
	}
	if err := e.manager.checkNative(all); err != nil {
		return err
	}
	live := make(map[string]status, len(all))
	reloadGroups := map[string]bool{}
	for _, unit := range keys(all) {
		// Reserve tendpup.service.
		if unit == "tendpup.service" {
			return fmt.Errorf("%s is reserved for tendpup", unit)
		}
		st, err := e.manager.inspect(unit)
		if err != nil {
			return err
		}
		if st.source != "" && (!strings.HasPrefix(st.source, e.owned+"/") || serviceFor(st.source) != unit) {
			return conflictErr(unit, st.source)
		}
		if path, ok := want.units[unit]; ok && st.source != filepath.Join(e.owned, path) {
			reloadGroups[groupOf(path)] = true
			p.changed[groupOf(path)] = true
		}
		live[unit] = st
	}
	pullFailures := map[string]error{}
	pullWaiting := map[string]bool{}
	// pullStart and pullState are a both-or-none test seam; Sync sets both.
	if e.pullStart != nil && e.pullState != nil {
		if err := prunePullMarkers(e.state, commit); err != nil {
			fmt.Fprintf(e.log, "warning: prune pull markers: %v\n", err)
		}
		obsCache := map[string]pullObservation{}
		markerDone := map[string]bool{}
		for _, group := range keys(p.changed) {
			if _, ok := want.groups[group]; !ok {
				continue
			}
			if _, pending := st.Pending[group]; pending {
				continue
			}
			if !groupHasContainerInstall(p, group) {
				continue
			}
			for _, image := range groupImages(want, group) {
				key := pullKey(commit, image)
				unit := pullUnit(key)
				ready, err := pullMarkerExists(e.state, commit, key)
				obs := pullObservation{state: pullSucceeded}
				if err != nil {
					obs = pullObservation{state: pullFailed, detail: err.Error()}
					obsCache[key] = obs
				} else if ready {
					obsCache[key] = obs
					markerDone[key] = true
				} else if cached, ok := obsCache[key]; ok {
					obs = cached
				} else {
					obs, err = e.pullState(unit)
					if err != nil {
						obs = pullObservation{state: pullFailed, detail: err.Error()}
					}
					obsCache[key] = obs
				}
				if obs.state == pullSucceeded && !markerDone[key] {
					if err := writePullMarker(e.state, commit, key, image); err != nil {
						obs = pullObservation{state: pullFailed, detail: err.Error()}
						obsCache[key] = obs
					} else {
						markerDone[key] = true
					}
				}
				switch obs.state {
				case pullMissing:
					if err := e.pullStart(image, unit, pullMarkerPath(e.state, commit, key)); err != nil {
						obs = pullObservation{state: pullFailed, detail: err.Error()}
					} else {
						obs = pullObservation{state: pullRunning}
					}
					obsCache[key] = obs
				case pullRunning, pullSucceeded, pullFailed:
				default:
					obs = pullObservation{state: pullFailed, detail: fmt.Sprintf("unexpected pull state %q", obs.state)}
					obsCache[key] = obs
				}
				switch obs.state {
				case pullSucceeded:
				case pullRunning:
					pullWaiting[group] = true
					fmt.Fprintf(e.log, "waiting %q: pull %q (%s)\n", group, image, unit)
				case pullFailed:
					if _, exists := pullFailures[group]; !exists {
						pullFailures[group] = fmt.Errorf("pull %q (%s): %s", image, unit, obs.detail)
					}
					fmt.Fprintf(e.log, "deferred %q: pull %q (%s): %s\n", group, image, unit, obs.detail)
				}
			}
		}
	}
	deferred := map[string]bool{}
	for group := range pullFailures {
		deferred[group] = true
	}
	for group := range pullWaiting {
		deferred[group] = true
	}
	if len(deferred) != 0 {
		// A moved unit's old path belongs to a different group than its new
		// path. Defer that old group too so mirroring does not delete the old
		// file while the waiting/failed target group cannot install the new one.
		// Repeat to a fixpoint (bounded by len(p.remove)) so chained moves defer
		// transitively regardless of map order.
		removePaths := append([]string(nil), p.remove...)
		sort.Strings(removePaths)
		for {
			added := false
			for _, path := range removePaths {
				group := groupOf(path)
				if deferred[group] {
					continue
				}
				unit := serviceFor(path)
				if unit == "" {
					continue
				}
				target, ok := want.units[unit]
				if !ok || !deferred[groupOf(target)] {
					continue
				}
				deferred[group] = true
				added = true
			}
			if !added {
				break
			}
		}
		p.install = dropDeferredPaths(p.install, deferred)
		p.remove = dropDeferredPaths(p.remove, deferred)
	}
	reload := len(p.remove) != 0 || len(p.install) != 0
	for group := range p.changed {
		if _, pending := st.Pending[group]; pending {
			continue
		}
		if deferred[group] {
			continue
		}
		reload = true
	}
	// reloadGroups overlaps p.changed for non-pending groups; it still covers
	// a pending group whose unit source path changed.
	for group := range reloadGroups {
		if deferred[group] {
			continue
		}
		reload = true
	}
	for _, group := range keys(p.changed) {
		if deferred[group] {
			continue
		}
		fmt.Fprintf(e.log, "changed %q\n", group)
	}
	// A changed group is not recorded as successful again until all of its
	// units have been started or restarted.
	for _, group := range keys(p.changed) {
		if deferred[group] {
			continue
		}
		if _, ok := want.groups[group]; ok {
			delete(applied, group)
		}
	}
	if err := saveState(statePath, st); err != nil {
		return err
	}
	for _, unit := range keys(all) {
		if _, keep := want.units[unit]; !keep && live[unit].source != "" {
			if deferred[ownedGroup(e.owned, live[unit].source)] {
				continue
			}
			if err := e.actionOrSave("stop", unit, statePath, st); err != nil {
				return err
			}
		}
	}
	if len(p.remove) != 0 || len(p.install) != 0 {
		if err := p.mirror(e.owned, want); err != nil {
			return err
		}
	}
	if reload {
		if err := e.manager.action("daemon-reload"); err != nil {
			return err
		}
		// A generator can skip a malformed Quadlet or resolve a name to a
		// different file. Never start a service on the name alone.
		for _, unit := range keys(want.units) {
			if deferred[groupOf(want.units[unit])] {
				continue
			}
			st, err := e.manager.inspect(unit)
			if err != nil {
				return err
			}
			if st.source != filepath.Join(e.owned, want.units[unit]) {
				return fmt.Errorf("%s was not generated from %q", unit, want.units[unit])
			}
			live[unit] = st
		}
	}
	for group := range applied {
		if deferred[group] {
			continue
		}
		if _, ok := want.groups[group]; !ok {
			delete(applied, group)
		}
	}
	groupOrder, groupUnits := wantGroupUnits(want)
	for _, group := range groupOrder {
		if deferred[group] {
			continue
		}
		units := groupUnits[group]
		tree := want.groups[group]
		if pg, ok := st.Pending[group]; ok {
			for _, unit := range keys(pg.Invocation) {
				liveUnit := live[unit]
				if liveUnit.busy {
					continue
				}
				baseline := pg.Invocation[unit]
				switch {
				case liveUnit.active && liveUnit.invocation != "" && liveUnit.invocation != baseline:
					delete(pg.Invocation, unit)
				case liveUnit.active:
					// systemd coalesces one queued job per unit; a queued-but-not-yet-busy
					// restart may be re-enqueued by a manual tick, worst case one spurious
					// restart after success is recorded (accepted KISS tradeoff).
					if err := e.enqueue("restart", unit, group, statePath, st); err != nil {
						return err
					}
				default:
					if err := e.enqueue("start", unit, group, statePath, st); err != nil {
						return err
					}
				}
			}
			if len(pg.Invocation) == 0 {
				applied[group] = tree
				delete(st.Pending, group)
			}
			continue
		}
		if p.changed[group] {
			pg := pendingGroup{Tree: tree, Invocation: map[string]string{}}
			busy := false
			for _, unit := range units {
				pg.Invocation[unit] = live[unit].invocation
				if live[unit].busy {
					busy = true
				}
			}
			st.Pending[group] = pg
			if err := saveState(statePath, st); err != nil {
				return err
			}
			if busy {
				fmt.Fprintf(e.log, "pending %q busy\n", group)
				continue
			}
			for _, unit := range units {
				verb := "start"
				if live[unit].active {
					verb = "restart"
				}
				if err := e.enqueue(verb, unit, group, statePath, st); err != nil {
					return err
				}
			}
			continue
		}
		// An unchanged group can still have stopped units (crash, manual stop,
		// or an external start). Record pending only for inactive units; busy
		// units are skipped without a record, so a later tick starts them if
		// they end up inactive.
		pending := pendingGroup{Tree: tree, Invocation: map[string]string{}}
		for _, unit := range units {
			if live[unit].busy || live[unit].active {
				continue
			}
			pending.Invocation[unit] = live[unit].invocation
		}
		if len(pending.Invocation) == 0 {
			continue
		}
		st.Pending[group] = pending
		if err := saveState(statePath, st); err != nil {
			return err
		}
		for _, unit := range keys(pending.Invocation) {
			if err := e.enqueue("start", unit, group, statePath, st); err != nil {
				return err
			}
		}
	}
	if len(pullFailures) != 0 || len(pullWaiting) != 0 || len(st.Pending) > 0 {
		st.InvalidLast = ""
		if err := saveState(statePath, st); err != nil {
			return err
		}
		if len(pullFailures) != 0 {
			failedGroups := keys(pullFailures)
			errs := make([]error, 0, len(failedGroups))
			for _, group := range failedGroups {
				errs = append(errs, fmt.Errorf("pull group %q: %w", group, pullFailures[group]))
			}
			fmt.Fprintf(e.log, "sync deferred commit=%.12s pull_failed=%d\n", commit, len(failedGroups))
			return errors.Join(errs...)
		}
		if len(pullWaiting) != 0 {
			fmt.Fprintf(e.log, "sync waiting commit=%.12s waiting=%d\n", commit, len(pullWaiting))
			return nil
		}
		fmt.Fprintf(e.log, "sync pending commit=%.12s pending=%d\n", commit, len(st.Pending))
		return nil
	}
	if commit != last {
		if err := repo.RecordSuccess(commit); err != nil {
			_ = saveState(statePath, st)
			return err
		}
	}
	st.InvalidLast = ""
	if err := saveState(statePath, st); err != nil {
		return err
	}
	fmt.Fprintf(e.log, "sync ok commit=%.12s changed=%d\n", commit, len(p.changed))
	return nil
}

func dropDeferredPaths(paths []string, deferred map[string]bool) []string {
	if len(deferred) == 0 {
		return paths
	}
	out := make([]string, 0, len(paths))
	for _, path := range paths {
		if !deferred[groupOf(path)] {
			out = append(out, path)
		}
	}
	return out
}

func ownedGroup(owned, path string) string {
	if path == "" {
		return ""
	}
	rel, err := filepath.Rel(owned, path)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return ""
	}
	return groupOf(filepath.ToSlash(rel))
}

func (e engine) action(verb, unit string) error {
	fmt.Fprintln(e.log, verb, unit)
	return e.manager.action(verb, unit)
}

func (e engine) actionOrSave(verb, unit, statePath string, st state) error {
	err := e.action(verb, unit)
	if err == nil {
		return nil
	}
	if serr := saveState(statePath, st); serr != nil {
		return fmt.Errorf("%w (also saving state: %v)", err, serr)
	}
	return err
}

func (e engine) enqueue(verb, unit, group, statePath string, st state) error {
	if err := e.action(verb, unit); err != nil {
		delete(st.Pending, group)
		if serr := saveState(statePath, st); serr != nil {
			return fmt.Errorf("%w (also saving state: %v)", err, serr)
		}
		return err
	}
	return nil
}

func wantGroupUnits(want *snapshot) ([]string, map[string][]string) {
	order := make([]string, 0, len(want.groups))
	units := map[string][]string{}
	for _, unit := range keys(want.units) {
		group := groupOf(want.units[unit])
		if _, ok := units[group]; !ok {
			order = append(order, group)
		}
		units[group] = append(units[group], unit)
	}
	return order, units
}

func warnUnreachableState(w io.Writer, group, tree string) {
	fmt.Fprintf(w, "warning: recorded state for group %q points at unreachable commit/tree %.12s; redeploying desired state\n", group, tree)
}
