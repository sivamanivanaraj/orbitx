package main

import (
	"bufio"
	"crypto/rand"
	_ "embed"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
	"golang.org/x/term"
)

const (
	defaultHost       = "192.168.100.1"
	defaultSSHPort    = 2222
	defaultSSHUser    = "root"
	remoteDir         = "/data/local/tmp"
	wifiHelperPath    = remoteDir + "/orbitx-wifi-on.sh"
	androidMainClass  = "local.orbitx.wifimode.WifiModeControl"
	wifiScanTimeout   = 25 * time.Second
	remoteExecTimeout = 30 * time.Second
)

//go:embed assets/wifi-mode.dex
var androidWiFiModeDex []byte

//go:embed assets/wifi-on.sh
var wifiOnScript []byte

type network struct {
	SSID    string
	Secured bool
	Quality string
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "wifi-mode:", err)
		os.Exit(1)
	}
}

func run() error {
	mode := flag.String("m", "", "Mode: h (start/restart hotspot), w (connect Wi-Fi), off (stop hotspot), status")
	ssidFlag := flag.String("s", "", "SSID (Wi-Fi mode scans/selects when omitted)")
	passwordFlag := flag.String("p", "", "Network password (prefer ORBITX_WIFI_PASSWORD / ORBITX_AP_PASSWORD)")
	securityFlag := flag.String("security", "auto", "Security: auto, wpa2, or open")
	hostFlag := flag.String("host", envOrDefault("ORBITX_SSH_HOST", defaultHost), "SSH host")
	portFlag := flag.Int("port", defaultSSHPort, "SSH port (or ORBITX_SSH_PORT)")
	userFlag := flag.String("user", envOrDefault("ORBITX_SSH_USER", defaultSSHUser), "SSH user")
	knownHostsFlag := flag.String("known-hosts", "", "SSH known_hosts file (defaults to ~/.ssh/known_hosts)")
	flag.Parse()

	modeValue := strings.ToLower(strings.TrimSpace(*mode))
	if modeValue == "" {
		return errors.New("-m is required: h, w, off, or status")
	}
	switch modeValue {
	case "w", "wifi", "h", "hotspot", "restart", "off", "stop", "status":
	default:
		return fmt.Errorf("unsupported mode %q; choose h, w, off, or status", modeValue)
	}

	port := *portFlag
	if value := os.Getenv("ORBITX_SSH_PORT"); value != "" && port == defaultSSHPort {
		parsed, err := strconv.Atoi(value)
		if err != nil || parsed < 1 || parsed > 65535 {
			return fmt.Errorf("invalid ORBITX_SSH_PORT %q", value)
		}
		port = parsed
	}
	knownHostsPath := *knownHostsFlag
	if knownHostsPath == "" {
		knownHostsPath = envOrDefault("ORBITX_SSH_KNOWN_HOSTS", defaultKnownHostsPath())
	}

	client, err := connectSSH(*hostFlag, port, *userFlag, knownHostsPath)
	if err != nil {
		return err
	}
	defer client.Close()

	switch modeValue {
	case "w", "wifi":
		ssid := firstNonEmpty(*ssidFlag, os.Getenv("ORBITX_WIFI_SSID"))
		password := firstNonEmpty(*passwordFlag, os.Getenv("ORBITX_WIFI_PASSWORD"))
		security := securityFromEnv(*securityFlag, os.Getenv("ORBITX_WIFI_SECURITY"))
		return connectWiFi(client, ssid, password, security)
	case "h", "hotspot", "restart":
		ssid := firstNonEmpty(*ssidFlag, os.Getenv("ORBITX_AP_SSID"))
		password := firstNonEmpty(*passwordFlag, os.Getenv("ORBITX_AP_PASSWORD"))
		security := securityFromEnv(*securityFlag, os.Getenv("ORBITX_AP_SECURITY"))
		return startHotspot(client, ssid, password, security)
	case "off", "stop":
		return stopHotspot(client)
	case "status":
		return showStatus(client)
	default:
		return fmt.Errorf("unsupported mode %q; choose h, w, off, or status", modeValue)
	}
}

