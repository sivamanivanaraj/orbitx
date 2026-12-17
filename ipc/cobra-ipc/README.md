# Cobra IPC (GIP v1)

A small, language-independent, framed IPC package for GHOST. It uses a persistent
Unix domain stream socket and a fixed 40-byte, big-endian header. The payload can
be JSON for control messages or arbitrary bytes for TTY/audio/file data.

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
messages; use `Data` for raw PCM, terminal bytes, and other binary payloads.

### Binary audio

```go
err := cobra.Write(&gip.CobraPayload{
    Type: gip.MsgAudioPCM,
    StreamID: 2001,
    Data: pcm16Bytes,
})
```

Send an `MsgAudioStart` JSON packet first to describe codec, sample rate,
channels, and sample format. Keep audio packets small (for example, 10–20 ms).

### TTY

```go
err := cobra.Write(&gip.CobraPayload{
    Type: gip.MsgTTYInput,
    StreamID: 1001,
    Data: []byte("ls -la\n"),
})
```

`StreamID` identifies a logical session. Use a distinct stream ID for each
terminal or audio session.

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
