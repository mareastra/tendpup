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

	"quadletward/internal/config"
	"quadletward/internal/git"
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
		state:   filepath.Join(home, ".local/state/quadletward"),
		owned:   filepath.Join(roots[0], "quadletward"),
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
	last, err := repo.LastSuccess()
	if err != nil {
		return err
	}
	var previous []git.Entry
	switch {
	case last == commit:
		previous = entries
	case last != "":
		// A changed config may select a root that didn't exist in the old
		// commit. Treat it as a first deployment: restart every group.
		previous, err = repo.Entries(last, cfg.Root)
		if err != nil && !errors.Is(err, git.ErrRoot) {
			return err
		}
	}
	p, err := compare(e.owned, want, previous)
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
		if unit == "quadletward.service" {
			return fmt.Errorf("%s is reserved for Quadletward", unit)
		}
		st, err := e.manager.inspect(unit)
		if err != nil {
			return err
		}
		if st.source != "" && (!strings.HasPrefix(st.source, e.owned+"/") || serviceFor(st.source) != unit) {
			return fmt.Errorf("%s conflicts with %q", unit, st.source)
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
	for _, unit := range keys(all) {
		if _, keep := want.units[unit]; !keep && live[unit].source != "" {
			if err := e.action("stop", unit); err != nil {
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
	for _, unit := range keys(want.units) {
		verb := "start"
		if live[unit].active {
			if !p.changed[groupOf(want.units[unit])] {
				continue
			}
			verb = "restart"
		}
		if err := e.action(verb, unit); err != nil {
			return err
		}
	}
	if commit != last {
		if err := repo.RecordSuccess(commit); err != nil {
			return err
		}
	}
	fmt.Fprintf(e.log, "sync ok commit=%.12s changed=%d\n", commit, len(p.changed))
	return nil
}

func (e engine) action(verb, unit string) error {
	fmt.Fprintln(e.log, verb, unit)
	return e.manager.action(verb, unit)
}
