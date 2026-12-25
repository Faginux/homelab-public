package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
)

// jsonFinding is one image in the output of -json. It holds data only: no command, no secret.
type jsonFinding struct {
	Name      string `json:"name"`
	Places    string `json:"places"`
	Pin       string `json:"pin"`
	Safe      string `json:"safe,omitempty"`
	Patch     string `json:"patch,omitempty"`
	Major     string `json:"major,omitempty"`
	NewDigest string `json:"new_digest,omitempty"`
	Security  string `json:"security,omitempty"`
	Notes     string `json:"notes,omitempty"`
	NotesErr  string `json:"notes_error,omitempty"`
	Error     string `json:"error,omitempty"`
}

// writeJSON prints the findings that have news, sorted by key. An image with no news is not
// in the list. The array is empty ([]) when nothing is new.
func writeJSON(w io.Writer, findings []finding) error {
	out := []jsonFinding{}
	for _, f := range sortedFindings(findings) {
		if f.empty() {
			continue
		}
		out = append(out, jsonFinding{
			Name: f.Name, Places: f.Places, Pin: f.Pin, Safe: f.Safe, Patch: f.Patch, Major: f.Major,
			NewDigest: f.NewDigest, Security: f.Security, Notes: f.Notes, NotesErr: f.NotesErr, Error: f.Err,
		})
	}
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	return enc.Encode(out)
}

// jsonErr is the whole run of -json: it reads the compose files and the registries, prints
// the findings to stdout and the log to stderr. It sends no message and saves no state.
func jsonErr(repo, cfgPath, only string) error {
	cfg, err := loadConfig(cfgPath)
	if err != nil {
		return err
	}
	httpClient := &http.Client{Timeout: 30 * time.Second}
	logf := func(format string, args ...any) {
		_, _ = os.Stderr.WriteString(sprintfLine(format, args...))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Minute)
	defer cancel()
	if only != "" {
		cfg.only = strings.Split(only, ",")
	}
	findings, err := scanAndEvaluate(ctx, os.DirFS(repo), cfg, newHTTPRegistry(httpClient), newHTTPReleases(httpClient), logf)
	if err != nil {
		return err
	}
	return writeJSON(os.Stdout, findings)
}
