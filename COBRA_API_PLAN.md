# Cobra API implementation plan

**Status:** Implementation and build/test work is complete under
`pkgs/cobra-api`. This includes the authenticated OrbitX GIP controller link,
VPN-peer GIP relay, terminal PTY, TTS, shell commands, and GIP-routed Android
service operations. CLI package management is deferred. End-to-end VPN routing
and peer relay still require device testing.

## Goal

Make Cobra API the headless Android backend for OrbitX. OrbitX remains the
user-facing app; it sends service requests to Cobra API over the existing GIP
protocol. Cobra API owns shell/PTY process execution. Android platform
operations are carried over GIP and dispatched by OrbitX to its existing
platform-channel handlers, preserving Android permission and VPN ownership.
OrbitX is excluded from its own VPN as required; Cobra API is not excluded, so
its network traffic uses the VPN.

The VPN's per-app policy is part of the requirement:

- Keep OrbitX (`com.sivamaniv.aran`) in the VPN's disallowed-application list.
  Disallowed apps bypass the VPN; this is not an Android permission grant.
- Keep Cobra API (`com.sivamaniv.cobra`) out of that list so its
  outbound traffic remains subject to the VPN.
- Verify the actual per-app routing behavior on-device. Local IPC and
  Cobra API's outbound network traffic are separate paths.

## Existing project pieces

- `pkgs/headless-android` is a separate Android application with
  `applicationId` `com.shiva2232.orbitx.headless`, `minSdk = 19`, and
  `targetSdk = 28`. It currently builds the VPN engine for `armeabi-v7a` and
  contains a separate VPN-service implementation. The active OrbitX VPN
  service remains in `android/app`; Cobra API does not own VPN lifecycle.
- `pkgs/ipc/cobra-ipc` defines GIP v1 framing, stable message IDs, JSON control
  payloads, and binary payloads. It already defines `MsgTTYOpen`,
  `MsgTTYInput`, `MsgTTYOutput`, `MsgTTYResize`, `MsgTTYClose`, and
  `MsgTTSRequest`.
- Flutter has a Dart GIP implementation in `lib/ipc/ghost_ipc.dart` and
  connection helpers in `lib/ipc/IPC_helper.dart`. The Flutter-owned Unix
  socket remains for OrbitX's own Go child; it is not the app-to-app link.
- On Android, xterm uses Cobra API's PTY. OrbitX maintains one authenticated
  GIP controller connection to Cobra API. VPN peers connect to the same GIP
  listener and Cobra API relays TTS and allowed service commands to OrbitX.

## Target architecture

1. **Cobra API Android service** (implemented)
   - Create a separate Android app rooted at `pkgs/cobra-api` with application
     ID `com.sivamaniv.cobra`, target SDK 28, and a headless
     foreground service. Keep the existing `pkgs/headless-android` app and the
     OrbitX VPN owner separate.
   - Expose a signature-protected bound service for OrbitX session bootstrap.
     Keep VPN lifecycle ownership and VPN consent behavior intact.
   - The service runs with its normal Android app privileges. It must not
     assume root, bypass VPN consent, or access OrbitX's private files.

2. **GIP transport and peer access** (implemented)
   - Use one GIP v1 TCP listener on `0.0.0.0:45832`. OrbitX connects to
     `127.0.0.1:45832` and keeps a persistent controller connection; the
     paired VPN peer connects to this same listener at OrbitX's VPN IP.
     Control messages use JSON; terminal input/output use binary payloads.
   - Do not reuse the Flutter-owned private Unix socket as the
     cross-application transport: separate Android UIDs generally cannot
     access each other's app-private socket paths.
   - Bootstrap OrbitX through the signature-protected bound service and
     authenticate its loopback GIP connection with a per-service token.
     Also allow tokenless TTS-only clients from the directly connected
     RFC1918 subnet. Reject other LAN operations and all non-loopback clients
     outside that subnet, except the paired VPN IP tuple (`10.70.70.250` /
     `10.70.70.251`); the VPN tunnel authenticates peer network access. The
     local token is not given to the peer.
   - Peer GIP clients may send TTS, allowlisted Android service commands, and
     call signaling (`MsgCall` / `MsgCallAnswer`). Reject peer PTY and shell
     execution.
   - Preserve one reader per connection and serialized writes. TTS requests
     are queued with a limit; command execution uses a bounded worker queue;
     PTY output is forwarded as binary GIP data.

