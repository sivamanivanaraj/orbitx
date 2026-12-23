# Cobra IPC (GIP v1)

A small, language-independent, framed IPC package for GHOST. It uses a fixed
40-byte, big-endian header over a stream socket. The payload can be JSON for
control messages or arbitrary bytes for TTY/file data.

> The module path is a placeholder. Change the `module` line in `go.mod` to your
> own repository path before publishing, or use a Go `replace` directive while
> developing locally.

## Install

```bash
go get github.com/ghost-engine/cobra-ipc
```

## Client API

The intended API is:

```go
cobra, err := gip.DialUnix(ctx, socketPath)
if err != nil { return err }
defer cobra.Close()

err = cobra.Write(&gip.CobraPayload{
    Type: gip.MsgHello,
    RequestID: 1,
    JSON: gip.Hello{
        Client: "ghost-launcher",
        ClientVersion: "1.0.0",
        Capabilities: []string{"tty", "tts", "process", "telemetry"},
    },
})
if err != nil { return err }

reply, err := cobra.Read()
if err != nil { return err }

var welcome gip.Welcome
if err := reply.DecodeJSON(&welcome); err != nil { return err }
```

`JSON` and `Data` are mutually exclusive. Use `JSON` for small control
messages; use `Data` for terminal bytes and other binary payloads.

### Text-to-speech

```go
err := cobra.Write(&gip.CobraPayload{
    Type: gip.MsgTTSRequest,
    StreamID: 2001,
    JSON: gip.TTSRequest{Text: "Hello from OrbitX"},
})
```

The receiving Android app speaks the text with its native TTS engine. Generated
audio remains local to Android; GIP does not carry PCM audio packets.

On Android, the standalone Cobra API app accepts authenticated loopback GIP
connections. OrbitX bootstraps the endpoint through its signature-protected
bound service. A `MsgTTSRequest` from a Cobra API shell is forwarded to OrbitX,
which invokes its existing native TTS engine. The app does not expose an
unauthenticated TCP listener.

Cobra API bundles the Android ARM64 and ARMv7 `tts` executables in its APK and
installs them in its app-private `$HOME/bin`. The service exports
`COBRA_API_ADDR` and `COBRA_API_TOKEN` to shell processes, so the client uses
authenticated TCP automatically. Run `tts "hello world"` from a Cobra API
shell. Unix socket and explicit TCP transports remain available to other
clients when they provide their own endpoint.

The Cobra API `MsgHello` payload supports an optional `auth_token` field. It
is used only on authenticated transports and should not be logged or exposed.

### TTY

```go
err := cobra.Write(&gip.CobraPayload{
    Type: gip.MsgTTYInput,
    StreamID: 1001,
    Data: []byte("ls -la\n"),
})
```

`StreamID` identifies a logical session. Use a distinct stream ID for each
terminal or TTS request stream.

### Peer call signaling

`MsgCall` (`0x0900`) and `MsgCallAnswer` (`0x0901`) carry JSON call signaling
between OrbitX peers through Cobra API. Payloads contain a stable `call_id`
and an `action`: `offer`, `candidate`, or `hangup` for `MsgCall`; `answer`,
`candidate`, `decline`, or `hangup` for `MsgCallAnswer`. SDP is carried in
`sdp`; trickle ICE fields use `candidate`, `sdp_mid`, and `sdp_mline_index`.
Cobra API supplies the configured `ice_servers` array in `MsgWelcome`.

These messages never carry media. Flutter WebRTC negotiates ICE using that
configuration and sends audio/video directly between apps; OrbitX is excluded
from the VPN as configured by the Android VPN service.

## Server

The package deliberately exposes a transport-neutral `New(net.Conn)` constructor.
A server can accept connections with the standard library:

```go
listener, err := net.Listen("unix", socketPath)
if err != nil { return err }
defer listener.Close()

for {
    conn, err := listener.Accept()
    if err != nil { return err }
    go handle(gip.New(conn))
}
```

See `examples/server` and `examples/client`.

## Wire format

All integer fields are big-endian. A v1 packet consists of a 40-byte header
followed immediately by `PayloadLength` bytes.

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | Magic: ASCII `GIP1` |
| 4 | 1 | Protocol version (`1`) |
| 5 | 1 | Header length (`40`) |
| 6 | 2 | Message type |
| 8 | 2 | Flags |
| 10 | 2 | Reserved (must be zero) |
| 12 | 4 | Stream ID |
| 16 | 8 | Sequence |
| 24 | 8 | Request ID |
| 32 | 4 | Payload length |
| 36 | 4 | Reserved (must be zero) |

The v1 implementation requires exactly a 40-byte header. Do not extend it
silently; define a negotiated v2 if header extensions are needed.

## Concurrency and backpressure

- `Write` is safe for concurrent callers; writes are serialized internally.
- Use exactly one goroutine calling `Read` per connection. Dispatch received
  packets to your own stream handlers.
- `net.Conn` supports simultaneous one-reader/one-writer operation.
- This package does not create unbounded per-stream queues or silently drop
  packets. Your application should implement bounded queues and explicit
  backpressure policies.
- A stream socket preserves byte order, not packet boundaries. Framing is
  handled by `Read`/`Write`.

## Security and deployment

- Unix socket filesystem permissions are not authentication by themselves.
  Set restrictive permissions on the socket directory and socket.
- Processes running under different Android UIDs may not be able to access
  each other's private socket paths. Confirm the UID and filesystem access
  model before choosing UDS for a separately installed Termux process.
- Do not expose a Unix socket in shared storage. Use an app-private or otherwise
  appropriately permissioned directory.
- The default maximum payload is 16 MiB. Configure a lower or higher limit with
  `WithMaxPayload` when dialing or wrapping a connection.
- This package does not implement encryption, authentication, retries,
  reconnects, compression, or application-level acknowledgements.

## Message type registry

See `messages.go`. Ranges are reserved by subsystem. Add new message types
without changing existing numeric assignments. Unknown message types should be
handled gracefully by the application.
