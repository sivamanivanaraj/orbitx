# Headless Android dongle

This is an isolated ADB-controlled path for the Android 4.4/API-19 UFI dongle.
It does not replace the Flutter Android app or the Linux executable.

The helper scans/configures Wi-Fi and runs the tunnel through Android's
`VpnService`. The APK service itself is unprivileged; server-role Internet
gateway mode therefore requires a root ADB shell (for example, `adb root`) to
enable IPv4 forwarding and peer-scoped firewall/NAT rules. It does not use or
require an `su` binary. Android requires one-time VPN approval. P2P-only mode
installs only the peer's `10.70.70.250/32` or `10.70.70.251/32` route.

## One-command PowerShell runner

From the repository root, edit `wireguard-go\orbitx.local.config.sh` first.
It supplies the Wi-Fi SSID/password and security type; `ORBITX_UPLINK_MODE=auto`
enables both Wi-Fi and mobile data. Use matching pairing values on the peer.
Keep this local config private.

```powershell
.\run.headless.ps1 -Action setup
```

`setup` builds the headless APK, installs it, copies the CLI/config to the
dongle, then configures Wi-Fi/uplink and starts the VPN. The first run may
require approving Android's VPN prompt. After setup:

```powershell
.\run.headless.ps1 -Action start
.\run.headless.ps1 -Action continue
.\run.headless.ps1 -Action restart
.\run.headless.ps1 -Action stop
.\run.headless.ps1 -Action status
.\run.headless.ps1 -Action logs
.\run.headless.ps1 -Action scan
```

`start` and `continue` are equivalent. The default server role advertises an
Internet gateway only after root forwarding rules are installed. Use
`vpn start -r server` (or set `ORBITX_RESTRICTED=true`) to run P2P-only. The
client role does not provide gateway forwarding. `stop` restores the prior
IPv4-forwarding state and removes OrbitX firewall chains, but leaves Wi-Fi and
mobile data enabled; it disables boot autostart until `start`/`continue` is run
again. The default ADB serial is `19f8a041`; pass `-Serial <adb-serial>` if it
changes.

## Root Wi-Fi client connection

If Android's Wi-Fi service cannot enable the radio, use the root helper to scan
and switch `wlan0` from hotspot mode to Wi-Fi client mode:

```powershell
.\run.headless.ps1 -Action wifi-connect
```

The command copies `pkgs\headless-android\wifi-on.sh` over SSH to
`root@192.168.100.1:2222`, displays the scan results, and prompts for the SSID,
security (`wpa2` or `open`), and a hidden Wi-Fi password. Override the SSH
endpoint with `-WifiSshHost`, `-WifiSshPort`, or `-WifiSshUser` if needed.
The helper uses `iwlist` when available; if scanning is unavailable, you can
still enter a known SSID manually.

This root operation stops the hotspot and changes the system
`wpa_supplicant.conf`; the SSH connection may drop while the dongle connects.
Keep USB ADB attached to check the interface and per-run log at
`/data/local/tmp/orbitx-wifi-on-<run-id>.log`. The
password is not stored in the repository or passed as a process argument; the
helper stages it in a mode-600 temporary file on the device and removes that
file when setup starts. The profile is stored as `system:wifi` with mode 660
for `wpa_supplicant`; its control-socket directory uses `wifi:wifi` with mode
770. The original profile backup uses mode 600; the diagnostic log is
`root:shell` mode 640 so USB ADB can read it.
The helper changes the current runtime only; it does not change boot services,
so whether the dongle stays in client mode after reboot depends on its firmware.
Root, directory write access, and required ownership changes are checked before
stopping the hotspot, and the runner verifies ADB is ready first. SSH connection
setup times out after 10 seconds. Scans,
supplicant startup, authentication, DHCP, and address acquisition all have
finite timeouts. The helper requires the BusyBox `timeout` applet and stops
before changing Wi-Fi if that applet is unavailable.

## Build and configure

From the repository root in PowerShell:

```powershell
.\android\gradlew.bat -p .\pkgs\headless-android assembleDebug
Copy-Item .\wireguard-go\orbitx.local.config.sh.example .\wireguard-go\orbitx.local.config.sh
```