3. **Execution and package operations** (implemented / package manager deferred)
   - Cobra API owns shell/PTY process creation, environment, working directory,
     process cancellation, exit status, and output delivery. It uses a native
     kernel PTY and app-private home. Non-interactive commands have a 60-second
     timeout and 1 MiB output limit; output is returned as UTF-8 with exit,
     timeout, and truncation status. PTY stdout/stderr are combined.
   - CLI package-manager behavior is deferred pending a separate runtime
     decision. Do not silently substitute Android's privileged `pm` command.
   - If “package manager” means installing Android APKs, use Android's
     `PackageInstaller` and its required user approval; do not treat shell
     access as permission to invoke privileged `pm` operations.
   - Specify how package/runtime files are installed, updated, and persisted;
     do not rely on OrbitX's private data directory being readable by Cobra
     API.

4. **OrbitX clients and VPN-peer relay** (implemented)
   - On Android, xterm opens a GIP TTY stream instead of starting
     `flutter_pty` locally. Map terminal keystrokes to `MsgTTYInput`, service
     output to `MsgTTYOutput`, resize events to `MsgTTYResize`, and terminal
     disposal to `MsgTTYClose`.
   - Keep TTY bytes lossless and preserve terminal control sequences. PTY and
     non-interactive shell commands currently combine stdout/stderr in the PTY
     output; the command response includes UTF-8 output and exit/timeout/
     truncation status.
   - Route VPN-peer `MsgTTSRequest` packets through Cobra API to OrbitX over
     the persistent controller GIP connection. OrbitX invokes its existing
     native TTS implementation. Route `MsgCommand` to OrbitX and return
     correlated responses to the peer.
   - `MsgWelcome.ice_servers` provides STUN configuration. Cobra API relays
     `MsgCall` / `MsgCallAnswer` through the paired VPN TCP link, while
     Flutter WebRTC negotiates direct media outside the VPN.
   - Route VPN, FRP, and installed-app operations through correlated GIP
     commands; OrbitX dispatches the allowlisted native operation and returns
     its response over GIP.
   - Route non-interactive Android shell commands through Cobra API with
     bounded execution time and output size. Desktop command behavior remains
     local.
   - Leave desktop terminal behavior unchanged.

## GIP contract

Prefer the existing message IDs and add packet types only when an existing
type cannot represent a required operation:

| Purpose | Existing GIP messages |
| --- | --- |
| Handshake and capabilities | `MsgHello`, `MsgWelcome`, `MsgError` |
| VPN/service commands and responses | `MsgCommand`, `MsgResponse`, `MsgCancel`, `MsgSystemEvent` |
| Interactive terminal | `MsgTTYOpen`, `MsgTTYInput`, `MsgTTYOutput`, `MsgTTYResize`, `MsgTTYClose` |
| TTS | `MsgTTSRequest` |
| Process lifecycle | `MsgProcessStart`, `MsgProcessStop`, `MsgProcessStatus`, `MsgProcessEvent` |
| Peer call signaling | `MsgCall`, `MsgCallAnswer` |

Current payload and identity rules:

- OrbitX connects to loopback with `MsgHello.client = "orbitx"` and its
  signature-bootstrapped session token. Peer clients use
  `MsgHello.client = "orbitx-peer"` with no OrbitX token and are admitted only
  when the accepted TCP local/remote addresses are the paired VPN IPs.
  Debug builds also provide a test-only `orbitx-call-test` identity with a
  shared development token; it is restricted to private-subnet call signaling
  and rejected by production builds.
  LAN TTS clients use `MsgHello.client = "orbitx-tts"` without a token and are
  accepted only from the same directly connected RFC1918 subnet; they may
  send only `MsgTTSRequest`.
- `MsgTTSRequest` carries JSON `{ "text": "...", "voice": "..." }`; voice is
  optional. It is forwarded to OrbitX as a one-way request.
- `MsgCall` (`0x0900`) carries `offer`, `candidate`, and `hangup` actions.
  `MsgCallAnswer` (`0x0901`) carries `answer`, `candidate`, `decline`, and
  `hangup`. Call packets use JSON with a shared `call_id`; SDP and ICE
  candidates are signaling only. Cobra API includes `ice_servers` in
  `MsgWelcome`, and Flutter WebRTC negotiates direct media outside the VPN.
- `MsgCommand` uses a nonzero request ID. Shell execution uses
  `{ "operation": "execute", "command": "...", "working_directory": "..." }`.
  Native operations use `{ "target": "android|installed_apps",
  "operation": "...", "arguments": {} }`. Native replies preserve correlation
  with the originating request ID. Peer shell execution is rejected.
