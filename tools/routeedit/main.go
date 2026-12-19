package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

type rule struct {
	ID     string `json:"id"`
	Target string `json:"target"`
	Match  string `json:"match"`
}

var safeID = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,62}$`)
var safeDomainLabel = regexp.MustCompile(`^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$`)

func validDomain(value string) bool {
	if len(value) > 253 {
		return false
	}
	for _, label := range strings.Split(value, ".") {
		if !safeDomainLabel.MatchString(label) {
			return false
		}
	}
	return true
}

func protectedRule(candidate rule) bool {
	for _, item := range protected {
		if item.ID == candidate.ID || item.Match == candidate.Match {
			return true
		}
	}
	return false
}

func validateRules(rules []rule) error {
	ids, matches := make(map[string]bool), make(map[string]bool)
	for _, item := range rules {
		if !safeID.MatchString(item.ID) || protectedRule(item) || ids[item.ID] || matches[item.Match] {
			return errors.New("такое условие уже есть, защищено или введено неверно")
		}
		ids[item.ID], matches[item.Match] = true, true
		if item.Target != "direct" && item.Target != "proxy" && item.Target != "block" {
			return errors.New("неизвестное действие маршрута")
		}
		kind, value, ok := strings.Cut(item.Match, ":")
		if !ok || !validMatch(kind, value) {
			return errors.New("invalid match; use domain:, full:, geosite:, geoip:, or cidr:")
		}
	}
	return nil
}

func validMatch(kind, value string) bool {
	switch kind {
	case "domain", "full":
		return validDomain(value)
	case "geosite", "geoip":
		return safeID.MatchString(value)
	case "cidr":
		prefix, err := netip.ParsePrefix(value)
		return err == nil && prefix == prefix.Masked() && prefix.Bits() > 0
	default:
		return false
	}
}

func readRules(path string) ([]rule, error) {
	var rules []rule
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	decoder := json.NewDecoder(io.LimitReader(file, 64*1024))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&rules); err != nil || rules == nil || len(rules) > 256 {
		return nil, errors.New("expected a JSON array with at most 256 routing rules")
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		return nil, errors.New("unexpected data after the routing rules")
	}
	return rules, validateRules(rules)
}

func loadRules(state, baseline string) ([]rule, error) {
	rules, err := readRules(state)
	if errors.Is(err, os.ErrNotExist) {
		return readRules(baseline)
	}
	return rules, err
}

func editState(state, baseline string, edit func([]rule) ([]rule, error)) error {
	directory := filepath.Dir(state)
	if err := os.MkdirAll(directory, 0700); err != nil {
		return err
	}
	lockName := state + ".lock"
	lock, err := os.OpenFile(lockName, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return fmt.Errorf("cannot lock routing preferences: %w", err)
	}
	lock.Close()
	defer os.Remove(lockName)
	rules, err := loadRules(state, baseline)
	if err != nil {
		return err
	}
	rules, err = edit(rules)
	if err != nil {
		return err
	}
	if len(rules) > 256 {
		return errors.New("too many routing rules")
	}
	if err := validateRules(rules); err != nil {
		return err
	}
	file, err := os.CreateTemp(directory, ".routes-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	err = encode(file, rules)
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(file.Name(), state)
}

func encode(output io.Writer, value any) error {
	encoder := json.NewEncoder(output)
	encoder.SetIndent("", "  ")
	return encoder.Encode(value)
}

type xrayRule struct {
	Type        string   `json:"type"`
	OutboundTag string   `json:"outboundTag"`
	Domain      []string `json:"domain,omitempty"`
	IP          []string `json:"ip,omitempty"`
	Network     string   `json:"network,omitempty"`
}

func rulesForXray(editable []rule) []xrayRule {
	all := append(append([]rule{}, protected...), editable...)
	result := make([]xrayRule, 0, len(all)+1)
	for _, item := range all {
		result = append(result, toXrayRule(item))
	}
	return append(result, xrayRule{Type: "field", OutboundTag: "proxy", Network: "tcp,udp"})
}

func toXrayRule(item rule) xrayRule {
	out := xrayRule{Type: "field", OutboundTag: item.Target}
	kind, value, _ := strings.Cut(item.Match, ":")
	switch kind {
	case "cidr":
		out.IP = []string{value}
	case "geoip":
		out.IP = []string{item.Match}
	default:
		out.Domain = []string{item.Match}
	}
	return out
}

func run(state, baseline string, args []string, output io.Writer) error {
	return runWithInput(state, baseline, args, os.Stdin, output)
}

func runWithInput(state, baseline string, args []string, input io.Reader, output io.Writer) error {
	if state == "" || baseline == "" || filepath.Clean(state) == filepath.Clean(baseline) || len(args) == 0 {
		return errors.New("usage: routeedit --state FILE --base FILE show|add-menu|edit-menu|remove-menu|add|remove|export")
	}
	switch args[0] {
	case "show", "export":
		if len(args) != 1 {
			return errors.New("show and export take no arguments")
		}
		rules, err := loadRules(state, baseline)
		if err != nil {
			return err
		}
		if args[0] == "export" {
			config := map[string]any{"routing": map[string]any{
				"domainStrategy": "IPOnDemand", "rules": rulesForXray(rules),
			}}
			for _, item := range rules {
				if item.Target == "block" {
					config["outbounds"] = []map[string]string{{"protocol": "blackhole", "tag": "block"}}
					break
				}
			}
			return encode(output, config)
		}
		fmt.Fprintln(output, "Защищённые правила. Всегда напрямую:")
		for _, item := range protected {
			fmt.Fprintf(output, "  • %s\n", displayedRule(item))
		}
		fmt.Fprintln(output, "\nПравила, которые можно менять:")
		showEditable(output, rules)
		fmt.Fprintln(output, "По умолчанию остальной TCP/UDP идёт через туннель  [NETWORK tcp,udp · outboundTag=proxy]")
		return nil
	case "add-menu", "edit-menu", "remove-menu":
		if len(args) != 1 {
			return errors.New("лишние аргументы")
		}
		return routingMenu(state, baseline, args[0], input, output)
	case "add":
		if len(args) != 4 {
			return errors.New("usage: add ID direct|proxy|block MATCH")
		}
		return editState(state, baseline, func(rules []rule) ([]rule, error) {
			return append(rules, rule{args[1], args[2], args[3]}), nil
		})
	case "remove":
		if len(args) != 2 || protectedRule(rule{ID: args[1]}) {
			return errors.New("provide an editable rule ID; protected rules cannot be removed")
		}
		return editState(state, baseline, func(rules []rule) ([]rule, error) {
			for index, item := range rules {
				if item.ID == args[1] {
					return append(rules[:index], rules[index+1:]...), nil
				}
			}
			return nil, errors.New("editable rule not found")
		})
	default:
		return errors.New("unknown command")
	}
}

func main() {
	state := flag.String("state", "", "editable rule file for this user")
	baseline := flag.String("base", "", "shipped editable defaults")
	flag.Parse()
	if err := run(*state, *baseline, flag.Args(), os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