Edit the ignored `orbitx.local.config.sh` with the Wi-Fi SSID/password and
security mode. Keep Wi-Fi and pairing secrets in that local file, not in the
tracked `orbitx.config.sh`. The checked-in VPN fallback is a demo default; set
a unique pairing hash and shared secret locally for real deployments, and use
the same values on the peer.

The ADB helper normalizes Windows CRLF config files using `/system/bin/busybox`,
which is present on the UFI target.

Install the helper and copy the config/script to the dongle:

```powershell
adb install -r .\build\orbitx-headless\app\outputs\apk\debug\app-debug.apk
adb push .\pkgs\headless-android\orbitx-cli.sh /data/local/tmp/orbitx-headless.sh
adb push .\wireguard-go\orbitx.config.sh /data/local/tmp/orbitx.adb.config.sh
adb push .\wireguard-go\orbitx.local.config.sh /data/local/tmp/orbitx.adb.local.config.sh
adb shell chmod 755 /data/local/tmp/orbitx-headless.sh
adb shell chmod 600 /data/local/tmp/orbitx.adb.config.sh /data/local/tmp/orbitx.adb.local.config.sh
```

The config files contain credentials, so keep their on-device permissions
restricted and do not commit the local override.

The on-device entry point is `/data/local/tmp/orbitx-headless.sh`. Run it from
ADB or another shell with `sh /data/local/tmp/orbitx-headless.sh start`.
Use `continue`, `stop`, `status`, or `logs` as the first argument for the other
VPN actions.
The script is executable by all users; the config files stay shell-owned and
mode `600` so Wi-Fi and pairing secrets are not world-readable. P2P-only mode
can autostart from the APK after approval. Gateway mode is intentionally not
autostarted by the APK because privileged forwarding must be configured by the
root ADB shell controller after boot.

## Scan and connect

```powershell
adb shell sh /data/local/tmp/orbitx-headless.sh wifi-scan
adb shell sh /data/local/tmp/orbitx-headless.sh vpn autostart
adb shell sh /data/local/tmp/orbitx-headless.sh vpn start -r server
```

`wifi-scan` prints visible SSIDs, security types, and signal levels. `vpn
autostart` reads the config files, saves/selects the Wi-Fi network, applies the
configured uplink mode (`auto` by default), and starts the VPN using the
configured role (`server` by default). A server uses Internet gateway mode by
default; `ORBITX_RESTRICTED=true` opts out. Run gateway commands from a root
ADB shell; if adbd is not root, use P2P-only mode. `auto` enables Wi-Fi and mobile data; if
Wi-Fi setup fails, it reports the failure and continues with mobile data only.
Use `wifi-only` to require Wi-Fi or `mobile-only` to skip Wi-Fi setup and use the
SIM data connection.

On the first start, Android shows its VPN-consent dialog. For a screenless
device, inspect the dialog over ADB before approving it:

```powershell
adb shell uiautomator dump /sdcard/window.xml
adb shell cat /sdcard/window.xml
```

Only approve the OrbitX VPN prompt. After it is approved, boot autostart uses
the app-private saved configuration. Check status, stop (which also disables boot autostart), or view logs with:

```powershell
adb shell sh /data/local/tmp/orbitx-headless.sh vpn status
adb shell sh /data/local/tmp/orbitx-headless.sh vpn stop
adb shell sh /data/local/tmp/orbitx-headless.sh vpn logs
```

The status command reports the WireGuard handshake state, Android Wi-Fi state,
and active routes. `CONNECTED` means a recent peer handshake; `CONNECTING`
means the VPN service may be running but no recent peer handshake exists. Go
engine and WireGuard logs are available under the `OrbitXGo` logcat tag. For
live logs, run `adb logcat -v time -s OrbitXHeadlessVpn OrbitXHeadlessWifi
OrbitXHeadlessBoot OrbitXGo`.

The optional standalone Go CLI remains available, but it requires root and
kernel TUN support; the `VpnService` APK is preferred.

## `wifi-connect` — cross-platform Wi-Fi switch CLI

`cmd/wifi-connect` is a small Go program that connects over SSH to the dongle
(`root@192.168.100.1:2222`) and switches `wlan0` from hotspot to Wi-Fi client
mode — without ADB. It reads `ORBITX_WIFI_SSID` and `ORBITX_WIFI_PASSWORD`
from the config files automatically, so you do not need to type them every
time.

