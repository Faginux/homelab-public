package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"time"
)

// pairResult is the output of -pair. It holds data only: no command, no secret.
type pairResult struct {
	Verdict   string `json:"verdict"` // PASSA, BLOCCA or ERRORE
	Detail    string `json:"detail"`
	Current   string `json:"current"`
	Candidate string `json:"candidate"`
}

// scanPair judges one pair of digests. The daily round sees only the floating tags that Komodo
// polls. This mode also covers a pinned image, and it always scans the exact digest that the
// caller wants to deploy. It reads no secret, sends no message and saves no state.
func scanPair(ctx context.Context, sc scanner, current, candidateRef string) (pairResult, error) {
	res := pairResult{Current: current, Candidate: candidateRef, Verdict: verdictError}
	curRepo, curDigest, err := splitDigestRef(current)
	if err != nil {
		return res, fmt.Errorf("current: %w", err)
	}
	candRepo, candDigest, err := splitDigestRef(candidateRef)
	if err != nil {
		return res, fmt.Errorf("candidate: %w", err)
	}
	if curRepo != candRepo {
		return res, fmt.Errorf("two different repositories: %s and %s", curRepo, candRepo)
	}
	if curDigest == candDigest {
		return res, errors.New("the two digests are equal")
	}
	res.Current, res.Candidate = curRepo+"@"+curDigest, candRepo+"@"+candDigest
	if err := sc.UpdateDB(ctx); err != nil {
		return res, err
	}
	out := evaluateAll(ctx, sc, []candidate{{Current: res.Current, Candidate: res.Candidate}})[0]
	res.Verdict, res.Detail = out.Verdict, out.Detail
	return res, nil
}

// pairErr is the whole run of -pair. An error of the scan is in the JSON (ERRORE) and also
// gives an exit code that is not 0, so a caller that reads only one of the two is safe.
func pairErr(w io.Writer, sc scanner, args []string) error {
	if len(args) != 2 {
		return errors.New("-pair needs two references: repo@sha256:<current> repo@sha256:<candidate>")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Minute)
	defer cancel()
	res, err := scanPair(ctx, sc, args[0], args[1])
	if err != nil {
		res.Detail = err.Error()
	}
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if encErr := enc.Encode(res); encErr != nil {
		return encErr
	}
	if err == nil && res.Verdict == verdictError {
		err = errors.New("the scan failed")
	}
	return err
}