func connectWiFi(client *ssh.Client, ssid, password, security string) error {
	security = normalizeSecurity(security)
	if security == "" {
		return errors.New("security must be auto, wpa2, or open")
	}

	var selected network
	var err error
	if ssid == "" || (security == "auto" && password == "") {
		networks, scanErr := scanNetworks(client)
		if scanErr != nil || len(networks) == 0 {
			if scanErr == nil {
				scanErr = errors.New("scan returned no named networks")
			}
			if !term.IsTerminal(int(os.Stdin.Fd())) {
				return fmt.Errorf("scanning Wi-Fi networks: %w; provide -s SSID and -security wpa2 or open", scanErr)
			}
			fmt.Fprintf(os.Stderr, "Wi-Fi scan unavailable (%v); enter network details manually.\n", scanErr)
			ssid, security, err = promptWiFiDetails(ssid, security, os.Stdin, os.Stderr)
			if err != nil {
				return fmt.Errorf("manual Wi-Fi entry: %w", err)
			}
		} else {
			if ssid == "" {
				selected, err = chooseNetwork(networks, os.Stdin, os.Stdout)
				if err != nil {
					return err
				}
				ssid = selected.SSID
			} else {
				matches := matchingNetworks(networks, ssid)
				if len(matches) == 0 {
					return fmt.Errorf("SSID %q was not found in the scan; pass -security open or -security wpa2 to use it anyway", ssid)
				}
				selected = matches[0]
				for _, match := range matches[1:] {
					if match.Secured {
						selected = match
						break
					}
				}
			}
			if security == "auto" {
				if selected.Secured {
					security = "wpa2"
				} else {
					security = "open"
				}
			}
		}
	}

	if strings.TrimSpace(ssid) == "" || strings.ContainsAny(ssid, "\r\n") {
		return errors.New("SSID must be non-empty and contain no newline")
	}
	if security == "auto" {
		if password != "" {
			security = "wpa2"
		} else {
			return errors.New("could not determine network security; pass -security open or -security wpa2")
		}
	}
	if security == "open" && password != "" {
		return errors.New("password was supplied for an open network")
	}
	if security == "wpa2" && password == "" {
		var err error
		password, err = promptPassword("Wi-Fi password: ")
		if err != nil {
			return err
		}
	}

	if err := validateWiFiCredentials(ssid, password, security); err != nil {
		return err
	}
	runID, err := randomHex(8)
	if err != nil {
		return fmt.Errorf("creating run ID: %w", err)
	}
	credentialsPath := remoteDir + "/orbitx-wifi-credentials-" + runID
	logPath := remoteDir + "/orbitx-wifi-on-" + runID + ".log"

	if len(wifiOnScript) == 0 {
		return errors.New("embedded Wi-Fi helper is empty")
	}
	if err := writeRemoteFile(client, wifiHelperPath, wifiOnScript, "700"); err != nil {
		return fmt.Errorf("uploading embedded Wi-Fi helper: %w", err)
	}
	if err := writeRemoteFile(client, credentialsPath, []byte(ssid+"\n"+password+"\n"), "600"); err != nil {
		return fmt.Errorf("staging Wi-Fi credentials: %w", err)
	}

	worker := fmt.Sprintf("/system/bin/sh %s --apply %s %s",
		shellQuote(wifiHelperPath), shellQuote(credentialsPath), shellQuote(logPath))
	pid, err := launchWorker(client, worker, logPath)
	if err != nil {
		_, _ = runRemote(client, "rm -f "+shellQuote(credentialsPath))
		return fmt.Errorf("launching Wi-Fi setup: %w", err)
	}
	fmt.Printf("Wi-Fi setup launched for %q (PID %s).\n", ssid, pid)
	fmt.Printf("The helper stops hotspot mode and continues after SSH disconnects.\nLog: %s\n", logPath)
	fmt.Println("Check the log for association and DHCP success; process launch alone is not a connection.")
	return nil
}

