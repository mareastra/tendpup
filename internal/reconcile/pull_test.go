// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestPullKey(t *testing.T) {
	commit := strings.Repeat("a", 40)
	key := pullKey(commit, "localhost/app:v1")
	if len(key) != 32 || strings.Trim(key, "0123456789abcdef") != "" {
		t.Fatalf("pullKey = %q, want 32 hex chars", key)
	}
	if again := pullKey(commit, "localhost/app:v1"); again != key {
		t.Fatalf("pullKey not stable: %q != %q", again, key)
	}
	if other := pullKey(strings.Repeat("b", 40), "localhost/app:v1"); other == key {
		t.Fatal("pullKey ignored commit change")
	}
	if other := pullKey(commit, "localhost/app:v2"); other == key {
		t.Fatal("pullKey ignored image change")
	}
	if pullKey("a", "bc") == pullKey("ab", "c") {
		t.Fatal("pullKey delimiter collision")
	}
	if unit := pullUnit(key); unit != "tendpup-pull-"+key+".service" {
		t.Fatalf("pullUnit = %q", unit)
	}
}

func TestPullMarkersAndPrune(t *testing.T) {
	state := t.TempDir()
	commit := strings.Repeat("a", 40)
	other := strings.Repeat("b", 40)
	image := "localhost/app:v1"
	key := pullKey(commit, image)

	if exists, err := pullMarkerExists(state, commit, key); err != nil || exists {
		t.Fatalf("initial marker = %v, %v", exists, err)
	}
	if err := prunePullMarkers(state, commit); err != nil {
		t.Fatalf("prune missing pulls dir: %v", err)
	}
	if err := writePullMarker(state, commit, key, image); err != nil {
		t.Fatal(err)
	}
	if exists, err := pullMarkerExists(state, commit, key); err != nil || !exists {
		t.Fatalf("written marker = %v, %v", exists, err)
	}
	path := pullMarkerPath(state, commit, key)
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if want := image + "\n" + commit + "\n"; string(data) != want {
		t.Fatalf("marker content = %q, want %q", data, want)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("marker mode = %o, want 600", info.Mode().Perm())
	}
	dirInfo, err := os.Stat(filepath.Dir(path))
	if err != nil {
		t.Fatal(err)
	}
	if dirInfo.Mode().Perm() != 0o700 {
		t.Fatalf("marker dir mode = %o, want 700", dirInfo.Mode().Perm())
	}

	otherKey := pullKey(other, image)
	if err := writePullMarker(state, other, otherKey, image); err != nil {
		t.Fatal(err)
	}
	if err := prunePullMarkers(state, commit); err != nil {
		t.Fatal(err)
	}
	if exists, err := pullMarkerExists(state, commit, key); err != nil || !exists {
		t.Fatalf("current commit marker removed: %v, %v", exists, err)
	}
	if exists, err := pullMarkerExists(state, other, otherKey); err != nil || exists {
		t.Fatalf("other commit marker survived: %v, %v", exists, err)
	}
	if _, err := os.Stat(filepath.Join(state, "pulls", other)); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("other commit dir survived: %v", err)
	}
}
