// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"bytes"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"unicode"

	"tendpup/internal/git"
)

type file struct {
	mode fs.FileMode
	data []byte
}

type snapshot struct {
	files  map[string]file   // relative path -> directory or regular file
	groups map[string]string // group -> Git tree ID
	units  map[string]string // service -> relative .container path
	images map[string]string // relative .container path -> Image= value
}

func groupOf(path string) string {
	group, _, _ := strings.Cut(path, "/")
	return group
}

var serviceStem = regexp.MustCompile(`^[a-zA-Z0-9_][a-zA-Z0-9_.:-]*$`)

func serviceFor(path string) string {
	base := filepath.Base(path)
	ext := filepath.Ext(base)
	stem := strings.TrimSuffix(base, ext)
	switch ext {
	case ".container", ".kube":
		return stem + ".service"
	case ".pod", ".network", ".volume", ".image", ".build", ".artifact":
		return stem + "-" + ext[1:] + ".service"
	}
	return ""
}

func isNameOverrideKey(key string) bool {
	switch key {
	case "ServiceName", "Alias":
		return true
	}
	return false
}

// Only plain, filename-named, directly runnable containers are managed. In
// particular, naming overrides and aliases would let a file capture a second
// service outside the ownership checks.
func checkNaming(data []byte, path string) error {
	for len(data) != 0 {
		var line []byte
		line, data, _ = bytes.Cut(data, []byte{'\n'})
		key, _, ok := bytes.Cut(line, []byte{'='})
		if ok && isNameOverrideKey(string(bytes.TrimSpace(key))) {
			return fmt.Errorf("service name overrides are unsupported in %q", path)
		}
	}
	return nil
}

func isDropinDir(name string) bool {
	stem, ok := strings.CutSuffix(filepath.Base(name), ".d")
	return ok && (serviceFor(stem) != "" || serviceFor("."+stem) != "")
}

func load(repo git.Repo, entries []git.Entry) (*snapshot, error) {
	s := &snapshot{
		files:  map[string]file{},
		groups: map[string]string{},
		units:  map[string]string{},
		images: map[string]string{},
	}
	hasContainer := map[string]bool{}
	for _, e := range entries {
		name := e.Path
		group := groupOf(name)
		dir := e.Mode == git.ModeDir
		if strings.IndexFunc(name, unicode.IsControl) >= 0 {
			return nil, fmt.Errorf("unsupported control character in %q", name)
		}
		if dir {
			if isDropinDir(name) {
				return nil, fmt.Errorf("Quadlet drop-ins are unsupported: %q", name)
			}
			if name == group {
				s.groups[group] = e.ID
			}
			s.files[name] = file{mode: fs.ModeDir}
			continue
		}
		var mode fs.FileMode
		switch e.Mode {
		case git.ModeFile:
			mode = 0o644
		case git.ModeExec:
			mode = 0o755
		default:
			return nil, fmt.Errorf("expected a regular file, not Git mode %s: %q", e.Mode, name)
		}
		unit := serviceFor(name)
		if unit != "" {
			if filepath.Ext(name) != ".container" || filepath.Dir(name) != group {
				return nil, fmt.Errorf("unsupported Quadlet %q (expected group/name.container)", name)
			}
			if !serviceStem.MatchString(strings.TrimSuffix(unit, ".service")) || len(unit) > 255 {
				return nil, fmt.Errorf("invalid service filename %q", name)
			}
			if prior, ok := s.units[unit]; ok {
				return nil, fmt.Errorf("%s collision: %q and %q", unit, prior, name)
			}
			s.units[unit] = name
			hasContainer[group] = true
		}
		if name == group {
			continue // Ordinary root-level files (e.g. README.md) are not deployed.
		}
		data, err := repo.Blob(e.ID)
		if err != nil {
			return nil, err
		}
		if unit != "" {
			if err := checkNaming(data, name); err != nil {
				return nil, err
			}
			if err := checkContainer(data, name); err != nil {
				return nil, err
			}
			cfg, err := parseContainer(data)
			if err != nil {
				return nil, fmt.Errorf("%s: %w", name, err)
			}
			if cfg.image != "" && !cfg.pullNever {
				s.images[name] = cfg.image
			}
		}
		s.files[name] = file{mode: mode, data: data}
	}
	for _, group := range keys(s.groups) {
		if !hasContainer[group] {
			return nil, fmt.Errorf("group %q has no direct .container file", group)
		}
	}
	return s, nil
}

type containerConfig struct {
	image     string
	pullNever bool
}

