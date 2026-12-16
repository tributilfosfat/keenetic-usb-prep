package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

const probeURL = "https://www.gstatic.com/generate_204"

func xrayConfig(p profile, address string, socksPort int) ([]byte, error) {
	settings := map[string]any{"network": "tcp", "security": p.Security}
	security := map[string]any{"serverName": p.ServerName}
	if p.Fingerprint != "" {
		security["fingerprint"] = p.Fingerprint
	}
	if p.Security == "reality" {
		security["password"] = p.PublicKey
		// publicKey is the spelling used by older Xray releases.
		security["publicKey"] = p.PublicKey
		security["shortId"] = p.ShortID
		if p.SpiderX != "" {
			security["spiderX"] = p.SpiderX
		}
		if p.PQVerify != "" {
			security["mldsa65Verify"] = p.PQVerify
		}
		settings["realitySettings"] = security
	} else {
		if len(p.ALPN) != 0 {
			security["alpn"] = p.ALPN
		}
		settings["tlsSettings"] = security
	}
	user := map[string]any{"id": p.ID, "encryption": "none"}
	if p.Flow != "" {
		user["flow"] = p.Flow
	}
	remote := map[string]any{"address": address, "port": p.Port, "users": []any{user}}
	outbound := map[string]any{
		"tag": "profile", "protocol": "vless", "streamSettings": settings,
		"settings": map[string]any{"vnext": []any{remote}},
	}
	config := map[string]any{
		"log":       map[string]any{"access": "none", "error": "none", "loglevel": "none"},
		"outbounds": []any{outbound},
	}
	if socksPort != 0 {
		config["inbounds"] = []any{map[string]any{
			"listen": "127.0.0.1", "port": socksPort, "protocol": "socks",
			"settings": map[string]any{"auth": "noauth", "udp": false},
		}}
	}
	return json.Marshal(config)
}

func testConfig(ctx context.Context, xray string, p profile) error {
	if p.PQVerify != "" && !supportsMLDSA(ctx, xray) {
		return errors.New("Xray does not report ML-DSA-65 support for this profile")
	}
	config, err := xrayConfig(p, p.Address, 0)
	if err != nil {
		return errors.New("could not build the Xray configuration")
	}
	testCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	cmd := xrayCommand(testCtx, xray, config, true)
	if err := cmd.Run(); err != nil {
		return errors.New("Xray rejected the configuration or could not start")
	}
	return nil
}

func supportsMLDSA(ctx context.Context, xray string) bool {
	checkCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	command := exec.CommandContext(checkCtx, xray, "help", "mldsa65")
	output, err := command.Output()
	return err == nil && bytes.Contains(bytes.ToLower(output), []byte("mldsa65"))
}

func xrayCommand(ctx context.Context, xray string, config []byte, test bool) *exec.Cmd {
	args := []string{"run", "-config", "stdin:"}
	if test {
		args = append(args, "-test")
	}
	command := exec.CommandContext(ctx, xray, args...)
	command.Stdin = bytes.NewReader(config)
	command.Stdout, command.Stderr = io.Discard, io.Discard
	return command
}

func probeProfile(ctx context.Context, xray, curl string, p profile) error {
	lookupCtx, cancelLookup := context.WithTimeout(ctx, 4*time.Second)
	addresses, err := resolvePublic(lookupCtx, p.Address)
	cancelLookup()
	if err != nil {
		return err
	}
	address := addresses[0].Unmap()
	for _, candidate := range addresses {
		if candidate.Unmap().Is4() {
			address = candidate.Unmap()
			break
		}
	}
	// Give Xray the vetted numeric address and keep the original logical TLS server name.
	return probeAtAddress(ctx, xray, curl, p, address.String())
}

func probeAtAddress(ctx context.Context, xray, curl string, p profile, address string) error {
	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		return errors.New("could not reserve a loopback probe port")
	}
	port := listener.Addr().(*net.TCPAddr).Port
	if err := listener.Close(); err != nil {
		return errors.New("could not release the reserved probe port")
	}
	config, err := xrayConfig(p, address, port)
	if err != nil {
		return errors.New("could not build the Xray probe configuration")
	}
	probeCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	command := xrayCommand(probeCtx, xray, config, false)
	if err := command.Start(); err != nil {
		cancel()
		return errors.New("could not start the temporary Xray process")
	}
	done := make(chan struct{})
	go func() {
		_ = command.Wait()
		close(done)
	}()
	defer func() {
		cancel()
		<-done
	}()
	endpoint := net.JoinHostPort("127.0.0.1", strconv.Itoa(port))
	if !waitForListener(probeCtx, done, endpoint) {
		return errors.New("temporary Xray SOCKS did not start")
	}
	probe := exec.CommandContext(probeCtx, curl, "--disable", "--silent", "--fail",
		"--noproxy", "", "--socks5-hostname", endpoint, "--proto", "=https",
		"--connect-timeout", "5", "--max-time", "10", "--output", os.DevNull,
		"--write-out", "%{http_code}", "--url", probeURL)
	probe.Stderr = io.Discard
	output, err := probe.Output()
	if err != nil || strings.TrimSpace(string(output)) != "204" {
		return errors.New("HTTPS probe through VLESS failed")
	}
	select {
	case <-done:
		return errors.New("temporary Xray stopped during the probe")
	default:
		return nil
	}
}

func waitForListener(ctx context.Context, done <-chan struct{}, endpoint string) bool {
	startup, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	ticker := time.NewTicker(50 * time.Millisecond)
	defer ticker.Stop()
	dialer := net.Dialer{Timeout: 100 * time.Millisecond}
	for {
		select {
		case <-startup.Done():
			return false
		case <-done:
			return false
		case <-ticker.C:
			conn, err := dialer.DialContext(startup, "tcp4", endpoint)
			if err == nil {
				_ = conn.Close()
				return true
			}
		}
	}
}