func startHotspot(client *ssh.Client, ssid, password, security string) error {
	if len(androidWiFiModeDex) == 0 {
		return errors.New("embedded Android Wi-Fi controller is empty")
	}
	security = normalizeSecurity(security)
	if ssid == "" {
		if password != "" {
			return errors.New("an AP password cannot be used without -s; omit both to restore the saved hotspot profile")
		}
		if security != "auto" {
			return errors.New("security is only applicable when setting a new hotspot SSID")
		}
	} else {
		if strings.TrimSpace(ssid) == "" || strings.ContainsAny(ssid, "\r\n") {
			return errors.New("hotspot SSID must be non-empty and contain no newline")
		}
		if security == "auto" {
			security = "wpa2"
		}
		if security == "open" {
			if password != "" {
				return errors.New("password was supplied for an open hotspot")
			}
		} else if security == "wpa2" {
			if password == "" {
				var err error
				password, err = promptPassword("Hotspot password (8-63 characters): ")
				if err != nil {
					return err
				}
			}
		} else {
			return errors.New("hotspot security must be wpa2 or open")
		}
		if err := validateWiFiCredentials(ssid, password, security); err != nil {
			return err
		}
	}

	runID, err := randomHex(8)
	if err != nil {
		return fmt.Errorf("creating run ID: %w", err)
	}
	dexPath := remoteDir + "/orbitx-wifi-mode-" + runID + ".dex"
	logPath := remoteDir + "/orbitx-wifi-mode-" + runID + ".log"
	if err := writeRemoteFile(client, dexPath, androidWiFiModeDex, "644"); err != nil {
		return fmt.Errorf("uploading embedded Android controller: %w", err)
	}

	action := "hotspot-existing"
	var credentialsPath string
	if ssid != "" {
		action = "hotspot"
		credentialsPath = remoteDir + "/orbitx-ap-credentials-" + runID
		if err := writeRemoteFile(client, credentialsPath, []byte(ssid+"\n"+password+"\n"), "600"); err != nil {
			return fmt.Errorf("staging hotspot credentials: %w", err)
		}
	}

	javaCommand := "CLASSPATH=" + shellQuote(dexPath) + " /system/bin/app_process /system/bin " +
		shellQuote(androidMainClass) + " " + action
	if credentialsPath != "" {
		javaCommand += " " + shellQuote(credentialsPath)
	}
	worker := hotspotWorkerCommand(javaCommand, dexPath, credentialsPath)
	pid, err := launchWorker(client, worker, logPath)
	if err != nil {
		if credentialsPath != "" {
			_, _ = runRemote(client, "rm -f "+shellQuote(credentialsPath))
		}
		return fmt.Errorf("launching Android hotspot operation: %w", err)
	}
	if ssid == "" {
		fmt.Printf("Hotspot restart launched with the saved profile (PID %s).\n", pid)
	} else {
		fmt.Printf("Hotspot restart launched for %q (PID %s).\n", ssid, pid)
	}
	fmt.Printf("Android's Wi-Fi service will manage hostapd, bridge, and DHCP.\nLog: %s\n", logPath)
	fmt.Println("A hotspot change may drop SSH; reconnect to inspect the log and hotspot state.")
	return nil
}

func stopHotspot(client *ssh.Client) error {
	runID, err := randomHex(8)
	if err != nil {
		return fmt.Errorf("creating run ID: %w", err)
	}
	dexPath := remoteDir + "/orbitx-wifi-mode-" + runID + ".dex"
	logPath := remoteDir + "/orbitx-wifi-mode-" + runID + ".log"
	if err := writeRemoteFile(client, dexPath, androidWiFiModeDex, "644"); err != nil {
		return fmt.Errorf("uploading embedded Android controller: %w", err)
	}
	worker := "CLASSPATH=" + shellQuote(dexPath) + " /system/bin/app_process /system/bin " +
		shellQuote(androidMainClass) + " stop"
	worker += "; result=$?; rm -f " + shellQuote(dexPath) + "; exit $result"
	pid, err := launchWorker(client, worker, logPath)
	if err != nil {
		return fmt.Errorf("launching hotspot stop: %w", err)
	}
	fmt.Printf("Hotspot stop launched (PID %s). Log: %s\n", pid, logPath)
	return nil
}

func showStatus(client *ssh.Client) error {
	out, err := runRemote(client, "service call wifi 30; result=$?; getprop init.svc.hostapd; exit $result")
	if err != nil {
		return fmt.Errorf("querying Android Wi-Fi state: %w: %s", err, strings.TrimSpace(string(out)))
	}
	fmt.Print(string(out))
	return nil
}