func parseContainer(data []byte) (containerConfig, error) {
	var cfg containerConfig
	section := ""
	for _, line := range logicalLines(data) {
		line = strings.TrimSpace(line)
		if line == "" || line[0] == '#' || line[0] == ';' {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			section = strings.ToLower(strings.TrimSpace(line[1 : len(line)-1]))
			continue
		}
		if section != "container" {
			continue
		}
		key, raw, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		switch strings.ToLower(scalar(key)) {
		case "image":
			value := scalar(raw)
			if value == "" {
				return containerConfig{}, errors.New("empty Image= value")
			}
			cfg.image = value
		case "pull":
			cfg.pullNever = strings.EqualFold(scalar(raw), "never")
		}
	}
	return cfg, nil
}

func groupImages(want *snapshot, group string) []string {
	seen := map[string]bool{}
	for path, image := range want.images {
		if image != "" && groupOf(path) == group {
			seen[image] = true
		}
	}
	return keys(seen)
}

func groupHasContainerInstall(p *plan, group string) bool {
	for _, name := range p.install {
		if groupOf(name) == group && filepath.Dir(name) == group && filepath.Ext(name) == ".container" {
			return true
		}
	}
	return false
}

func keys[V any](m map[string]V) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

type plan struct {
	remove  []string
	install []string
	changed map[string]bool
	units   map[string]bool // names found on disk or at the previous commit
}

func groupIDs(entries []git.Entry) map[string]string {
	out := map[string]string{}
	for _, e := range entries {
		if groupOf(e.Path) == e.Path && e.Mode == git.ModeDir {
			out[e.Path] = e.ID
		}
	}
	return out
}

func isSpecialEntry(d fs.DirEntry) bool {
	return d.Type()&^fs.ModeDir != 0
}

func compare(root string, want *snapshot, previous []git.Entry, applied map[string]string) (*plan, error) {
	p := &plan{changed: map[string]bool{}, units: map[string]bool{}}
	for _, e := range previous {
		if filepath.Ext(e.Path) == ".container" && filepath.Dir(e.Path) == groupOf(e.Path) && e.Mode != git.ModeDir {
			unit := serviceFor(e.Path)
			if len(unit) <= 255 && serviceStem.MatchString(strings.TrimSuffix(unit, ".service")) {
				p.units[unit] = true
			}
		}
	}
	for group, id := range want.groups {
		if applied[group] != id {
			p.changed[group] = true
		}
	}
	for group := range applied {
		if _, ok := want.groups[group]; !ok {
			p.changed[group] = true
		}
	}
	matches := map[string]bool{}
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if path == root && errors.Is(err, fs.ErrNotExist) {
			return nil
		}
		if err != nil {
			return err
		}
		if path == root {
			if !d.IsDir() {
				return fmt.Errorf("owned root is not a directory: %s", root)
			}
			return nil
		}
		name, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		if !d.IsDir() && filepath.Ext(name) == ".container" {
			unit := serviceFor(name)
			if len(unit) <= 255 && serviceStem.MatchString(strings.TrimSuffix(unit, ".service")) {
				p.units[unit] = true
			}
		}
		f, ok := want.files[name]
		if !ok || f.mode.IsDir() != d.IsDir() || isSpecialEntry(d) {
			p.remove = append(p.remove, name)
			p.changed[groupOf(name)] = true
			return nil // WalkDir never follows a symlink.
		}
		if d.IsDir() {
			matches[name] = true
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		if info.Mode() == f.mode && info.Size() == int64(len(f.data)) {
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			matches[name] = bytes.Equal(data, f.data)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	for _, name := range keys(want.files) {
		if !matches[name] {
			p.install = append(p.install, name)
			p.changed[groupOf(name)] = true
		}
	}
	return p, nil
}

func (p *plan) mirror(root string, want *snapshot) error {
	// WalkDir listed parents before children; remove children first, without
	// following links or recursively deleting any unexamined directory.
	for i := len(p.remove) - 1; i >= 0; i-- {
		if err := os.Remove(filepath.Join(root, p.remove[i])); err != nil {
			return err
		}
	}
	if err := os.MkdirAll(root, 0o755); err != nil {
		return err
	}
	for _, name := range p.install {
		path := filepath.Join(root, name)
		f := want.files[name]
		if f.mode.IsDir() {
			if err := os.Mkdir(path, 0o755); err != nil {
				return err
			}
		} else if err := replace(path, f); err != nil {
			return err
		}
	}
	return nil
}

func replace(path string, f file) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".tendpup-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(f.data)
	if err == nil {
		err = tmp.Chmod(f.mode)
	}
	if cerr := tmp.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}
