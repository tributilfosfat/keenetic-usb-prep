package main

import (
	"encoding/base64"
	"net/netip"
	"strings"
	"testing"
)

const sampleTLS = "vless://11111111-2222-4333-8444-555555555555@example.org:443?security=tls&type=tcp"

func TestRealityVision(t *testing.T) {
	key := base64.RawURLEncoding.EncodeToString(make([]byte, 32))
	input := "vless://11111111-2222-4333-8444-555555555555@example.org:443?type=tcp&security=reality" +
		"&sni=example.net&flow=xtls-rprx-vision&sid=aa010203&fp=firefox&spx=%2Fprobe&support-x25519mlkem768=true&pbk=" + key
	p, err := parseProfile(input)
	if err != nil {
		t.Fatal(err)
	}
	if p.ServerName != "example.net" || p.SpiderX != "/probe" || p.Flow != "xtls-rprx-vision" || !p.HybridHint {
		t.Fatal("REALITY fields were not preserved")
	}
	config, err := xrayConfig(p, "1.1.1.1", 36445)
	if err != nil || !strings.Contains(string(config), `"listen":"127.0.0.1"`) || !strings.Contains(string(config), `"serverName":"example.net"`) {
		t.Fatal("probe configuration did not retain the loopback binding and logical server name")
	}
}

func TestSubscriptionDeduplication(t *testing.T) {
	content := base64.StdEncoding.EncodeToString([]byte(sampleTLS + "#one\n" + sampleTLS + "#two\n"))
	profiles, _ := collectProfiles(content)
	if len(profiles) != 1 {
		t.Fatalf("expected one distinct profile, got %d", len(profiles))
	}
	bad := []string{"127.0.0.1", "192.168.10.1", "::ffff:169.254.169.254", "fc00::1", "64:ff9b::c0a8:101"}
	for _, value := range bad {
		if publicAddr(netip.MustParseAddr(value)) {
			t.Fatalf("accepted non-public probe target %s", value)
		}
	}
}