The binary works from **Windows**, **Linux**, **macOS**, **Termux (Android)**,
and any platform that has a Go toolchain or can run a pre-built binary. It
embeds `wifi-on.sh` at compile time, so the shell on the dongle is the only
runtime dependency.

### Build

```bash
# From the repository root (requires Go 1.21+)
cd pkgs/headless-android

# Windows (PowerShell)
go build -o ..\..\build\wifi-connect.exe .\cmd\wifi-connect

# Linux / macOS (native)
go build -o ../../build/wifi-connect ./cmd/wifi-connect
```

#### Cross-compile for every target in one go

```powershell
# PowerShell (Windows host)
$targets = @(
    @("windows", "amd64",  ".exe"),
    @("linux",   "amd64",  ""),
    @("linux",   "arm64",  "-arm64"),
    @("linux",   "arm",    "-arm"),      # Termux on 32-bit ARM
    @("darwin",  "amd64",  "-mac-x86"),
    @("darwin",  "arm64",  "-mac-arm64")
)
foreach ($t in $targets) {
    $env:GOOS = $t[0]; $env:GOARCH = $t[1]
    go build -o "..\..\build\wifi-connect$($t[2])" .\cmd\wifi-connect
}
Remove-Item Env:\GOOS, Env:\GOARCH
```

```bash
# Bash / Termux (Linux or macOS host)
for target in \
    "linux/amd64:" "linux/arm64:-arm64" "linux/arm:-arm" \
    "darwin/amd64:-mac-x86" "darwin/arm64:-mac-arm64" \
    "windows/amd64:.exe"; do
  os="${target%%/*}"; rest="${target#*/}"
  arch="${rest%%:*}"; suf="${rest#*:}"
  GOOS="$os" GOARCH="$arch" go build -o "../../build/wifi-connect${suf}" ./cmd/wifi-connect
done
```

### Usage

```text
wifi-connect [flags]

Flags:
  -host        string  Dongle SSH host  (default: 192.168.100.1 or $ORBITX_SSH_HOST)
  -port        int     Dongle SSH port  (default: 2222             or $ORBITX_SSH_PORT)
  -user        string  SSH user         (default: root             or $ORBITX_SSH_USER)
  -ssh-pass    string  SSH password     (default: prompted         or $ORBITX_SSH_PASSWORD)
  -ssid        string  Target SSID      (default: ORBITX_WIFI_SSID from config / env)
  -password    string  Wi-Fi password   (default: ORBITX_WIFI_PASSWORD from config / env)
  -config-dir  string  Dir containing orbitx.config.sh / orbitx.local.config.sh
```

