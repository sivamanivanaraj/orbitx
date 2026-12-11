package main

import (
	"bytes"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

func TestConnectivityRequiresConfiguredFailureThreshold(t *testing.T) {
	var state connectivity

	online, changed := state.observe(true, 2)
	if !online || !changed {
		t.Fatal("first successful probe should report connected")
	}
	online, changed = state.observe(false, 2)
	if !online || changed {
		t.Fatal("one failed probe should not stop OrbitX")
	}
	online, changed = state.observe(false, 2)
	if online || !changed {
		t.Fatal("second consecutive failed probe should report disconnected")
	}
	online, changed = state.observe(true, 2)
	if !online || !changed {
		t.Fatal("successful probe should report reconnection")
	}
}

func TestInternetAvailable(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()

	if !internetAvailable([]string{listener.Addr().String()}, time.Second) {
		t.Fatal("reachable TCP endpoint should be considered online")
	}
	if internetAvailable([]string{"127.0.0.1:1"}, 100*time.Millisecond) {
		t.Fatal("unreachable TCP endpoint should be considered offline")
	}

	ipv6Listener, err := net.Listen("tcp6", "[::1]:0")
	if err == nil {
		defer ipv6Listener.Close()
		if !internetAvailable([]string{ipv6Listener.Addr().String()}, time.Second) {
			t.Fatal("reachable IPv6 TCP endpoint should be considered online")
		}
	}

	noContent := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		writer.WriteHeader(http.StatusNoContent)
	}))
	defer noContent.Close()
	if !internetAvailable([]string{noContent.URL}, time.Second) {
		t.Fatal("HTTP 204 endpoint should be considered online")
	}

	okResponse := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		writer.WriteHeader(http.StatusOK)
	}))
	defer okResponse.Close()
	if internetAvailable([]string{okResponse.URL}, time.Second) {
		t.Fatal("HTTP 200 endpoint should not be considered online")
	}
}

func TestOptionsRejectInvalidProbeAndIntervals(t *testing.T) {
	settings := options{
		binary:           "./orbitx",
		config:           "./orbitx.config.sh",
		shell:            "sh",
		probes:           []string{"not-an-endpoint"},
		interval:         time.Second,
		timeout:          time.Second,
		failureThreshold: 2,
	}
	if err := settings.validate(); err == nil {
		t.Fatal("invalid probe endpoint should be rejected")
	}

	settings.probes = []string{"http://example.test/generate_204"}
	settings.interval = 0
	if err := settings.validate(); err == nil {
		t.Fatal("zero check interval should be rejected")
	}
	settings.interval = time.Second
	settings.probes = []string{"ftp://example.test"}
	if err := settings.validate(); err == nil {
		t.Fatal("unsupported probe URL scheme should be rejected")
	}
}

func TestApplicationCommandSourcesConfigBeforeRunningOrbitX(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("configuration sourcing uses a POSIX shell")
	}

	configPath := t.TempDir() + "/orbitx.config.sh"
	if err := os.WriteFile(configPath, []byte("export ORBITX_MONITOR_TEST_VALUE=configured\n"), 0600); err != nil {
		t.Fatal(err)
	}
	sudoPath := filepath.Join(t.TempDir(), "sudo")
	if err := os.WriteFile(sudoPath, []byte("#!/bin/sh\n[ \"$1\" = \"-E\" ] || exit 2\nshift\nexec \"$@\"\n"), 0700); err != nil {
		t.Fatal(err)
	}
	settings := options{
		binary:      "sh",
		config:      configPath,
		shell:       "sh",
		sudoCommand: sudoPath,
	}
	command := applicationCommand(settings, []string{"-c", `printf %s "$ORBITX_MONITOR_TEST_VALUE"`})
	var output bytes.Buffer
	command.Stdout = &output
	command.Stderr = &output
	if err := command.Run(); err != nil {
		t.Fatal(err)
	}
	if output.String() != "configured" {
		t.Fatalf("config value not passed to OrbitX: got %q", output.String())
	}
}

func TestStopProcessSendsTermination(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("SIGTERM process handling is only supported on Unix")
	}

	t.Setenv("ORBITX_MONITOR_TEST_CHILD", "1")
	child, err := startProcess(exec.Command(os.Args[0], "-test.run=^TestManagedProcessHelper$"))
	if err != nil {
		t.Fatal(err)
	}
	if err := stopProcess(child); err != nil {
		t.Fatal(err)
	}
}

func TestManagedProcessHelper(t *testing.T) {
	if os.Getenv("ORBITX_MONITOR_TEST_CHILD") != "1" {
		return
	}
	for {
		time.Sleep(time.Hour)
	}
}
