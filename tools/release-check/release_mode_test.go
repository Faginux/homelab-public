package main

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
)

func TestReleaseMode(t *testing.T) {
	const url = "https://github.com/a/app/releases"
	src := func(list ...ghRelease) *fakeReleases {
		return &fakeReleases{list: map[string][]ghRelease{"a/app": list}}
	}
	base := ghRelease{Tag: "v1.2.0", Body: "first"}
	tests := []struct {
		name     string
		src      *fakeReleases
		from, to string
		wantErr  bool
		check    func(releaseAnswer) bool
	}{
		{"clean patch", src(ghRelease{Tag: "v1.2.1", Body: "Fix a bug. No breaking changes.", Published: "2026-12-01T00:00:00Z"}, base), "1.2.0-full", "1.2.1-full", false,
			func(a releaseAnswer) bool {
				return a.Found && !a.Prerelease && len(a.Breaking) == 0 && len(a.Security) == 0 && a.Published != ""
			}},
		{"breaking in the middle of the range", src(ghRelease{Tag: "v1.2.3", Body: "ok"}, ghRelease{Tag: "v1.2.2", Body: "BREAKING: new path"}, base), "v1.2.0", "v1.2.3", false,
			func(a releaseAnswer) bool {
				return len(a.Releases) == 2 && len(a.Breaking) == 1 && strings.HasPrefix(a.Breaking[0], "v1.2.2")
			}},
		{"newer releases do not count", src(ghRelease{Tag: "v1.2.2", Body: "breaking"}, ghRelease{Tag: "v1.2.1", Body: "ok"}, base), "v1.2.0", "v1.2.1", false,
			func(a releaseAnswer) bool { return len(a.Breaking) == 0 && len(a.Releases) == 1 }},
		{"pre-release", src(ghRelease{Tag: "v1.2.1", Body: "ok", Prerelease: true}, base), "v1.2.0", "v1.2.1", false,
			func(a releaseAnswer) bool { return a.Found && a.Prerelease }},
		{"no release", src(ghRelease{Tag: "v1.2.2", Body: "ok"}, base), "v1.2.0", "v1.2.1", false,
			func(a releaseAnswer) bool { return !a.Found }},
		{"empty notes and security", src(ghRelease{Tag: "v1.2.2", Body: " "}, ghRelease{Tag: "v1.2.1", Body: "Fixes CVE-2026-1234"}, base), "v1.2.0", "v1.2.2", false,
			func(a releaseAnswer) bool { return len(a.EmptyNotes) == 1 && len(a.Security) == 1 }},
		{"the ID of an advisory comes before the title", src(ghRelease{Tag: "v1.2.1", Body: "### Security\n- fix GHSA-g9pp-m4jq-g5jr"}, base), "v1.2.0", "v1.2.1", false,
			func(a releaseAnswer) bool {
				return len(a.Security) == 1 && strings.Contains(a.Security[0], "GHSA-g9pp-m4jq-g5jr")
			}},
		{"list does not reach the current version", src(ghRelease{Tag: "v1.2.9", Body: "ok"}), "v1.2.0", "v1.2.9", true, func(a releaseAnswer) bool { return a.Error != "" }},
		{"downgrade", src(base), "v1.2.0", "v1.1.0", true, func(a releaseAnswer) bool { return a.Error != "" }},
		{"not a version", src(base), "master", "v1.2.1", true, func(a releaseAnswer) bool { return a.Error != "" }},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var out bytes.Buffer
			err := releaseErr(&out, tt.src, []string{url, tt.from, tt.to})
			if (err != nil) != tt.wantErr {
				t.Fatalf("error = %v, want error %v", err, tt.wantErr)
			}
			var ans releaseAnswer
			if err := json.Unmarshal(out.Bytes(), &ans); err != nil {
				t.Fatal(err)
			}
			if !tt.check(ans) {
				t.Errorf("unexpected answer: %+v", ans)
			}
		})
	}
	if err := releaseErr(&bytes.Buffer{}, src(base), []string{"https://example.org/x", "1.0.0", "1.0.1"}); err == nil {
		t.Error("a page that is not on GitHub must give an error")
	}
}

func TestBreakingWords(t *testing.T) {
	yes := []string{"Breaking change: x", "A database migration is required", "Manual steps are necessary", "Action required", "the config must be changed",
		"Before upgrading, stop the app", "You cannot downgrade", "This is not backward compatible", "Before you update, read this", "### Breaking", "This fix is a breaking change",
		"Bug fixes\n\nBreaking changes:\n- x", "### Fixes\r\n### Breaking\r\n- x", "Does it change any\nBreaking: yes", "Prevent breaking changes of the API: edit the file"}
	no := []string{"No breaking changes", "This release has no breaking change.", "a non-breaking fix", "Fix the migration test", "groundbreaking", "79154ab Disable breaking Local Network Access Checks popup", "Avoid breaking the cache", "Update the manual"}
	hit := func(s string) bool { return breakingIn(s) != "" }
	for _, s := range yes {
		if !hit(s) {
			t.Errorf("missed: %q", s)
		}
	}
	for _, s := range no {
		if hit(s) {
			t.Errorf("false positive: %q", s)
		}
	}
}

func TestNewestPatch(t *testing.T) {
	pin, _ := parseVersion("3.5.2-full")
	tags := []string{"3.5.3-full", "3.5.10-full", "3.5.11", "3.6.0-full", "4.0.0-full", "3.5.12-rc1"}
	if got := newestPatch(pin, tags); got == nil || got.String() != "3.5.10-full" {
		t.Errorf("newestPatch = %v, want 3.5.10-full", got)
	}
	if got := newestPatch(pin, []string{"3.6.0-full"}); got != nil {
		t.Errorf("newestPatch = %v, want none", got)
	}
}
