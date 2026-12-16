package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"syscall"
)

const usage = `Usage: profilecheck [--syntax-only] [--xray PATH] [--curl PATH]

Read a VLESS URI or HTTPS subscription URL from stdin. Feed stdin from a
hidden-input prompt. The command checks up to five distinct TCP/RAW VLESS
profiles, using an HTTPS probe through local Xray by default. Exit status 0
means at least one profile passed. --syntax-only never probes a VLESS server.
`

func main() {
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	os.Exit(run(ctx, os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

func run(ctx context.Context, args []string, input io.Reader, output, errorOutput io.Writer) int {
	flags := flag.NewFlagSet("profilecheck", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	syntaxOnly := flags.Bool("syntax-only", false, "")
	xrayName := flags.String("xray", "", "")
	curlName := flags.String("curl", "", "")
	if err := flags.Parse(args); errors.Is(err, flag.ErrHelp) {
		fmt.Fprint(output, usage)
		return 0
	} else if err != nil || flags.NArg() != 0 {
		fmt.Fprintln(errorOutput, "Invalid command line. Supply credentials only through stdin. Use --help for options.")
		return 2
	}

	xray, err := findExecutable(*xrayName, "xray", !*syntaxOnly)
	if err != nil {
		fmt.Fprintln(errorOutput, err)
		return 1
	}
	curl := ""
	if !*syntaxOnly {
		curl, err = findExecutable(*curlName, "curl", true)
		if err != nil {
			fmt.Fprintln(errorOutput, err)
			return 1
		}
	}

	profiles, skipped, err := readProfiles(ctx, input)
	if err != nil {
		fmt.Fprintln(errorOutput, err)
		return 1
	}
	passed := 0
	for index, p := range profiles {
		if ctx.Err() != nil {
			fmt.Fprintln(errorOutput, "Verification interrupted.")
			return 1
		}
		status, err := checkProfile(ctx, p, xray, curl, *syntaxOnly)
		if err != nil {
			fmt.Fprintf(output, "Profile %d: FAIL (%s)\n", index+1, err)
			continue
		}
		passed++
		fmt.Fprintf(output, "Profile %d: PASS (%s)\n", index+1, status)
		if p.HybridHint {
			fmt.Fprintln(output, "  REALITY hybrid key exchange hint present; negotiated TLS group was not measured.")
		}
	}
	if ctx.Err() != nil {
		fmt.Fprintln(errorOutput, "Verification interrupted.")
		return 1
	}
	fmt.Fprintf(output, "Checked %d, passed %d, failed %d, unsupported or invalid %d in inspected input.\n",
		len(profiles), passed, len(profiles)-passed, skipped)
	if passed == 0 {
		return 1
	}
	return 0
}

func findExecutable(explicit, fallback string, required bool) (string, error) {
	name := fallback
	if explicit != "" {
		name = explicit
	}
	path, err := exec.LookPath(name)
	if err != nil && (explicit != "" || required) {
		return "", fmt.Errorf("%s is required; supply a valid path with --%s", fallback, fallback)
	}
	return path, nil
}

func readProfiles(ctx context.Context, input io.Reader) ([]profile, int, error) {
	if file, ok := input.(*os.File); ok {
		if info, err := file.Stat(); err == nil && (info.Mode()&os.ModeCharDevice) != 0 {
			return nil, 0, errors.New("use a hidden-input prompt and pipe the value into stdin")
		}
	}
	body, err := io.ReadAll(io.LimitReader(input, maxKeyBytes+1))
	if err != nil {
		return nil, 0, errors.New("stdin could not be read")
	}
	if len(body) > maxKeyBytes {
		return nil, 0, errors.New("stdin exceeds the size limit")
	}
	value := strings.TrimSpace(strings.TrimPrefix(string(body), "\uFEFF"))
	if strings.ContainsAny(value, "\r\n") {
		return nil, 0, errors.New("provide one VLESS URI or one HTTPS subscription URL")
	}
	if strings.HasPrefix(strings.ToLower(value), "https://") {
		subscription, err := fetchSubscription(ctx, value)
		if err != nil {
			return nil, 0, err
		}
		profiles, invalid := collectProfiles(subscription)
		if len(profiles) == 0 {
			return nil, 0, errors.New("subscription contains no supported VLESS profiles")
		}
		return profiles, invalid, nil
	}
	p, err := parseProfile(value)
	if err != nil {
		return nil, 0, err
	}
	return []profile{p}, 0, nil
}

func checkProfile(ctx context.Context, p profile, xray, curl string, syntaxOnly bool) (string, error) {
	if xray != "" {
		if err := testConfig(ctx, xray, p); err != nil {
			return "", err
		}
	}
	if syntaxOnly {
		if xray == "" {
			return "profile parser only; Xray unavailable", nil
		}
		return "Xray configuration test; no traffic probe", nil
	}
	if err := probeProfile(ctx, xray, curl, p); err != nil {
		return "", err
	}
	return "HTTPS 204 through VLESS", nil
}
