package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseScanResults(t *testing.T) {
	output := `Cell 01 - Address: 00:11:22:33:44:55
                    Quality=51/70  Signal level=-59 dBm
                    Encryption key:on
                    ESSID:"Home WiFi"
          Cell 02 - Address: 00:11:22:33:44:66
                    Quality=38/70  Signal level=-72 dBm
                    Encryption key:off
                    ESSID:"Open Network"
          Cell 03 - Address: 00:11:22:33:44:77
                    Encryption key:on
                    ESSID:""
`

	got := parseScanResults(output)
	if len(got) != 2 {
		t.Fatalf("got %d networks, want 2", len(got))
	}
	if got[0].SSID != "Home WiFi" || !got[0].Secured || got[0].Quality != "51/70" {
		t.Fatalf("unexpected secured network parse: %#v", got[0])
	}
	if got[1].SSID != "Open Network" || got[1].Secured {
		t.Fatalf("unexpected open network parse: %#v", got[1])
	}
}

func TestParseScanResultsEscapedSSID(t *testing.T) {
	got := parseScanResults(`Cell 01 - Address: aa
Encryption key:off
ESSID:"Cafe \"Guest\""
`)
	if len(got) != 1 || got[0].SSID != `Cafe "Guest"` {
		t.Fatalf("unexpected escaped SSID parse: %#v", got)
	}
}

func TestPromptWiFiDetailsWhenScanUnavailable(t *testing.T) {
	var output bytes.Buffer
	ssid, security, err := promptWiFiDetails("", "auto", strings.NewReader("Guest WiFi\nopen\n"), &output)
	if err != nil {
		t.Fatal(err)
	}
	if ssid != "Guest WiFi" || security != "open" {
		t.Fatalf("promptWiFiDetails() = (%q, %q), want (%q, %q)", ssid, security, "Guest WiFi", "open")
	}
}

func TestPromptWiFiDetailsDefaultsToWPA2(t *testing.T) {
	ssid, security, err := promptWiFiDetails("Home WiFi", "auto", strings.NewReader("\n"), &bytes.Buffer{})
	if err != nil {
		t.Fatal(err)
	}
	if ssid != "Home WiFi" || security != "wpa2" {
		t.Fatalf("promptWiFiDetails() = (%q, %q), want (%q, %q)", ssid, security, "Home WiFi", "wpa2")
	}
}

func TestLaunchWorkerCommandUsesBusyBoxPrintf(t *testing.T) {
	const logPath = "/data/local/tmp/test.log"
	command := launchWorkerCommand("echo ready", logPath)
	for _, expected := range []string{
		"/system/bin/busybox chown 0:2000 '/data/local/tmp/test.log'",
		"/system/bin/busybox chmod 640 '/data/local/tmp/test.log'",
		`& /system/bin/busybox printf '%s\n' "$!"`,
	} {
		if !strings.Contains(command, expected) {
			t.Errorf("launchWorkerCommand() missing %q: %s", expected, command)
		}
	}
}

func TestHotspotWorkerStopsClientAndChecksHostapd(t *testing.T) {
	command := hotspotWorkerCommand(
		"app_process hotspot",
		"/data/local/tmp/controller.dex",
		"/data/local/tmp/credentials",
	)
	for _, expected := range []string{
		"ctl.stop wpa_supplicant",
		"dhcpcd -k wlan0",
		"ERROR: wpa_supplicant did not stop before hotspot startup",
		"ERROR: Android reports AP enabled but hostapd is not running",
		"/data/local/tmp/controller.dex",
		"/data/local/tmp/credentials",
	} {
		if !strings.Contains(command, expected) {
			t.Errorf("hotspotWorkerCommand() missing %q: %s", expected, command)
		}
	}
}

func TestRemoteWriteChunkCommandUsesBusyBoxPrintf(t *testing.T) {
	command := remoteWriteChunkCommand("/data/local/tmp/controller.dex.b64", "YWJjZA==")
	if !strings.Contains(command, `/system/bin/busybox printf '%s' 'YWJjZA==' >> '/data/local/tmp/controller.dex.b64'`) {
		t.Fatalf("remoteWriteChunkCommand() did not use BusyBox printf: %s", command)
	}
}

func TestRemoteWriteCommandUsesBusyBoxAndVerifiesSize(t *testing.T) {
	command := remoteWriteCommand(
		"/data/local/tmp/controller.dex.b64",
		"/data/local/tmp/controller.dex",
		"644",
		6468,
	)
	for _, expected := range []string{
		"/system/bin/busybox base64 -d < '/data/local/tmp/controller.dex.b64'",
		"/system/bin/busybox wc -c",
		`"$actual" = '6468'`,
		"/system/bin/busybox printf",
	} {
		if !strings.Contains(command, expected) {
			t.Errorf("remoteWriteCommand() missing %q: %s", expected, command)
		}
	}
}

func TestValidateWiFiCredentials(t *testing.T) {
	tests := []struct {
		name     string
		ssid     string
		password string
		security string
		wantErr  bool
	}{
		{name: "open", ssid: "guest", security: "open"},
		{name: "wpa2", ssid: "home", password: "password123", security: "wpa2"},
		{name: "hex psK", ssid: "home", password: strings.Repeat("a", 64), security: "wpa2"},
		{name: "open with password", ssid: "guest", password: "password123", security: "open", wantErr: true},
		{name: "short password", ssid: "home", password: "short", security: "wpa2", wantErr: true},
		{name: "newline", ssid: "home", password: "password\n123", security: "wpa2", wantErr: true},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			err := validateWiFiCredentials(test.ssid, test.password, test.security)
			if (err != nil) != test.wantErr {
				t.Fatalf("validateWiFiCredentials() error = %v, wantErr %v", err, test.wantErr)
			}
		})
	}
}

func TestNormalizeSecurity(t *testing.T) {
	if got := normalizeSecurity("WPA2"); got != "wpa2" {
		t.Fatalf("normalizeSecurity() = %q", got)
	}
	if got := securityFromEnv("auto", "open"); got != "open" {
		t.Fatalf("securityFromEnv() = %q, want open", got)
	}
	if got := normalizeSecurity("unsupported"); got != "" {
		t.Fatalf("unsupported security normalized to %q", got)
	}
	if !strings.Contains(shellQuote("a'b"), `'\''`) {
		t.Fatal("shellQuote did not escape a single quote")
	}
}

func TestDefaultKnownHostsPathUsesCurrentHomeDirectory(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)

	want := filepath.Join(home, ".ssh", "known_hosts")
	if got := defaultKnownHostsPath(); got != want {
		t.Fatalf("defaultKnownHostsPath() = %q, want %q", got, want)
	}
}

func TestEmbeddedWifiHelperMatchesSource(t *testing.T) {
	source, err := os.ReadFile(filepath.Join("..", "..", "wifi-on.sh"))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(wifiOnScript, source) {
		t.Fatal("embedded Wi-Fi helper is out of sync with wifi-on.sh")
	}
}
