# GHOST TTS + Cobra IPC

This builder changes the old stdout PCM design into a **GIP v1 Unix-domain-socket server**.

## Data flow

```text
Kotlin Foreground Service starts the Go executable
                    |
                    v
          Go TTS daemon / socket server
             | PocketTTS synthesis
             | Cobra IPC framing
                    |
             app-private ghost.sock
                    ^
                    | Unix socket
                    |
          Flutter CobraService client
             | onAudioStart
             | onAudioPcm
             | onAudioRms
             | onAudioEnd
```

Go imports your module directly:

`github.com/sivamanivanaraj/orbitx/ipc/cobra-ipc`

## Build

Requires Go, curl, sha256sum, sed, and network access to Hugging Face and the Go module proxy.

```bash
chmod +x build-ghost-tts.sh
./build-ghost-tts.sh
```

Optional environment variables: `VOICE` (default `alba`), `HF_REV`, `HF_TOKEN`, `GOLEM_VERSION`.

Output: `dist/ghost-tts` (Android ARM64).

## Android launch

Launch the executable from the Kotlin foreground service using the app's private files directory:

```sh
HOME="<filesDir>/home" \
GHOST_TTS_SOCK="<filesDir>/home/cobra.sock" \
"<filesDir>/bin/ghost-tts"
```

Both the Flutter app and the Go child process must run under the same app UID and access the same private path. Do not put the socket in shared/external storage. The daemon creates it with mode `0600`.

Pass text to speak as command-line arguments:

```sh
"<filesDir>/bin/ghost-tts" "hello world"
```

The daemon synthesizes that text after Flutter connects and completes the GIP
hello handshake. The OrbitX app must be running to receive and play the audio;
without command-line text, the daemon waits for a `MsgTTSRequest` from Flutter.

## Flutter integration

OrbitX connects to the daemon's Unix socket when the Flutter app launches and
retries while the socket is unavailable. It connects to
`/data/data/com.shiva2232.orbitx/files/home/cobra.sock` on Android. On other
Unix platforms, set `COBRA_SOCK` to the daemon's socket path, or use
`$HOME/cobra.sock`. The app closes the IPC connection and audio player when
its Flutter engine detaches.

The app plays incoming PCM16LE audio packets at the sample rate and channel
count reported by `MsgAudioStart`. The Go daemon must already be running (or
started separately) and listening on the configured socket. Send TTS requests
through the existing `CobraService.sendTtsRequest()` helper.

The request is `MsgTTSRequest` JSON `{ "text": "...", "voice": "alba" }` with a stream ID. One voice is embedded per build. Requesting a different voice returns a protocol error.

To stop, send `MsgAudioStop` with the same stream ID. If your Dart revision lacks a `stopTts` helper, add one that sends this message type.

## Wire contract

| Message | Payload |
|---|---|
| `MsgHello` | JSON `Hello` |
| `MsgWelcome` | JSON `Welcome` |
| `MsgTTSRequest` | JSON `{text, voice?}` |
| `MsgAudioStart` | JSON `AudioFormat` |
| `MsgAudioPCM` | raw signed PCM16 little-endian bytes |
| `MsgAudioRMS` | JSON `{ "rms": 0.0..1.0 }` |
| `MsgAudioEnd` | JSON `{ "ok": true }` or `{ "ok": false, "error": "..." }` |
| `MsgAudioStop` | empty payload; same stream ID |

Audio is 24 kHz, mono, signed 16-bit little-endian. PCM chunks are up to 480 samples (20 ms), with a corresponding RMS packet.

## Notes / validation

- The Go daemon is the socket **server**; Flutter is the socket **client**. This matches `CobraService.connectUnix()`.
- The Cobra package handles GIP framing. There is one `Read()` loop per connection; writes are serialized by Cobra.
- PocketTTS inference is serialized because this builder does not assume concurrent synthesis is safe.
- Kotlin `AudioTrack` stdout reading is removed from this transport path. Kotlin still starts/stops the Go process; Flutter receives PCM.
- Flutter must still play the received PCM using an audio output implementation. This daemon transports audio; it does not render sound itself.
- The original PocketTTS model paths/API and Android cross-compilation assumptions have not been executed or device-tested here. Verify them against the selected Golem release before shipping.
