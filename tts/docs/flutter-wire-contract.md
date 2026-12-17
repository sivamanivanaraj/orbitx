# Flutter / Go GIP contract

The Go daemon expects:
1. `MsgHello`, then it responds with `MsgWelcome`.
2. `MsgTTSRequest` with a non-zero stream ID and JSON `{ "text": "...", "voice": "alba" }`.
3. Optional `MsgAudioStop` with the same stream ID.

It emits:
- `MsgAudioStart`: JSON `AudioFormat`
- repeated `MsgAudioPCM`: raw PCM16LE bytes
- repeated `MsgAudioRMS`: JSON `{ "rms": number }`
- `MsgAudioEnd`: JSON `{ "ok": true }` or `{ "ok": false, "error": "..." }`

The transport uses `gip.CobraPayload.JSON` for control metadata and `Data` for binary PCM.
