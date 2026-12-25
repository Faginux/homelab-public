package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"time"
)

// notBreakingRe matches the words that say the opposite. They go away before the search.
// It stays on one line: "Any" at the end of one line and "Breaking" on the next are not a pair.
var notBreakingRe = regexp.MustCompile(`(?i)\b(no|without|zero|any)[ \t]+breaking([ \t]+changes?)?|\bnon-breaking\b`)

// fixVerbRe matches the verb "to break" in a line about a fix ("Disable breaking popup").
// A line with "breaking change" never gets this exemption.
var (
	fixVerbRe        = regexp.MustCompile(`(?i)\b(disabl|avoid|prevent|stop|fix)(e|es|ed|s|ing)?[ \t]+breaking\b`)
	breakingChangeRe = regexp.MustCompile(`(?i)\bbreaking[ \t]+changes?\b`)
)

// breakingIn returns the first words of a text that ask for a person, or "".
func breakingIn(text string) string {
	lines := strings.Split(notBreakingRe.ReplaceAllString(text, " "), "\n")
	for i, line := range lines {
		if !breakingChangeRe.MatchString(line) {
			lines[i] = fixVerbRe.ReplaceAllString(line, " ")
		}
	}
	return breakingRe.FindString(strings.Join(lines, "\n"))
}

// advisoryRe finds the ID of a published vulnerability. Only an ID makes the wait shorter,
// so it comes before a word such as "Security", which many releases have as a title.
var advisoryRe = regexp.MustCompile(`(?i)CVE-\d{4}-\d+|GHSA(-[0-9a-z]{4}){3}`)

func advisoryOrWord(text string) string {
	if id := advisoryRe.FindString(text); id != "" {
		return id
	}
	return securityIn(text)
}

// breakingRe finds the words of a release that needs a person. A false positive makes the
// update wait. A miss can break a service, so the list is wide.
var breakingRe = regexp.MustCompile(`(?i)\bbreaking\b|\bbackwards?[- ]incompatib\w*|\bincompatible\b|\bnot (backwards?[- ])?compatible\b|` +
	`\bmigrations? (is |are )?(required|needed|necessary)\b|\b(manual|manually) (step|action|intervention|migrat|updat|upgrad|chang|run|edit|delet|remov)\w*|` +
	`\b(action|intervention) (is )?(required|needed)\b|\bmust (be )?(chang|updat|migrat|set|run|renam|remov|recreat)\w*|` +
	`\b(before|prior to) (you )?(upgrad|updat)\w*|\b(can ?not|can't|unable to) (be )?(downgrad|roll(ed)? back)\w*|\bdowngrad\w* (is )?not (possible|supported)\b`)

// releaseAnswer is the output of -release: facts about each release after From, up to and
// including To. It holds data only: the text of the notes never goes out.
type releaseAnswer struct {
	Repo       string   `json:"repo"`
	From       string   `json:"from"`
	To         string   `json:"to"`
	Found      bool     `json:"found"`      // the release To exists and is not a draft
	Prerelease bool     `json:"prerelease"` // the release To is a pre-release
	Published  string   `json:"published"`  // time of the release To, RFC 3339
	Releases   []string `json:"releases"`   // tags in the range
	Breaking   []string `json:"breaking"`   // "v3.4.3 (breaking)"
	Security   []string `json:"security"`   // "v3.4.3 (CVE-2026-1)"
	EmptyNotes []string `json:"empty_notes"`
	Error      string   `json:"error,omitempty"`
}

// readRelease collects the facts for one update. It decides nothing: the caller decides.
func readRelease(ctx context.Context, src releaseSource, notesURL, from, to string) (releaseAnswer, error) {
	ans := releaseAnswer{From: from, To: to, Releases: []string{}, Breaking: []string{}, Security: []string{}, EmptyNotes: []string{}}
	owner, repo, ok := githubRepoOf(notesURL)
	if !ok {
		return ans, fmt.Errorf("%q is not the releases page of a GitHub repository", notesURL)
	}
	ans.Repo = owner + "/" + repo
	lo, okLo := parseVersion(from)
	hi, okHi := parseVersion(to)
	if !okLo || !okHi {
		return ans, fmt.Errorf("%q or %q is not a version", from, to)
	}
	// The image variant ("-full") and the "v" are not part of the comparison.
	lo.Prefix, lo.Suffix, hi.Prefix, hi.Suffix = "", "", "", ""
	if !hi.sameShape(lo) || !hi.newerThan(lo) {
		return ans, fmt.Errorf("%s is not newer than %s", to, from)
	}
	releases, err := src.Releases(ctx, owner, repo)
	if err != nil {
		return ans, err
	}
	reachesFrom := false
	for _, r := range releases {
		v, ok := bareVersion(r.Tag)
		if r.Draft || !ok || !v.sameShape(lo) {
			continue
		}
		if !v.newerThan(lo) {
			reachesFrom = true
			continue
		}
		if v.newerThan(hi) {
			continue
		}
		isTarget := !hi.newerThan(v)
		if isTarget {
			ans.Found, ans.Prerelease, ans.Published = true, r.Prerelease, r.Published
		} else if r.Prerelease {
			continue
		}
		ans.Releases = append(ans.Releases, r.Tag)
		if strings.TrimSpace(r.Body) == "" {
			ans.EmptyNotes = append(ans.EmptyNotes, r.Tag)
		}
		if word := breakingIn(r.Body); word != "" {
			ans.Breaking = append(ans.Breaking, r.Tag+" ("+clip(word, 40)+")")
		}
		if word := advisoryOrWord(r.Body); word != "" {
			ans.Security = append(ans.Security, r.Tag+" ("+word+")")
		}
	}
	if !reachesFrom {
		// GitHub gives one page. Without a release at or before From, the range can have a hole.
		return ans, errors.New("the list of releases does not reach the current version")
	}
	return ans, nil
}

// releaseErr is the whole run of -release <notes URL> <from> <to>. It sends no message and
// reads no secret. An error is in the JSON and also in the exit code.
func releaseErr(w io.Writer, src releaseSource, args []string) error {
	if len(args) != 3 {
		return errors.New("-release needs: <GitHub releases URL> <current version> <new version>")
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	ans, err := readRelease(ctx, src, args[0], args[1], args[2])
	if err != nil {
		ans.Error = err.Error()
	}
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	if encErr := enc.Encode(ans); encErr != nil {
		return encErr
	}
	return err
}

func newReleaseClient() releaseSource {
	return newHTTPReleases(&http.Client{Timeout: 30 * time.Second})
}
