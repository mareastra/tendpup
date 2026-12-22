// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
)

const (
	pullMissing   = "missing"
	pullRunning   = "running"
	pullSucceeded = "succeeded"
	pullFailed    = "failed"
)

type pullObservation struct {
	state  string
	detail string
}

// pullKey ties a pull to both the commit and the image, so a new commit
// retries even when the image tag is unchanged.
func pullKey(commit, image string) string {
	sum := sha256.Sum256([]byte(commit + "\x00" + image))
	return hex.EncodeToString(sum[:16])
}

func pullUnit(key string) string {
	return "tendpup-pull-" + key + ".service"
}

func pullMarkerPath(state, commit, key string) string {
	return filepath.Join(state, "pulls", commit, key+".ready")
}

func pullMarkerExists(state, commit, key string) (bool, error) {
	_, err := os.Stat(pullMarkerPath(state, commit, key))
	if err == nil {
		return true, nil
	}
	if errors.Is(err, fs.ErrNotExist) {
		return false, nil
	}
	return false, err
}

func writePullMarker(state, commit, key, image string) error {
	path := pullMarkerPath(state, commit, key)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	data := []byte(image + "\n" + commit + "\n")
	if err := replace(path, file{mode: 0o600, data: data}); err != nil {
		return fmt.Errorf("write pull marker: %w", err)
	}
	return nil
}

func prunePullMarkers(state, commit string) error {
	dir := filepath.Join(state, "pulls")
	entries, err := os.ReadDir(dir)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("prune pull markers: %w", err)
	}
	for _, entry := range entries {
		if entry.Name() == commit {
			continue
		}
		if err := os.RemoveAll(filepath.Join(dir, entry.Name())); err != nil {
			return fmt.Errorf("prune pull markers: %w", err)
		}
	}
	return nil
}
