package main

import (
	"encoding/base64"
	"encoding/hex"
	"errors"
	"net/netip"
	"net/url"
	"slices"
	"strconv"
	"strings"
)

const (
	maxKeyBytes = 64 * 1024
	maxProfiles = 5
)

type profile struct {
	Address     string
	Port        int
	ID          string
	Flow        string
	Security    string
	ServerName  string
	Fingerprint string
	PublicKey   string
	ShortID     string
	SpiderX     string
	PQVerify    string
	ALPN        []string
	HybridHint  bool
}

func parseProfile(raw string) (profile, error) {
	link, err := url.Parse(raw)
	if err != nil || len(raw) > maxKeyBytes || !strings.EqualFold(link.Scheme, "vless") || link.User == nil || link.Opaque != "" || (link.Path != "" && link.Path != "/") {
		return profile{}, errors.New("expected a VLESS URI")
	}
	_, hasUserPassword := link.User.Password()
	id := link.User.Username()
	address := link.Hostname()
	port, err := strconv.Atoi(link.Port())
	if hasUserPassword || !validUUID(id) || !validHost(address) || err != nil || port < 1 || port > 65535 {
		return profile{}, errors.New("invalid VLESS UUID, host or port")
	}
	query, err := url.ParseQuery(link.RawQuery)
	if err != nil {
		return profile{}, errors.New("invalid VLESS query encoding")
	}
	for key, values := range query {
		if len(values) != 1 {
			return profile{}, errors.New("duplicate VLESS parameter")
		}
		switch key {
		case "type", "headerType", "security", "encryption", "flow", "sni", "fp", "pbk", "sid", "spx", "pqv", "alpn", "support-x25519mlkem768":
		default:
			return profile{}, errors.New("unsupported VLESS parameter")
		}
	}
	transport, header := query.Get("type"), query.Get("headerType")
	if (transport != "" && transport != "tcp" && transport != "raw") || (header != "" && header != "none") {
		return profile{}, errors.New("only TCP/RAW without a header is supported")
	}
	if value := query.Get("encryption"); value != "" && value != "none" {
		return profile{}, errors.New("unsupported VLESS encryption mode")
	}
	flow := query.Get("flow")
	if flow != "" && flow != "xtls-rprx-vision" && flow != "xtls-rprx-vision-udp443" {
		return profile{}, errors.New("unsupported VLESS flow")
	}
	serverName := address
	if query.Has("sni") {
		serverName = query.Get("sni")
	}
	if !validHost(serverName) {
		return profile{}, errors.New("invalid TLS server name")
	}
	p := profile{
		Address: address, Port: port, ID: id, Flow: flow, Security: query.Get("security"),
		ServerName: serverName, Fingerprint: query.Get("fp"),
	}
	switch p.Security {
	case "reality":
		if err := p.parseReality(query); err != nil {
			return profile{}, err
		}
	case "tls":
		for _, key := range []string{"pbk", "sid", "spx", "pqv", "support-x25519mlkem768"} {
			if query.Has(key) {
				return profile{}, errors.New("REALITY parameters require security=reality")
			}
		}
		if query.Has("alpn") {
			p.ALPN = strings.Split(query.Get("alpn"), ",")
			for _, protocol := range p.ALPN {
				if protocol == "" || len(protocol) > 255 || strings.ContainsAny(protocol, " \t\r\n\x00") {
					return profile{}, errors.New("invalid TLS ALPN")
				}
			}
		}
	default:
		return profile{}, errors.New("only REALITY and TLS security are supported")
	}
	return p, nil
}

func (p *profile) parseReality(query url.Values) error {
	p.PublicKey = query.Get("pbk")
	key, err := base64.RawURLEncoding.DecodeString(p.PublicKey)
	if err != nil || len(key) != 32 {
		return errors.New("invalid REALITY public key")
	}
	p.ShortID = query.Get("sid")
	if _, err := hex.DecodeString(p.ShortID); err != nil || len(p.ShortID) > 16 {
		return errors.New("invalid REALITY short ID")
	}
	p.SpiderX = query.Get("spx")
	if p.SpiderX != "" && !strings.HasPrefix(p.SpiderX, "/") {
		return errors.New("invalid REALITY spider path")
	}
	p.PQVerify = query.Get("pqv")
	if p.PQVerify != "" {
		decoded, err := base64.RawURLEncoding.DecodeString(p.PQVerify)
		if err != nil || len(decoded) != 1952 {
			return errors.New("invalid REALITY ML-DSA-65 public key")
		}
	}
	if query.Has("support-x25519mlkem768") {
		value := query.Get("support-x25519mlkem768")
		if value != "true" && value != "false" {
			return errors.New("invalid REALITY KEM hint")
		}
		p.HybridHint = value == "true"
	}
	if p.Fingerprint == "" {
		p.Fingerprint = "chrome"
	}
	if query.Has("alpn") {
		return errors.New("explicit ALPN is unsupported for REALITY")
	}
	return nil
}

func validUUID(id string) bool {
	if len(id) != 36 || id[8] != '-' || id[13] != '-' || id[18] != '-' || id[23] != '-' {
		return false
	}
	decoded, err := hex.DecodeString(strings.ReplaceAll(id, "-", ""))
	return err == nil && len(decoded) == 16
}

func validHost(host string) bool {
	if addr, err := netip.ParseAddr(host); err == nil {
		return addr.Zone() == ""
	}
	host = strings.TrimSuffix(host, ".")
	if len(host) > 253 || host == "" {
		return false
	}
	for _, label := range strings.Split(host, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, char := range label {
			if !(char >= 'a' && char <= 'z' || char >= 'A' && char <= 'Z' || char >= '0' && char <= '9' || char == '-') {
				return false
			}
		}
	}
	return true
}

func collectProfiles(body string) ([]profile, int) {
	body = strings.TrimSpace(strings.TrimPrefix(body, "\uFEFF"))
	if !strings.Contains(body, "://") {
		encoded := strings.Join(strings.Fields(body), "")
		for _, encoding := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
			if decoded, err := encoding.DecodeString(encoded); err == nil {
				body = strings.TrimPrefix(string(decoded), "\uFEFF")
				break
			}
		}
	}
	var profiles []profile
	invalid := 0
	for _, raw := range strings.Split(body, "\n") {
		line := strings.TrimSpace(raw)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		p, err := parseProfile(line)
		if err != nil {
			invalid++
			continue
		}
		duplicate := slices.ContainsFunc(profiles, func(existing profile) bool {
			return sameProfile(existing, p)
		})
		if !duplicate {
			profiles = append(profiles, p)
		}
		if len(profiles) == maxProfiles {
			break
		}
	}
	return profiles, invalid
}

func sameProfile(a, b profile) bool {
	return a.Address == b.Address && a.Port == b.Port && a.ID == b.ID && a.Flow == b.Flow &&
		a.Security == b.Security && a.ServerName == b.ServerName && a.Fingerprint == b.Fingerprint &&
		a.PublicKey == b.PublicKey && a.ShortID == b.ShortID && a.SpiderX == b.SpiderX && a.PQVerify == b.PQVerify &&
		slices.Equal(a.ALPN, b.ALPN)
}
