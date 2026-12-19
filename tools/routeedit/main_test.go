package main

import (
	"bytes"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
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

func TestEditMenuPreservesPositionAndBacksUpPreviousRoutes(t *testing.T) {
	directory := t.TempDir()
	state := filepath.Join(directory, "routes.json")
	baseline := filepath.Join(directory, "default.json")
	original := []rule{
		{"first", "proxy", "geosite:whatsapp"},
		{"second", "direct", "domain:example.org"},
	}
	file, err := os.Create(baseline)
	if err != nil {
		t.Fatal(err)
	}
	if err := encode(file, original); err != nil {
		t.Fatal(err)
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}

	var out bytes.Buffer
	if err := runWithInput(state, baseline, []string{"edit-menu"}, strings.NewReader("1\n3\n3\n203.0.113.8\n1\n"), &out); err != nil {
		t.Fatal(err)
	}
	for _, displayed := range []string{"WhatsApp → через туннель  [DOMAIN geosite:whatsapp · outboundTag=proxy]", "203.0.113.8/32 → блокировать  [IP 203.0.113.8/32 · outboundTag=block]"} {
		if !strings.Contains(out.String(), displayed) {
			t.Errorf("missing rule %q in %s", displayed, out.String())
		}
	}
	expected := []rule{{"first", "block", "cidr:203.0.113.8/32"}, original[1]}
	if current, err := readRules(state); err != nil || !slices.Equal(current, expected) {
		t.Fatalf("edited state is %v, %v", current, err)
	}
	backups, err := filepath.Glob(filepath.Join(directory, "routes-before-edit-*.json"))
	if err != nil || len(backups) != 1 {
		t.Fatalf("backups are %v, %v", backups, err)
	}
	if previous, err := readRules(backups[0]); err != nil || !slices.Equal(previous, original) {
		t.Fatalf("backup is %v, %v", previous, err)
	}
}

func TestEditMenuDoesNotWriteCanceledOrProtectedEdits(t *testing.T) {
	directory := t.TempDir()
	state := filepath.Join(directory, "routes.json")
	baseline := filepath.Join(directory, "default.json")
	baselineJSON := []byte(`[{"id":"sample","target":"proxy","match":"domain:example.org"}]`)
	if err := os.WriteFile(baseline, baselineJSON, 0600); err != nil {
		t.Fatal(err)
	}
	for _, edit := range []struct {
		input        string
		wantRejected bool
	}{
		{"1\n\n\n", false},                   // Keep both fields.
		{"1\n1\n\n0\n", false},               // Cancel a new outbound.
		{"1\n\n1\ndomain:max.ru\n1\n", true}, // Try the exact match of a protected rule.
	} {
		err := runWithInput(state, baseline, []string{"edit-menu"}, strings.NewReader(edit.input), io.Discard)
		if (err != nil) != edit.wantRejected {
			t.Fatalf("edit %q returned %v", edit.input, err)
		}
	}
	if _, err := os.Stat(state); !os.IsNotExist(err) {
		t.Fatalf("unexpected state after rejected edits: %v", err)
	}
	if backups, err := filepath.Glob(filepath.Join(directory, "routes-before-edit-*.json")); err != nil || len(backups) != 0 {
		t.Fatalf("unexpected backups after rejected edits: %v, %v", backups, err)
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
