# Compatibility policy

- GIP v1 has a fixed 40-byte header and protocol version byte `1`.
- Existing message type numeric values are permanent.
- New message types may be added in reserved ranges without changing framing.
- A peer must reject unknown protocol versions and malformed framing.
- An application may ignore unknown message types only when it can safely
  discard them; otherwise it should return a structured `MsgError`.
- Capabilities are negotiated in `Hello`/`Welcome`. A client must not assume a
  feature exists merely because its message type is known.
- Do not reinterpret an existing message type's payload schema incompatibly.
  Introduce a new message type or a negotiated capability/version instead.
- Header extension is not supported in v1. A future version must define it
  explicitly rather than silently accepting unknown header layouts.
