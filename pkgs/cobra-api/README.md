# Cobra API

Cobra API is a headless Android app rooted at this directory. It runs the
OrbitX shell in an app-owned kernel PTY and accepts authenticated GIP v1
connections from OrbitX over loopback.

## Current scope

- Android `targetSdk` 28 (`minSdk` 21), ARM64 and ARMv7.
- One GIP TCP listener on port `18328`, shared by OrbitX, the paired VPN peer,
  and TTS clients on the directly connected RFC1918 LAN.
  OrbitX requires the per-service token and loopback; VPN peers are accepted
  only for the paired `10.70.70.250` / `10.70.70.251` address pair. LAN
  clients may connect without a token but may only send TTS.
- VPN-peer GIP clients can request TTS and allowlisted Android service
  operations. They cannot open a terminal or run shell commands.
- PTY shell I/O, resize, process exit reporting, and cancellation.
- The interactive shell starts in Cobra API's private home directory and uses
  `~ $` as its default prompt.
- Non-interactive shell commands run under Cobra API's app UID with a
  60-second timeout and 1 MiB output limit. PTY stdout and stderr are combined.
- The Aran UI's installed-app list, icons, launches, and uninstall actions use
  Aran's own Android package-manager bridge and do not depend on Cobra API.
  Cobra-originated installed-app commands, as well as VPN and FRP operations,
  still use correlated GIP `MsgCommand` / `MsgResponse` requests and are
  dispatched to Aran's Android platform handlers.
- Bundled `tts` Go client. The Cobra shell exports `COBRA_API_ADDR` and
  `COBRA_API_TOKEN`, so `tts "hello"` sends its `MsgTTSRequest` through Cobra
  API to OrbitX's native TTS implementation. If OrbitX's UI is visible, the
  existing animated visualizer and word-highlighted subtitle remain active.
  Otherwise Cobra API wakes OrbitX's short-lived Kotlin packet service; it
  receives GIP requests and speaks without starting a headless Flutter engine,
  then stops after queued speech and packets are complete.
  Aran Settings can grant overlay access and choose between a tap-to-open
  prompt and an automatic loading overlay. If automatic Activity launch is
  blocked by Android, the prompt is used; choosing to open Aran leaves the GIP
  packet unacknowledged so the visible Flutter client handles it.
- CLI package-manager behavior is **deferred**. The shell runs with Cobra
  API's normal Android app privileges; it is not root and does not invoke
  Android's privileged package manager.

OrbitX (`com.sivamaniv.aran`) obtains a short-lived GIP token through a
signature-protected bound service from Cobra API (`com.sivamaniv.cobra`). Both
apps must be signed with the same certificate. Install Cobra API before OrbitX
so Android has registered Cobra API's signature-level binding permission.

## Build and install

From the repository root in PowerShell:

```powershell
.\android\gradlew.bat -p .\pkgs\cobra-api assembleDebug
adb install -r .\build\cobra-api\app\outputs\apk\debug\app-debug.apk
```

The build requires the Android SDK/NDK and Go. Release builds reuse OrbitX's
local `android\key.properties` signing configuration when present.

The listener uses port `18328`, below Android's normal ephemeral TCP port range,
to avoid collisions with outbound connections. The port and local session token
are returned to OrbitX only after package identity and signing-certificate verification.
VPN-peer requests must arrive over the paired VPN address path; the local
session token is never shared with that peer. LAN TTS clients must connect
from an RFC1918 address on the same directly connected subnet. The GIP TCP
connection is not encrypted, so use LAN access only on a trusted network and
never expose the port through internet port forwarding.

To use TTS from a Windows machine on the same LAN, run the client without a
token:

```powershell
go run .\main.go -tcp 192.168.29.251:18328 "hello world"
```

Replace `192.168.29.251` with Cobra API's current LAN address. LAN clients are
limited to TTS; they cannot open a terminal or run commands. Any device on
that subnet can send TTS requests.

On the paired peer, a GIP-aware client can send TTS to this device's VPN IP:

```sh
tts --peer --tcp 10.70.70.250:18328 "hello from the peer"
```

Use `10.70.70.251` instead when that is this device's VPN address. Cobra API
wakes OrbitX's Kotlin packet service when a request arrives; OrbitX does not
need to keep its UI or a persistent controller connection running.

Command output is returned as UTF-8 text. Interactive terminal output remains
binary GIP `MsgTTYOutput` data so xterm control sequences are preserved.

## VPN behavior

OrbitX remains in the VPN's disallowed-application list, so its own traffic
bypasses the VPN. Cobra API's package (`com.sivamaniv.cobra`) is not
disallowed, so its outbound traffic remains subject to the VPN. Local GIP
loopback traffic is independent of that outbound routing policy.

## PTY notes

The service creates `/system/bin/sh -i` with a native PTY and runs it under
Cobra API's app UID. The initial working directory is restricted to Cobra API's
private home directory. The shell may then `cd` according to normal
app-UID filesystem permissions. PTY stdout and stderr share the terminal
stream, as expected by xterm.
