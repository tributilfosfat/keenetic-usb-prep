package main

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const maxSubscriptionBytes = 1024 * 1024

var nonPublic = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),
	netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("192.88.99.0/24"),
	netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"),
	netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("240.0.0.0/4"),
	netip.MustParsePrefix("64:ff9b::/96"),
	netip.MustParsePrefix("64:ff9b:1::/48"),
	netip.MustParsePrefix("100::/64"),
	netip.MustParsePrefix("2001::/23"),
	netip.MustParsePrefix("2001:db8::/32"),
	netip.MustParsePrefix("2002::/16"),
	netip.MustParsePrefix("3fff::/20"),
	netip.MustParsePrefix("fec0::/10"),
}

func publicAddr(address netip.Addr) bool {
	address = address.Unmap()
	if !address.IsGlobalUnicast() || address.IsPrivate() || address.Zone() != "" {
		return false
	}
	for _, excluded := range nonPublic {
		if excluded.Contains(address) {
			return false
		}
	}
	return true
}

func resolvePublic(ctx context.Context, host string) ([]netip.Addr, error) {
	if addr, err := netip.ParseAddr(host); err == nil {
		if !publicAddr(addr) {
			return nil, errors.New("non-public destination")
		}
		return []netip.Addr{addr.Unmap()}, nil
	}
	if !strings.Contains(strings.TrimSuffix(host, "."), ".") {
		return nil, errors.New("expected a fully qualified public host")
	}
	// Absolute DNS names avoid making system search domains part of the trust boundary.
	lookup, err := net.DefaultResolver.LookupNetIP(ctx, "ip", strings.TrimSuffix(host, ".")+".")
	if err != nil || len(lookup) == 0 {
		return nil, errors.New("public destination could not be resolved")
	}
	for _, address := range lookup {
		if !publicAddr(address) {
			return nil, errors.New("non-public destination")
		}
	}
	return lookup, nil
}

func fetchSubscription(ctx context.Context, raw string) (string, error) {
	link, err := url.Parse(raw)
	if err != nil || !strings.EqualFold(link.Scheme, "https") || link.User != nil || link.Opaque != "" || link.Fragment != "" || !validHost(link.Hostname()) {
		return "", errors.New("expected an HTTPS subscription URL without user info or fragment")
	}
	if port := link.Port(); port != "" {
		value, err := strconv.Atoi(port)
		if err != nil || value < 1 || value > 65535 {
			return "", errors.New("invalid subscription port")
		}
	}
	link.Scheme = "https"
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, link.String(), nil)
	if err != nil {
		return "", errors.New("invalid subscription request")
	}
	request.Header.Set("Accept", "text/plain, application/octet-stream, */*;q=0.1")
	transport := &http.Transport{
		DialContext:            publicDialContext,
		DisableKeepAlives:      true,
		TLSHandshakeTimeout:    5 * time.Second,
		ResponseHeaderTimeout:  6 * time.Second,
		MaxResponseHeaderBytes: 64 * 1024,
	}
	client := &http.Client{
		Timeout:       15 * time.Second,
		Transport:     transport,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	response, err := client.Do(request)
	if err != nil {
		return "", errors.New("subscription could not be fetched over verified public HTTPS")
	}
	defer response.Body.Close()
	if response.StatusCode >= 300 && response.StatusCode < 400 {
		return "", errors.New("subscription redirects are disabled; use the final HTTPS URL")
	}
	if response.StatusCode != http.StatusOK {
		return "", errors.New("subscription server did not return HTTP 200")
	}
	if response.ContentLength > maxSubscriptionBytes {
		return "", errors.New("subscription exceeds the size limit")
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, maxSubscriptionBytes+1))
	if err != nil {
		return "", errors.New("subscription body could not be read")
	}
	if len(body) > maxSubscriptionBytes {
		return "", errors.New("subscription exceeds the size limit")
	}
	return string(body), nil
}

func publicDialContext(ctx context.Context, network, endpoint string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(endpoint)
	if err != nil {
		return nil, errors.New("invalid subscription destination")
	}
	addresses, err := resolvePublic(ctx, host)
	if err != nil {
		return nil, err
	}
	dialer := net.Dialer{Timeout: 3 * time.Second}
	for _, address := range addresses {
		conn, err := dialer.DialContext(ctx, network, net.JoinHostPort(address.Unmap().String(), port))
		if err == nil {
			return conn, nil
		}
		if ctx.Err() != nil {
			break
		}
	}
	return nil, errors.New("public destination could not be reached")
}
