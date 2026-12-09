//go:build linux || android

package main

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestBastionForwardingRulesAreScopedToPeerAndUplink(t *testing.T) {
	dir := t.TempDir()
	record := filepath.Join(dir, "iptables-args")
	fakeIPTables := filepath.Join(dir, "iptables")
	script := "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$ORBITX_TEST_IPTABLES_LOG\"\n"
	if err := os.WriteFile(fakeIPTables, []byte(script), 0755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ORBITX_TEST_IPTABLES_LOG", record)
	state := &bastionForwarding{
		iptablesPath: fakeIPTables,
		wgInterface:  "wg0",
		uplink:       "eth0",
		peerIP:       "10.70.70.251",
		forwardChain: "OXFtest",
		natChain:     "OXNtest",
	}
	if err := state.installRules(); err != nil {
		t.Fatal(err)
	}
	lines, err := os.ReadFile(record)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"-A OXFtest -i wg0 -o eth0 -s 10.70.70.251/32 -j ACCEPT",
		"-A OXFtest -i eth0 -o wg0 -d 10.70.70.251/32 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT",
		"-t nat -A OXNtest -s 10.70.70.251/32 -o eth0 -j MASQUERADE",
	} {
		if !strings.Contains(string(lines), want) {
			t.Errorf("iptables calls missing %q:\n%s", want, lines)
		}
	}
}

func TestNFTablesRulesAreScopedToPeerAndUplink(t *testing.T) {
	state := &bastionForwarding{
		wgInterface: "wg0",
		uplink:      "eth0",
		peerIP:      "10.70.70.251",
		nftTable:    "orbitx_test",
	}
	rules := state.nftablesRules()
	for _, want := range []string{
		"add table ip orbitx_test",
		"add chain ip orbitx_test forward { type filter hook forward priority filter; policy accept; }",
		"add chain ip orbitx_test postrouting { type nat hook postrouting priority srcnat; policy accept; }",
		`iifname "wg0" oifname "eth0" ip saddr 10.70.70.251/32 accept`,
		`iifname "eth0" oifname "wg0" ip daddr 10.70.70.251/32 ct state established,related accept`,
		`ip saddr 10.70.70.251/32 oifname "eth0" masquerade`,
	} {
		if !strings.Contains(rules, want) {
			t.Errorf("nft ruleset missing %q:\n%s", want, rules)
		}
	}
}

func TestFindForwardingBackendsUsesNFTWhenIPTablesIsUnavailable(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("the Android build may have system firewall binaries outside PATH")
	}
	dir := t.TempDir()
	fakeNFT := filepath.Join(dir, "nft")
	if err := os.WriteFile(fakeNFT, []byte("#!/bin/sh\nexit 0\n"), 0755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir)
	t.Setenv("ORBITX_IPTABLES", "")
	t.Setenv("ORBITX_NFT", "")

	backends, err := findForwardingBackends()
	if err != nil {
		t.Fatal(err)
	}
	if len(backends) != 1 || backends[0].name != "nft" || backends[0].path != fakeNFT {
		t.Fatalf("expected nft fallback, got %#v", backends)
	}
}
