package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"testing"
)

func TestPair(t *testing.T) {
	cur, cand := "ghcr.io/a/app@"+digest("a"), "ghcr.io/a/app@"+digest("b")
	withOS := func(r scanResult, os string) scanResult { r.OS = os; return r }
	tests := []struct {
		name    string
		sc      *fakeScanner
		args    []string
		verdict string
		wantErr bool
	}{
		{"fewer", &fakeScanner{results: map[string]scanResult{cur: vulns(5), cand: vulns(3)}}, []string{cur, cand}, verdictPass, false},
		{"more", &fakeScanner{results: map[string]scanResult{cur: vulns(3), cand: vulns(5, "CVE-1")}}, []string{cur, cand}, verdictBlock, false},
		{"tag and digest", &fakeScanner{results: map[string]scanResult{"docker.io/a/app@" + digest("a"): vulns(1), "docker.io/a/app@" + digest("b"): vulns(1)}}, []string{"a/app:1.0@" + digest("a"), "a/app:1.1@" + digest("b")}, verdictPass, false},
		{"scan error", &fakeScanner{results: map[string]scanResult{cur: vulns(3)}}, []string{cur, cand}, verdictError, true},
		{"database error", &fakeScanner{dbErr: errors.New("down")}, []string{cur, cand}, verdictError, true},
		{"os not known", &fakeScanner{results: map[string]scanResult{cur: withOS(vulns(9), "alpine 3"), cand: vulns(0)}}, []string{cur, cand}, verdictError, true},
		{"no digest", &fakeScanner{}, []string{"ghcr.io/a/app:latest", cand}, verdictError, true},
		{"two repositories", &fakeScanner{}, []string{"ghcr.io/b/app@" + digest("a"), cand}, verdictError, true},
		{"same digest", &fakeScanner{}, []string{cur, cur}, verdictError, true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var out bytes.Buffer
			err := pairErr(&out, tt.sc, tt.args)
			if (err != nil) != tt.wantErr {
				t.Fatalf("error = %v, want error %v", err, tt.wantErr)
			}
			var res pairResult
			if err := json.Unmarshal(out.Bytes(), &res); err != nil {
				t.Fatalf("output is not JSON: %v", err)
			}
			if res.Verdict != tt.verdict {
				t.Errorf("verdict = %s (%s), want %s", res.Verdict, res.Detail, tt.verdict)
			}
		})
	}
	var out bytes.Buffer
	if err := pairErr(&out, &fakeScanner{}, []string{cur}); err == nil || out.Len() != 0 {
		t.Error("one reference must give an error and no output")
	}
}