The binary looks for `orbitx.config.sh` and `orbitx.local.config.sh` in the
current directory and in `wireguard-go/` relative to the current directory (or
the binary's directory) so you can run it from anywhere in the repository tree
without extra flags.

**Examples:**

```bash
# From the repository root (auto-reads wireguard-go/orbitx.local.config.sh)
./build/wifi-connect -ssh-pass admin123

# Explicit SSID/password (Termux — no config file available)
./wifi-connect -host 192.168.100.1 -port 2222 -ssh-pass admin123 \
  -ssid "JioFiber-ys3XP" -password "mysecret"

# Environment variables (CI or scripting)
export ORBITX_SSH_PASSWORD=admin123
export ORBITX_WIFI_SSID=JioFiber-ys3XP
export ORBITX_WIFI_PASSWORD=mysecret
./wifi-connect
```

### How it works

1. Connects to the dongle via SSH (password or keyboard-interactive auth).
2. Uploads the embedded `wifi-on.sh` via base64 chunks (avoids SFTP / `cat`
   stdin limitations on Android 4.4's BusyBox SSH server).
3. Passes `ORBITX_WIFI_SSID` and `ORBITX_WIFI_PASSWORD` via base64 into a
   `nohup` background worker on the dongle so setup continues even after the
   hotspot shuts down and the SSH session drops.
4. Exits immediately after launching the background worker. `wifi-on.sh` logs
   to `/data/local/tmp/orbitx-wifi-on-<run-id>.log` on the dongle.

## `wifi-mode` — standalone Android Wi-Fi / hotspot controller

`cmd/wifi-mode` builds a host-side Go executable. It embeds both the existing
Wi-Fi client helper and a small Android 4.4 controller DEX, so no script or APK
needs to be installed separately. The DEX calls Android's `IWifiManager`
service through `app_process`; Android remains responsible for hostapd,
bridging, and DHCP.

Build from `pkgs/headless-android`:

```powershell
Copy-Item .\wifi-on.sh .\cmd\wifi-mode\assets\wifi-on.sh -Force
go build -o ..\..\build\wifi-mode.exe .\cmd\wifi-mode
```

To cross-compile the CLI for Go's non-mobile command-line targets (including
Linux ARMv5, ARMv6, and ARMv7), run this from the repository root:

```powershell
.\pkgs\headless-android\build-wifi-mode-all.ps1
```

By default, binaries are written to `build\wifi-mode-all`; pass `-OutputDir`
to choose another directory. Android, iOS, and WebAssembly targets are skipped.
For Termux on ARM, use the generated `linux-arm` binary matching the device's
ARM version.

The Android controller source is
`cmd\wifi-mode\android\WifiModeControl.java`; its DEX is embedded in the Go
binary. To regenerate that asset with the Android SDK:

```powershell
$tmp = Join-Path $env:TEMP "orbitx-wifi-mode-dex"
$sdk = Join-Path $env:LOCALAPPDATA "Android\Sdk"
New-Item -ItemType Directory -Force "$tmp\classes", "$tmp\dex" | Out-Null
javac -source 8 -target 8 -d "$tmp\classes" .\cmd\wifi-mode\android\WifiModeControl.java
& "$sdk\build-tools\36.1.0\d8.bat" --min-api 19 --output "$tmp\dex" "$tmp\classes\local\orbitx\wifimode\WifiModeControl.class"
Copy-Item "$tmp\dex\classes.dex" .\cmd\wifi-mode\assets\wifi-mode.dex -Force
```

SSH defaults are `root@192.168.100.1:2222`. Set `ORBITX_SSH_PASSWORD` or the
program prompts for it. SSH host keys must already be in the current user's
`~/.ssh/known_hosts` (on Termux, `$HOME/.ssh/known_hosts`). Since the SSH port
is 2222, the entry must be keyed as `[192.168.100.1]:2222`. Verify the
fingerprint before adding the result of `ssh-keyscan -p 2222 192.168.100.1`,
for example with
`ssh-keyscan -p 2222 192.168.100.1 >> $HOME/.ssh/known_hosts`. Use
`--known-hosts /path/to/known_hosts` or `ORBITX_SSH_KNOWN_HOSTS` if the file is
stored elsewhere. Optional variables:
`ORBITX_SSH_HOST`, `ORBITX_SSH_PORT`, `ORBITX_SSH_USER`,
`ORBITX_SSH_KNOWN_HOSTS`.

Examples:

```powershell
# Scans, lists numbered networks, and prompts for the selection/password.
.\build\wifi-mode.exe -m w

# Connect to a specified secured network; password can be supplied through env.
$env:ORBITX_WIFI_PASSWORD = "your-wifi-password"
.\build\wifi-mode.exe -m w -s "Home Wi-Fi"

# Explicitly connect to an open Wi-Fi network.
.\build\wifi-mode.exe -m w -s "Guest Wi-Fi" -security open

# Start/restart the hotspot with a new WPA2 profile.
$env:ORBITX_AP_PASSWORD = "your-hotspot-password"
.\build\wifi-mode.exe -m h -s "OrbitX"

# Start/restart using the saved Android hotspot profile, or stop it.
.\build\wifi-mode.exe -m h
.\build\wifi-mode.exe -m off
.\build\wifi-mode.exe -m status
```

Use `-security open` to create an open hotspot; otherwise a new hotspot uses
WPA2 and prompts for a password if none was supplied. `-m w` switches to the
existing root Wi-Fi helper, which logs association and DHCP results. Hotspot
operations are launched detached because changing the AP may terminate SSH;
the program prints the remote log path and does not report success merely
because a worker started. Worker logs are `root:shell` mode 640 so they can be
read through USB ADB.
If the dongle lacks `iwlist`, an interactive Wi-Fi connection now asks for the
SSID and security type manually; for non-interactive use, pass `-s SSID` and
`-security wpa2` or `-security open`.

## ADOPT to act like tmux but daemonless
```bash
GOOS=linux GOARCH=arm GOARM=7 CGO_ENABLED=0 \
go build -trimpath -ldflags="-s -w" -o adopt-armv7 adopt.go
```