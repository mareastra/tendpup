// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"slices"
	"testing"
)

func TestContainerImageParsing(t *testing.T) {
	for _, tc := range []struct {
		name, data, want string
	}{
		{"basic", "[Container]\nImage=localhost/test\n", "localhost/test"},
		{"quoted", "[Container]\nImage=\"localhost/test\"\n", "localhost/test"},
		{"whitespace", "[Container]\n  Image =  localhost/test  \n", "localhost/test"},
		{"lowercase", "[Container]\nimage=localhost/test\n", "localhost/test"},
		{"other sections", "[Unit]\nImage=wrong\n[Container]\nImage=right\n[Service]\nImage=wrong2\n", "right"},
		{"comments", "# Image=wrong\n[Container]\n; Image=wrong\nImage=right\n", "right"},
		{"digest", "[Container]\nImage=registry.example/app@sha256:deadbeef\n", "registry.example/app@sha256:deadbeef"},
		{"last wins", "[Container]\nImage=first\nImage=second\n", "second"},
		{"continuation", "[Container]\nImage=localhost/\\\ntest\n", "localhost/test"},
		{"crlf", "[Container]\r\nImage=localhost/test\r\n", "localhost/test"},
		{"section case", "[CONTAINER]\nImage=localhost/test\n", "localhost/test"},
		{"dash image", "[Container]\nImage=--evil\n", "--evil"},
		{"pull never", "[Container]\nImage=localhost/test\nPull=never\n", "localhost/test"},
		{"missing", "[Container]\nContainerName=app\n", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg, err := parseContainer([]byte(tc.data))
			if err != nil {
				t.Fatalf("parseContainer error: %v", err)
			}
			if got := cfg.image; got != tc.want {
				t.Fatalf("parseContainer image = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestContainerImageEmptyIsError(t *testing.T) {
	for _, data := range []string{
		"[Container]\nImage=\n",
		"[Container]\nImage=\"\"\n",
		"[Container]\nImage=valid\nImage=\n",
	} {
		if _, err := parseContainer([]byte(data)); err == nil {
			t.Fatalf("parseContainer(%q) accepted empty Image=", data)
		}
	}
}

func TestGroupImages(t *testing.T) {
	want := &snapshot{images: map[string]string{
		"app/b.container":   "localhost/b",
		"app/a.container":   "localhost/a",
		"app/c.container":   "localhost/a",
		"other/d.container": "localhost/other",
	}}
	if got, expected := groupImages(want, "app"), []string{"localhost/a", "localhost/b"}; !slices.Equal(got, expected) {
		t.Fatalf("groupImages(app) = %q, want %q", got, expected)
	}
	if got := groupImages(want, "missing"); len(got) != 0 {
		t.Fatalf("groupImages(missing) = %q, want empty", got)
	}
}
