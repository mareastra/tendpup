// SPDX-License-Identifier: MPL-2.0
// Package reconcile mirrors workload groups and drives their user services.
package reconcile

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"tendpup/internal/config"
	"tendpup/internal/git"
)

type engine struct {
	state   string
	owned   string
	search  []string
	manager manager
	log     io.Writer
}

func Sync(cfg config.Config, log io.Writer) error {
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	roots := quadletRoots(home)
	e := engine{
		state:   filepath.Join(home, ".local/state/tendpup"),
		owned:   filepath.Join(roots[0], "tendpup"),
		search:  roots,
		manager: systemd{},
		log:     log,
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
	reload := len(p.changed) != 0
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
			reload = true
			p.changed[groupOf(path)] = true
		}
		live[unit] = st
	}
	for _, group := range keys(p.changed) {
		fmt.Fprintf(e.log, "changed %q\n", group)
	}
	// A changed group is not recorded as successful again until all of its
	// units have been started or restarted.
	for _, group := range keys(p.changed) {
		if _, ok := want.groups[group]; ok {
			delete(applied, group)
		}
	}
	if err := saveState(statePath, st); err != nil {
		return err
	}
	for _, unit := range keys(all) {
		if _, keep := want.units[unit]; !keep && live[unit].source != "" {
			if err := e.actionOrSave("stop", unit, statePath, st); err != nil {
				return err
			}
		}
	}
	if err := p.mirror(e.owned, want); err != nil {
		return err
	}
	if reload {
		if err := e.manager.action("daemon-reload"); err != nil {
			return err
		}
		// A generator can skip a malformed Quadlet or resolve a name to a
		// different file. Never start a service on the name alone.
		for _, unit := range keys(want.units) {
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
		if _, ok := want.groups[group]; !ok {
			delete(applied, group)
		}
	}
	groupUnits := map[string]int{}
	for _, path := range want.units {
		groupUnits[groupOf(path)]++
	}
	for _, unit := range keys(want.units) {
		group := groupOf(want.units[unit])
		verb := "start"
		if live[unit].active {
			if !p.changed[group] {
				markGroupDone(groupUnits, applied, want.groups, group)
				continue
			}
			verb = "restart"
		}
		if err := e.actionOrSave(verb, unit, statePath, st); err != nil {
			return err
		}
		markGroupDone(groupUnits, applied, want.groups, group)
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

func markGroupDone(groupUnits map[string]int, applied, wantGroups map[string]string, group string) {
	groupUnits[group]--
	if groupUnits[group] == 0 {
		applied[group] = wantGroups[group]
	}
}

func warnUnreachableState(w io.Writer, group, tree string) {
	fmt.Fprintf(w, "warning: recorded state for group %q points at unreachable commit/tree %.12s; redeploying desired state\n", group, tree)
}
