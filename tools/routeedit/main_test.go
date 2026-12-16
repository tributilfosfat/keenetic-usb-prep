package main

import (
	"io"
	"os"
	"path/filepath"
	"testing"
)

func TestProtectedRulesRemainFirst(t *testing.T) {
	rules := rulesForXray([]rule{{"custom", "proxy", "domain:example.ru"}})
	for index := range protected {
		if rules[index].OutboundTag != "direct" {
			t.Fatalf("protected rule %d can be sent to proxy", index)
		}
	}
	if rules[len(protected)].Domain[0] != "domain:example.ru" || rules[len(rules)-1].Network != "tcp,udp" {
		t.Fatal("editable rules or proxy fallback are out of order")
	}
}

func TestCannotEditProtectedRules(t *testing.T) {
	directory := t.TempDir()
	baseline := filepath.Join(directory, "default.json")
	state := filepath.Join(directory, "routes.json")
	if err := os.WriteFile(baseline, []byte("[]"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, command := range [][]string{{"remove", "ru-ip"}, {"add", "custom", "proxy", "domain:ru"}} {
		if err := run(state, baseline, command, io.Discard); err == nil {
			t.Fatalf("accepted an edit of protected rules: %v", command)
		}
	}
	if err := run(state, baseline, []string{"add", "new", "direct", "domain:example.org"}, io.Discard); err != nil {
		t.Fatal(err)
	}
	if err := run(state, baseline, []string{"remove", "new"}, io.Discard); err != nil {
		t.Fatal(err)
	}
	if rules, err := readRules(state); err != nil || len(rules) != 0 {
		t.Fatalf("state after removing custom rule: %v, %v", rules, err)
	}
}
