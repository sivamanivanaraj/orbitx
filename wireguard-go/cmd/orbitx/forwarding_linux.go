//go:build linux || android

package main

import (
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"runtime"
	"strings"
)

const (
	ipForwardPath = "/proc/sys/net/ipv4/ip_forward"
)

type bastionForwarding struct {
	iptablesPath    string
	nftPath         string
	nftTable        string
	nftTableCreated bool
	wgInterface     string
	uplink          string
	peerIP          string
	previousState   string
	forwardChain    string
	natChain        string
	forwardJump     bool
	natJump         bool
	forwardCreated  bool
	natCreated      bool
}

type forwardingBackend struct {
	name string
	path string
}

func detectUplinkInterface(wgInterface string) (string, error) {
	ipPath := "ip"
	if runtime.GOOS == "android" {
		ipPath = "/system/bin/ip"
	}
	output, err := exec.Command(ipPath, "-4", "route", "get", "1.1.1.1").CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("find IPv4 uplink: %w: %s", err, strings.TrimSpace(string(output)))
	}
	for _, line := range strings.Split(string(output), "\n") {
		fields := strings.Fields(line)
		for i := 0; i+1 < len(fields); i++ {
			if fields[i] == "dev" && fields[i+1] != wgInterface {
				return fields[i+1], nil
			}
		}
	}
	return "", fmt.Errorf("IPv4 route lookup did not return an uplink interface")
}

func enableBastionForwarding(wgInterface, uplink, peerIP string) (*bastionForwarding, error) {
	if os.Geteuid() != 0 {
		return nil, fmt.Errorf("internet gateway mode requires root privileges")
	}
	parsedPeerIP := net.ParseIP(peerIP)
	if parsedPeerIP == nil || parsedPeerIP.To4() == nil {
		return nil, fmt.Errorf("invalid peer tunnel IP %q", peerIP)
	}
	if wgInterface == "" || uplink == "" || wgInterface == uplink {
		return nil, fmt.Errorf("invalid gateway interfaces: VPN %q, uplink %q", wgInterface, uplink)
	}
	backends, err := findForwardingBackends()
	if err != nil {
		return nil, err
	}

	previous, err := os.ReadFile(ipForwardPath)
	if err != nil {
		return nil, fmt.Errorf("read IPv4 forwarding state: %w", err)
	}
	var backendErrors []error
	for _, backend := range backends {
		state := &bastionForwarding{
			wgInterface:   wgInterface,
			uplink:        uplink,
			peerIP:        peerIP,
			previousState: strings.TrimSpace(string(previous)),
			forwardChain:  fmt.Sprintf("OXF%x", os.Getpid()),
			natChain:      fmt.Sprintf("OXN%x", os.Getpid()),
		}
		switch backend.name {
		case "iptables":
			state.iptablesPath = backend.path
		case "nft":
			state.nftPath = backend.path
			state.nftTable = fmt.Sprintf("orbitx_%x", os.Getpid())
		}
		if err := os.WriteFile(ipForwardPath, []byte("1\n"), 0644); err != nil {
			return nil, fmt.Errorf("enable IPv4 forwarding: %w", err)
		}
		var installErr error
		if state.nftPath != "" {
			installErr = state.installNFTablesRules()
		} else {
			installErr = state.installRules()
		}
		if installErr == nil {
			return state, nil
		}
		backendErr := fmt.Errorf("%s: %w", backend.name, installErr)
		if cleanupErr := state.Close(); cleanupErr != nil {
			return nil, errors.Join(backendErr, fmt.Errorf("rollback %s setup: %w", backend.name, cleanupErr))
		}
		backendErrors = append(backendErrors, backendErr)
	}
	return nil, fmt.Errorf("configure internet gateway forwarding: %w", errors.Join(backendErrors...))
}

func findForwardingBackends() ([]forwardingBackend, error) {
	var backends []forwardingBackend
	seen := make(map[string]bool)
	add := func(name, path string) {
		if path != "" && !seen[path] {
			backends = append(backends, forwardingBackend{name: name, path: path})
			seen[path] = true
		}
	}

	if configured := os.Getenv("ORBITX_IPTABLES"); configured != "" {
		if _, err := os.Stat(configured); err != nil {
			return nil, fmt.Errorf("inspect ORBITX_IPTABLES %q: %w", configured, err)
		}
		add("iptables", configured)
	} else {
		for _, command := range []string{"iptables", "iptables-nft", "iptables-legacy"} {
			if path, err := exec.LookPath(command); err == nil {
				add("iptables", path)
			}
		}
		if runtime.GOOS == "android" {
			for _, path := range []string{"/system/bin/iptables", "/system/xbin/iptables"} {
				if info, err := os.Stat(path); err == nil && !info.IsDir() {
					add("iptables", path)
				}
			}
		}
	}
	if configured := os.Getenv("ORBITX_NFT"); configured != "" {
		if _, err := os.Stat(configured); err != nil {
			return nil, fmt.Errorf("inspect ORBITX_NFT %q: %w", configured, err)
		}
		add("nft", configured)
	} else if path, err := exec.LookPath("nft"); err == nil {
		add("nft", path)
	}
	if runtime.GOOS == "android" {
		for _, path := range []string{"/system/bin/nft", "/system/xbin/nft"} {
			if info, err := os.Stat(path); err == nil && !info.IsDir() {
				add("nft", path)
			}
		}
	}
	if len(backends) == 0 {
		return nil, fmt.Errorf("no supported firewall tool found (tried iptables, iptables-nft, iptables-legacy, and nft); install one to enable internet gateway mode")
	}
	return backends, nil
}

