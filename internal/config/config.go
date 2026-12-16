// SPDX-License-Identifier: MPL-2.0
package config

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"unicode"
)

type Config struct {
	Repo string
	Root string
}

func Load(path string) (Config, error) {
	if path == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return Config{}, err
		}
		path = filepath.Join(home, ".config/quadletward/config.json")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return Config{}, err
	}
	var fields map[string]string
	if err := json.Unmarshal(data, &fields); err != nil {
		return Config{}, fmt.Errorf("invalid config JSON: %w", err)
	}
	cfg := Config{Repo: fields["repo"], Root: fields["root"]}
	if len(fields) != 2 || strings.TrimSpace(cfg.Repo) == "" || cfg.Root == "" {
		return Config{}, errors.New("config requires exactly repo and root")
	}
	if strings.IndexFunc(cfg.Repo, unicode.IsControl) >= 0 || strings.HasPrefix(cfg.Repo, "-") {
		return Config{}, errors.New("invalid repository address")
	}
	if !fs.ValidPath(cfg.Root) || strings.IndexFunc(cfg.Root, unicode.IsControl) >= 0 {
		return Config{}, errors.New("root must be a clean repository-relative directory (or .)")
	}
	return cfg, nil
}