- `MsgTTYInput` and `MsgTTYOutput` carry raw bytes. TTY open/resize and process
  exit use JSON; the PTY stream ID identifies the session.
- Errors use `MsgError` with JSON `code` and `message`. Examples include
  `ORBITX_UNAVAILABLE`, `COMMAND_TIMEOUT`, and `PEER_OPERATION_FORBIDDEN`.
  Non-interactive commands time out after 60 seconds and retain at most 1 MiB
  of output. Desktop execution remains unchanged.

Never renumber released message IDs. Keep Go and Dart definitions compatible
and document protocol changes in `pkgs/ipc/cobra-ipc`.

## Implementation phases

1. **Confirm requirements and boundaries** (complete; package-manager behavior deferred)
   - CLI package-manager behavior remains deferred; Cobra API runs with its
     normal app UID. ARM64 and ARMv7, interactive PTY, and non-interactive
     commands are implemented.
   - Preserve OrbitX's VPN exclusion and keep Cobra API eligible for the VPN.
     Verify actual per-app routing on-device as part of validation.

2. **Specify IPC and security** (implemented; runtime verification pending)
   - GIP identity, payload, routing, and error rules are documented above.
   - OrbitX owns a persistent authenticated controller connection and retries
     on disconnect. The Cobra API service owns one fixed-port GIP listener.
     Peer packet types are restricted; TTS and command queues are bounded.

3. **Implement Cobra API service** (implemented)
   - The headless foreground service, fixed-port GIP listener, native PTY,
     process lifecycle, and bundled TTS client are under `pkgs/cobra-api`.
     OrbitX starts a short-lived native Kotlin packet/TTS service on demand;
     detached packet handling does not start a headless Flutter engine.
     With user-granted overlay access, packet handling can prompt to open Aran
     or try an automatic Activity launch; a UI handoff leaves the packet queued
     for the visible Flutter client.
   - Target SDK 28; native PTY and bundled TTS client build for ARM64 and
     ARMv7. Package-manager behavior remains deferred.

4. **Integrate OrbitX** (implemented)
   - Dart GIP connects to Cobra API, routes TTS and native service operations,
     and reconnects the controller link. Android xterm uses the remote PTY;
     desktop keeps its local PTY.

5. **Validate and migrate** (builds and focused tests passed; device checks pending)
   - Built Cobra API and OrbitX debug APKs; focused Flutter GIP tests and Go
     TTS/GIP tests pass. Dart analysis has no errors (only existing style
     infos).
   - OrbitX's Android application ID is `com.sivamaniv.aran`. Firebase is not
     used by this APK, so Google Services Gradle configuration is not applied.
   - On a device, install Cobra API before OrbitX, start the VPN, confirm
     OrbitX bypasses it while Cobra API remains routed through it, and verify
     the paired peer can reach port `45832` at OrbitX's VPN IP.
   - Verify peer TTS reaches OrbitX's native TTS through GIP, plus correlated
     peer service-command responses. Confirm same-subnet LAN TTS succeeds
     with the current token, while missing-token, off-subnet, and non-TTS LAN
     requests are rejected.
   - Exercise terminal input/output, resize, exit, cancellation, reconnects,
     concurrent streams, output limits, malformed packets, and service/app
     process death on-device.

## Completion criteria

- Android shell commands requested by OrbitX execute in Cobra API's environment
  with bounded output, timeout handling, and explicit process results.
- VPN, FRP, and installed-app native operations are requested over GIP and
  executed by OrbitX's existing platform handlers with correlated responses.
- xterm input, output, resize, and close work through GIP without local
  Android PTY creation; desktop behavior is unchanged.
- TTS and Android service requests from the paired VPN peer use Cobra API's
  GIP listener and are relayed to OrbitX over its persistent authenticated GIP
  controller connection.
- Trusted same-subnet LAN clients can send unauthenticated TTS requests only;
  the unencrypted GIP port must not be exposed outside the LAN.
- OrbitX remains disallowed by the VPN, Cobra API remains eligible for VPN
  routing, and Cobra API can reach the configured VPN peer in the device
  test.
- No public-network peer access, implicit root requirement, silent output loss,
  or reliance on cross-app private-file access is introduced. Peer relay is
  limited to connections arriving over the authenticated paired VPN tunnel.