func (s *bastionForwarding) installRules() error {
	if err := s.run("-N", s.forwardChain); err != nil {
		return fmt.Errorf("create forwarding chain %s: %w", s.forwardChain, err)
	}
	s.forwardCreated = true
	if err := s.run("-t", "nat", "-N", s.natChain); err != nil {
		return fmt.Errorf("create NAT chain %s: %w", s.natChain, err)
	}
	s.natCreated = true
	if err := s.run("-I", "FORWARD", "1", "-j", s.forwardChain); err != nil {
		return fmt.Errorf("attach forwarding chain: %w", err)
	}
	s.forwardJump = true
	if err := s.run("-t", "nat", "-I", "POSTROUTING", "1", "-j", s.natChain); err != nil {
		return fmt.Errorf("attach NAT chain: %w", err)
	}
	s.natJump = true
	if err := s.run("-A", s.forwardChain, "-i", s.wgInterface, "-o", s.uplink, "-s", s.peerIP+"/32", "-j", "ACCEPT"); err != nil {
		return fmt.Errorf("allow peer traffic to uplink: %w", err)
	}
	if err := s.run("-A", s.forwardChain, "-i", s.uplink, "-o", s.wgInterface, "-d", s.peerIP+"/32", "-m", "conntrack", "--ctstate", "RELATED,ESTABLISHED", "-j", "ACCEPT"); err != nil {
		return fmt.Errorf("allow established peer return traffic: %w", err)
	}
	if err := s.run("-t", "nat", "-A", s.natChain, "-s", s.peerIP+"/32", "-o", s.uplink, "-j", "MASQUERADE"); err != nil {
		return fmt.Errorf("masquerade peer internet traffic: %w", err)
	}
	return nil
}

func (s *bastionForwarding) run(args ...string) error {
	output, err := exec.Command(s.iptablesPath, args...).CombinedOutput()
	if err != nil {
		return fmt.Errorf("iptables %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(string(output)))
	}
	return nil
}

func (s *bastionForwarding) installNFTablesRules() error {
	cmd := exec.Command(s.nftPath, "-f", "-")
	cmd.Stdin = strings.NewReader(s.nftablesRules())
	output, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("nft ruleset: %w: %s", err, strings.TrimSpace(string(output)))
	}
	s.nftTableCreated = true
	return nil
}

func (s *bastionForwarding) nftablesRules() string {
	return fmt.Sprintf(`add table ip %s
add chain ip %s forward { type filter hook forward priority filter; policy accept; }
add chain ip %s postrouting { type nat hook postrouting priority srcnat; policy accept; }
add rule ip %s forward iifname %q oifname %q ip saddr %s/32 accept
add rule ip %s forward iifname %q oifname %q ip daddr %s/32 ct state established,related accept
add rule ip %s postrouting ip saddr %s/32 oifname %q masquerade
`, s.nftTable, s.nftTable, s.nftTable, s.nftTable,
		s.wgInterface, s.uplink, s.peerIP,
		s.nftTable, s.uplink, s.wgInterface, s.peerIP,
		s.nftTable, s.peerIP, s.uplink)
}

func (s *bastionForwarding) Close() error {
	var cleanupErrors []error
	if s.nftTableCreated {
		output, err := exec.Command(s.nftPath, "delete", "table", "ip", s.nftTable).CombinedOutput()
		if err != nil {
			cleanupErrors = append(cleanupErrors, fmt.Errorf("delete nft table %s: %w: %s", s.nftTable, err, strings.TrimSpace(string(output))))
		}
	}
	if s.forwardJump {
		cleanupErrors = appendIfError(cleanupErrors, s.run("-D", "FORWARD", "-j", s.forwardChain))
	}
	if s.forwardCreated {
		cleanupErrors = appendIfError(cleanupErrors, s.run("-F", s.forwardChain))
		cleanupErrors = appendIfError(cleanupErrors, s.run("-X", s.forwardChain))
	}
	if s.natJump {
		cleanupErrors = appendIfError(cleanupErrors, s.run("-t", "nat", "-D", "POSTROUTING", "-j", s.natChain))
	}
	if s.natCreated {
		cleanupErrors = appendIfError(cleanupErrors, s.run("-t", "nat", "-F", s.natChain))
		cleanupErrors = appendIfError(cleanupErrors, s.run("-t", "nat", "-X", s.natChain))
	}
	if s.previousState != "1" {
		if err := os.WriteFile(ipForwardPath, []byte(s.previousState+"\n"), 0644); err != nil {
			cleanupErrors = append(cleanupErrors, fmt.Errorf("restore IPv4 forwarding state: %w", err))
		}
	}
	return errors.Join(cleanupErrors...)
}

func appendIfError(current []error, err error) []error {
	if err != nil {
		return append(current, err)
	}
	return current
}