func scanNetworks(client *ssh.Client) ([]network, error) {
	out, err := runRemoteTimeout(client, "iwlist wlan0 scan 2>&1", wifiScanTimeout)
	if err != nil {
		return nil, fmt.Errorf("%w: %s", err, strings.TrimSpace(string(out)))
	}
	networks := parseScanResults(string(out))
	if len(networks) == 0 {
		return nil, fmt.Errorf("no named networks found in iwlist output: %s", strings.TrimSpace(string(out)))
	}
	return networks, nil
}

func parseScanResults(output string) []network {
	var networks []network
	var current *network
	flush := func() {
		if current != nil && current.SSID != "" {
			networks = append(networks, *current)
		}
	}
	for _, line := range strings.Split(output, "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "Cell ") && strings.Contains(line, "Address:") {
			flush()
			current = &network{}
			continue
		}
		if current == nil {
			continue
		}
		if strings.HasPrefix(line, "Encryption key:") {
			value := strings.TrimSpace(strings.TrimPrefix(line, "Encryption key:"))
			current.Secured = strings.EqualFold(value, "on")
		}
		if strings.HasPrefix(line, "Quality=") {
			value := strings.TrimPrefix(line, "Quality=")
			if end := strings.IndexAny(value, " \t"); end >= 0 {
				value = value[:end]
			}
			current.Quality = value
		}
		if strings.HasPrefix(line, "ESSID:") {
			raw := strings.TrimSpace(strings.TrimPrefix(line, "ESSID:"))
			if parsed, err := strconv.Unquote(raw); err == nil {
				current.SSID = parsed
			} else {
				current.SSID = strings.Trim(raw, `"`)
			}
		}
	}
	flush()
	return networks
}

func chooseNetwork(networks []network, input io.Reader, output io.Writer) (network, error) {
	fmt.Fprintln(output, "Visible Wi-Fi networks:")
	for i, item := range networks {
		security := "open"
		if item.Secured {
			security = "secured"
		}
		fmt.Fprintf(output, "%d) %s [%s]", i+1, item.SSID, security)
		if item.Quality != "" {
			fmt.Fprintf(output, " quality=%s", item.Quality)
		}
		fmt.Fprintln(output)
	}
	fmt.Fprint(output, "Select network number: ")
	reader := bufio.NewReader(input)
	line, err := reader.ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return network{}, err
	}
	index, err := strconv.Atoi(strings.TrimSpace(line))
	if err != nil || index < 1 || index > len(networks) {
		return network{}, fmt.Errorf("network selection must be between 1 and %d", len(networks))
	}
	return networks[index-1], nil
}

func promptWiFiDetails(ssid, security string, input io.Reader, output io.Writer) (string, string, error) {
	reader := bufio.NewReader(input)
	if ssid == "" {
		var err error
		ssid, err = readPromptLine(reader, output, "SSID: ")
		if err != nil {
			return "", "", err
		}
	}
	if security == "auto" {
		value, err := readPromptLine(reader, output, "Security (wpa2/open) [wpa2]: ")
		if err != nil {
			return "", "", err
		}
		if strings.TrimSpace(value) == "" {
			value = "wpa2"
		}
		security = normalizeSecurity(value)
		if security != "open" && security != "wpa2" {
			return "", "", errors.New("security must be wpa2 or open")
		}
	}
	if strings.TrimSpace(ssid) == "" || strings.ContainsAny(ssid, "\r\n") {
		return "", "", errors.New("SSID must be non-empty and contain no newline")
	}
	return ssid, security, nil
}

func readPromptLine(reader *bufio.Reader, output io.Writer, prompt string) (string, error) {
	fmt.Fprint(output, prompt)
	line, err := reader.ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return "", err
	}
	return strings.TrimRight(line, "\r\n"), nil
}

func matchingNetworks(networks []network, ssid string) []network {
	var matches []network
	for _, item := range networks {
		if item.SSID == ssid {
			matches = append(matches, item)
		}
	}
	return matches
}

