package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
)

// ghRelease is the part of a GitHub release that the security scan reads.
type ghRelease struct {
	Tag        string `json:"tag_name"`
	Body       string `json:"body"`
	Prerelease bool   `json:"prerelease"`
	Draft      bool   `json:"draft"`
	Published  string `json:"published_at"`
}

// releaseSource gives the releases of one GitHub repository.
type releaseSource interface {
	Releases(ctx context.Context, owner, repo string) ([]ghRelease, error)
}

// githubNotesRe reads owner and repo from the `notes` URL of the config. Other hosts
// (MariaDB, MongoDB) have no release API here: the scan skips them.
var githubNotesRe = regexp.MustCompile(`^https://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/releases`)

func githubRepoOf(notesURL string) (owner, repo string, ok bool) {
	m := githubNotesRe.FindStringSubmatch(notesURL)
	if m == nil {
		return "", "", false
	}
	return m[1], m[2], true
}

// securityRe finds the words that a security release uses. A false positive costs one
// message. A miss costs more, so the list is wide.
var securityRe = regexp.MustCompile(`(?i)CVE-\d{4}-\d+|GHSA-[0-9a-z-]+|vulnerab\w*|\bsecurity\b|\bRCE\b`)

// securityIn returns the first security word of a text, or "".
func securityIn(text string) string {
	m := securityRe.FindString(text)
	return clip(m, 40)
}

// bareVersion turns a GitHub tag ("v3.4.3") into a version with no prefix and no suffix, so
// it compares with the pin whatever the image variant is ("3.4.3-cuda", "v0.11.0-omnibus").
// A pre-release tag ("v1.0.0-rc1") is not a release: ok is false.
func bareVersion(tag string) (version, bool) {
	v, ok := parseVersion(tag)
	if !ok || v.Suffix != "" {
		return version{}, false
	}
	v.Prefix = ""
	return v, true
}

// scanSecurity reads every release after the pin, up to and including the safe version, not
// only the newest one: a fix in an old release of the range must not be lost. It returns a
// short text like "v3.4.3 (RCE)", or "" if no release has a security word.
func scanSecurity(ctx context.Context, src releaseSource, notesURL string, pin, safe version) (string, error) {
	owner, repo, ok := githubRepoOf(notesURL)
	if !ok {
		return "", nil
	}
	releases, err := src.Releases(ctx, owner, repo)
	if err != nil {
		return "", err
	}
	lo, hi := pin, safe
	lo.Prefix, lo.Suffix, hi.Prefix, hi.Suffix = "", "", "", ""
	var hits []string
	for _, r := range releases {
		if r.Draft || r.Prerelease {
			continue
		}
		v, ok := bareVersion(r.Tag)
		if !ok || !v.sameShape(lo) || !v.newerThan(lo) || v.newerThan(hi) {
			continue
		}
		if word := securityIn(r.Body); word != "" {
			hits = append(hits, r.Tag+" ("+word+")")
		}
	}
	return strings.Join(hits, ", "), nil
}

// httpReleases reads the public GitHub API with no credential. It asks once for each
// repository in a run (the cache): GitHub allows 60 anonymous requests an hour.
type httpReleases struct {
	http    *http.Client
	baseURL string // test override; empty = https://api.github.com
	cache   map[string][]ghRelease
	failed  map[string]error
}

func newHTTPReleases(c *http.Client) *httpReleases {
	return &httpReleases{http: c, cache: map[string][]ghRelease{}, failed: map[string]error{}}
}

func (h *httpReleases) Releases(ctx context.Context, owner, repo string) ([]ghRelease, error) {
	key := owner + "/" + repo
	if r, ok := h.cache[key]; ok {
		return r, nil
	}
	if err := h.failed[key]; err != nil {
		return nil, err
	}
	base := h.baseURL
	if base == "" {
		base = "https://api.github.com"
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+"/repos/"+key+"/releases?per_page=100", nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	resp, err := h.http.Do(req)
	if err != nil {
		h.failed[key] = err
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		err := fmt.Errorf("github releases %s: HTTP %d", key, resp.StatusCode)
		h.failed[key] = err
		return nil, err
	}
	var list []ghRelease
	if err := json.NewDecoder(io.LimitReader(resp.Body, 16<<20)).Decode(&list); err != nil {
		err = fmt.Errorf("github releases %s unreadable: %w", key, err)
		h.failed[key] = err
		return nil, err
	}
	h.cache[key] = list
	return list, nil
}
