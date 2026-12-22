// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"

	"tendpup/internal/git"
)

type pendingGroup struct {
	Tree       string            `json:"tree"`
	Invocation map[string]string `json:"invocation"`
}

type state struct {
	Groups      map[string]string       `json:"groups,omitempty"`
	Pending     map[string]pendingGroup `json:"pending,omitempty"`
	InvalidLast string                  `json:"invalid_last,omitempty"`
	malformed   map[string]string
}

func loadState(path string) (state, bool, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return state{Groups: map[string]string{}, Pending: map[string]pendingGroup{}}, false, nil
	}
	if err != nil {
		return state{}, false, err
	}
	var st state
	if err := json.Unmarshal(data, &st); err != nil {
		return state{}, false, fmt.Errorf("invalid state file %q: %w", path, err)
	}
	if st.Groups == nil {
		st.Groups = map[string]string{}
	}
	if st.Pending == nil {
		st.Pending = map[string]pendingGroup{}
	}
	for group, id := range st.Groups {
		if !git.ValidObjectID(id) {
			if st.malformed == nil {
				st.malformed = map[string]string{}
			}
			st.malformed[group] = id
			delete(st.Groups, group)
		}
	}
	return st, true, nil
}

func saveState(path string, st state) error {
	if st.Groups == nil {
		st.Groups = map[string]string{}
	}
	if st.Pending == nil {
		st.Pending = map[string]pendingGroup{}
	}
	data, err := json.Marshal(st)
	if err != nil {
		return err
	}
	data = append(data, '\n')
	if err := replace(path, file{mode: 0o600, data: data}); err != nil {
		return fmt.Errorf("save state: %w", err)
	}
	return nil
}