func validateWiFiCredentials(ssid, password, security string) error {
	if len([]byte(ssid)) > 32 {
		return errors.New("SSID exceeds the 32-byte Wi-Fi limit")
	}
	if strings.ContainsAny(password, "\r\n") {
		return errors.New("password must not contain newline characters")
	}
	switch security {
	case "open":
		if password != "" {
			return errors.New("open networks must not have a password")
		}
	case "wpa2":
		if len(password) == 64 {
			if _, err := hex.DecodeString(password); err != nil {
				return errors.New("64-character WPA2 PSK must be hexadecimal")
			}
			return nil
		}
		if len(password) < 8 || len(password) > 63 {
			return errors.New("WPA2 passphrase must be 8-63 characters or a 64-digit hexadecimal PSK")
		}
	default:
		return fmt.Errorf("unsupported security %q", security)
	}
	return nil
}

func normalizeSecurity(value string) string {
	value = strings.ToLower(strings.TrimSpace(value))
	if value == "" {
		return "auto"
	}
	switch value {
	case "auto", "wpa2", "open":
		return value
	default:
		return ""
	}
}

func securityFromEnv(flagValue, envValue string) string {
	if flagValue == "" || (strings.EqualFold(strings.TrimSpace(flagValue), "auto") && envValue != "") {
		return envValue
	}
	return flagValue
}

func connectSSH(host string, port int, username, knownHostsPath string) (*ssh.Client, error) {
	if strings.TrimSpace(host) == "" || strings.TrimSpace(username) == "" {
		return nil, errors.New("SSH host and user are required")
	}
	if port < 1 || port > 65535 {
		return nil, fmt.Errorf("invalid SSH port %d", port)
	}
	if err := ensureKnownHostsFile(knownHostsPath); err != nil {
		return nil, err
	}
	hostKeyCallback, err := knownhosts.New(knownHostsPath)
	if err != nil {
		return nil, fmt.Errorf("loading SSH known_hosts %q: %w", knownHostsPath, err)
	}

	password := os.Getenv("ORBITX_SSH_PASSWORD")
	if password == "" {
		password, err = promptPassword(fmt.Sprintf("%s@%s:%d SSH password: ", username, host, port))
		if err != nil {
			return nil, err
		}
	}
	config := &ssh.ClientConfig{
		User: username,
		Auth: []ssh.AuthMethod{
			ssh.Password(password),
			ssh.KeyboardInteractive(func(_, _ string, questions []string, _ []bool) ([]string, error) {
				answers := make([]string, len(questions))
				for i := range answers {
					answers[i] = password
				}
				return answers, nil
			}),
		},
		HostKeyCallback: hostKeyCallback,
		Timeout:         10 * time.Second,
	}
	client, err := ssh.Dial("tcp", net.JoinHostPort(host, strconv.Itoa(port)), config)
	if err != nil {
		return nil, fmt.Errorf("connecting to %s@%s:%d: %w (verify the host key is in %s)", username, host, port, err, knownHostsPath)
	}
	return client, nil
}

func ensureKnownHostsFile(path string) error {
	if path == "" {
		return errors.New("SSH known_hosts path is empty")
	}
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return fmt.Errorf("creating known_hosts directory: %w", err)
	}
	file, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return fmt.Errorf("opening known_hosts file %q: %w", path, err)
	}
	return file.Close()
}

func writeRemoteFile(client *ssh.Client, path string, contents []byte, mode string) error {
	encoded := base64.StdEncoding.EncodeToString(contents)
	encodedPath := path + ".b64"
	initCommand := "/system/bin/busybox rm -f " + shellQuote(encodedPath) + " " + shellQuote(path) +
		" && umask 077 && /system/bin/busybox printf '' > " + shellQuote(encodedPath) +
		" && /system/bin/busybox chmod 600 " + shellQuote(encodedPath)
	if out, err := runRemote(client, initCommand); err != nil {
		return fmt.Errorf("initializing remote file upload: %w: %s", err, strings.TrimSpace(string(out)))
	}

	const chunkSize = 768
	chunkCount := (len(encoded) + chunkSize - 1) / chunkSize
	for offset, chunkNumber := 0, 1; offset < len(encoded); offset, chunkNumber = offset+chunkSize, chunkNumber+1 {
		end := offset + chunkSize
		if end > len(encoded) {
			end = len(encoded)
		}
		command := remoteWriteChunkCommand(encodedPath, encoded[offset:end])
		if out, err := runRemote(client, command); err != nil {
			cleanupErr := cleanupRemoteWrite(client, encodedPath, path)
			if cleanupErr != nil {
				return fmt.Errorf("writing remote file chunk %d/%d: %w: %s (cleanup failed: %v)",
					chunkNumber, chunkCount, err, strings.TrimSpace(string(out)), cleanupErr)
			}
			return fmt.Errorf("writing remote file chunk %d/%d: %w: %s",
				chunkNumber, chunkCount, err, strings.TrimSpace(string(out)))
		}
	}

	if out, err := runRemote(client, remoteWriteCommand(encodedPath, path, mode, len(contents))); err != nil {
		cleanupErr := cleanupRemoteWrite(client, encodedPath, path)
		if cleanupErr != nil {
			return fmt.Errorf("remote file write failed: %w: %s (cleanup failed: %v)",
				err, strings.TrimSpace(string(out)), cleanupErr)
		}
		return fmt.Errorf("remote file write failed: %w: %s", err, strings.TrimSpace(string(out)))
	}
	if out, err := runRemote(client, "/system/bin/busybox rm -f "+shellQuote(encodedPath)); err != nil {
		return fmt.Errorf("removing encoded temporary file: %w: %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

func remoteWriteChunkCommand(encodedPath, chunk string) string {
	return "/system/bin/busybox printf '%s' " + shellQuote(chunk) + " >> " + shellQuote(encodedPath)
}

func remoteWriteCommand(encodedPath, path, mode string, size int) string {
	quotedPath := shellQuote(path)
	quotedEncodedPath := shellQuote(encodedPath)
	return "/system/bin/busybox base64 -d < " + quotedEncodedPath + " > " + quotedPath +
		" && /system/bin/busybox chmod " + mode + " " + quotedPath +
		" && actual=$(/system/bin/busybox wc -c < " + quotedPath + " | /system/bin/busybox awk '{print $1}')" +
		" && [ \"$actual\" = " + shellQuote(strconv.Itoa(size)) + " ] || { /system/bin/busybox rm -f " +
		quotedPath + " " + quotedEncodedPath + "; /system/bin/busybox printf 'remote file verification failed (expected " +
		strconv.Itoa(size) + " bytes, got %s)\\n' \"$actual\" >&2; exit 1; }"
}

func cleanupRemoteWrite(client *ssh.Client, encodedPath, path string) error {
	command := "/system/bin/busybox rm -f " + shellQuote(encodedPath) + " " + shellQuote(path)
	_, err := runRemote(client, command)
	return err
}

func launchWorker(client *ssh.Client, worker, logPath string) (string, error) {
	remoteCommand := launchWorkerCommand(worker, logPath)
	out, err := runRemoteTimeout(client, remoteCommand, remoteExecTimeout)
	if err != nil {
		return "", fmt.Errorf("%w: %s", err, strings.TrimSpace(string(out)))
	}
	pid := strings.TrimSpace(string(out))
	parsedPID, parseErr := strconv.Atoi(pid)
	if parseErr != nil || parsedPID <= 0 {
		return "", fmt.Errorf("remote worker did not start: %s", pid)
	}
	return pid, nil
}

func launchWorkerCommand(worker, logPath string) string {
	quotedLogPath := shellQuote(logPath)
	return "umask 077 && /system/bin/busybox printf '' > " + quotedLogPath +
		" && /system/bin/busybox chown 0:2000 " + quotedLogPath +
		" && /system/bin/busybox chmod 640 " + quotedLogPath +
		" && { /system/bin/busybox nohup /system/bin/sh -c " + shellQuote(worker) +
		" </dev/null >>" + quotedLogPath + " 2>&1 & /system/bin/busybox printf '%s\\n' \"$!\"; }"
}

func hotspotWorkerCommand(javaCommand, dexPath, credentialsPath string) string {
	worker := stopWifiClientForHotspotCommand() + " && " + javaCommand
	worker += "; result=$?; if [ \"$result\" -eq 0 ]; then " + waitForHotspotCommand() + "; result=$?; fi"
	worker += "; /system/bin/busybox rm -f " + shellQuote(dexPath)
	if credentialsPath != "" {
		worker += " " + shellQuote(credentialsPath)
	}
	worker += "; exit $result"
	return worker
}

func stopWifiClientForHotspotCommand() string {
	processIDs := "ps | /system/bin/busybox grep '[w]pa_supplicant' | /system/bin/busybox awk '$8 != \"Z\" {print $2}'"
	return "/system/bin/setprop ctl.stop wpa_supplicant || /system/bin/busybox printf 'WARNING: could not request wpa_supplicant stop\\n' >&2; " +
		"if [ -x /system/bin/dhcpcd ]; then /system/bin/dhcpcd -k wlan0 >/dev/null 2>&1 || true; fi; " +
		"for pid in $(" + processIDs + "); do kill \"$pid\" 2>/dev/null || true; done; " +
		"elapsed=0; supplicant_stopped=0; while [ \"$elapsed\" -lt 10 ]; do pids=$(" + processIDs + "); " +
		"if [ -z \"$pids\" ]; then supplicant_stopped=1; break; fi; sleep 1; elapsed=$((elapsed + 1)); done; " +
		"if [ \"$supplicant_stopped\" -ne 1 ]; then /system/bin/busybox printf " +
		"'ERROR: wpa_supplicant did not stop before hotspot startup\\n' >&2; false; fi"
}

func waitForHotspotCommand() string {
	hostapdPIDs := "ps | /system/bin/busybox grep '[h]ostapd' | /system/bin/busybox awk '$8 != \"Z\" {print $2; exit}'"
	return "elapsed=0; hotspot_ready=0; while [ \"$elapsed\" -lt 15 ]; do hostapd_pid=$(" + hostapdPIDs + "); " +
		"if [ -n \"$hostapd_pid\" ]; then /system/bin/busybox printf 'HOTSPOT_READY pid=%s\\n' \"$hostapd_pid\"; " +
		"hotspot_ready=1; break; fi; sleep 1; elapsed=$((elapsed + 1)); done; " +
		"if [ \"$hotspot_ready\" -ne 1 ]; then /system/bin/busybox printf " +
		"'ERROR: Android reports AP enabled but hostapd is not running\\n' >&2; false; fi"
}

func runRemote(client *ssh.Client, command string) ([]byte, error) {
	return runRemoteTimeout(client, command, remoteExecTimeout)
}

func runRemoteTimeout(client *ssh.Client, command string, timeout time.Duration) ([]byte, error) {
	session, err := client.NewSession()
	if err != nil {
		return nil, fmt.Errorf("opening remote session: %w", err)
	}
	defer session.Close()
	var timedOut atomic.Bool
	timer := time.AfterFunc(timeout, func() {
		timedOut.Store(true)
		_ = session.Close()
	})
	out, runErr := session.CombinedOutput(command)
	timer.Stop()
	if timedOut.Load() {
		return out, fmt.Errorf("remote command exceeded %s", timeout)
	}
	if runErr != nil {
		return out, fmt.Errorf("remote command failed: %w", runErr)
	}
	return out, nil
}

func promptPassword(label string) (string, error) {
	fmt.Fprint(os.Stderr, label)
	if term.IsTerminal(int(os.Stdin.Fd())) {
		value, err := term.ReadPassword(int(os.Stdin.Fd()))
		fmt.Fprintln(os.Stderr)
		return string(value), err
	}
	reader := bufio.NewReader(os.Stdin)
	value, err := reader.ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return "", err
	}
	return strings.TrimRight(value, "\r\n"), nil
}

func defaultKnownHostsPath() string {
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, ".ssh", "known_hosts")
	}
	if home := firstNonEmpty(os.Getenv("HOME"), os.Getenv("USERPROFILE")); home != "" {
		return filepath.Join(home, ".ssh", "known_hosts")
	}
	current, err := user.Current()
	if err == nil && current.HomeDir != "" {
		return filepath.Join(current.HomeDir, ".ssh", "known_hosts")
	}
	return filepath.Join(".", ".ssh", "known_hosts")
}

func envOrDefault(key, fallback string) string {
	if value := os.Getenv(key); value != "" {
		return value
	}
	return fallback
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if value != "" {
			return value
		}
	}
	return ""
}

func randomHex(bytesCount int) (string, error) {
	data := make([]byte, bytesCount)
	if _, err := rand.Read(data); err != nil {
		return "", err
	}
	return hex.EncodeToString(data), nil
}

func shellQuote(value string) string {
	return "'" + strings.ReplaceAll(value, "'", "'\\''") + "'"
}
