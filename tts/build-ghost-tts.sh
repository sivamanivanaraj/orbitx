#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="${1:-$PWD/ghost-tts-cobra-ipc}"
GOLEM_VERSION="${GOLEM_VERSION:-v0.53.0}"
HF_REPO="${HF_REPO:-kyutai/pocket-tts-without-voice-cloning}"
HF_REV="${HF_REV:-main}"
LANGUAGE="${LANGUAGE:-english_2026-01}"
VOICE="${VOICE:-alba}"
ASSETS="$ROOT/assets"
DIST="$ROOT/dist"

for cmd in go curl sha256sum sed; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Missing dependency: $cmd" >&2; exit 1; }
done

mkdir -p "$ASSETS/model" "$ASSETS/tokenizer" "$ASSETS/voice" "$DIST"
ROOT="$(cd "$ROOT" && pwd)"
ASSETS="$ROOT/assets"
DIST="$ROOT/dist"
BASE_URL="https://huggingface.co/$HF_REPO/resolve/$HF_REV"

download_asset() {
  local remote="$1" destination="$2"
  [[ -s "$destination" ]] && { echo "Already downloaded: $remote"; return; }
  local args=(--fail --location --retry 4 --retry-delay 2 --connect-timeout 30)
  [[ -z "${HF_TOKEN:-}" ]] || args+=(-H "Authorization: Bearer $HF_TOKEN")
  echo "Downloading $remote"
  curl "${args[@]}" "$BASE_URL/$remote?download=true" --output "$destination"
  [[ -s "$destination" ]] || { echo "Download failed: $remote" >&2; exit 1; }
}

echo "[1/5] Download model assets"
# download_asset "languages/$LANGUAGE/model.safetensors" "$ASSETS/model/model.safetensors"
# download_asset "tokenizer.model" "$ASSETS/tokenizer/tokenizer.model"
# download_asset "languages/$LANGUAGE/embeddings/$VOICE.safetensors" "$ASSETS/voice/$VOICE.safetensors"

echo "[2/5] Create checksums"
(cd "$ASSETS" && sha256sum model/model.safetensors tokenizer/tokenizer.model "voice/$VOICE.safetensors" > SHA256SUMS)

echo "[3/5] Generate Go daemon"
cat > "$ROOT/main.go" <<'GOFILE'
package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/ThiraSoft/golem/pockettts"
	gip "github.com/sivamanivanaraj/orbitx/ipc/cobra-ipc"
)

//go:embed assets/model/model.safetensors
//go:embed assets/tokenizer/tokenizer.model
//go:embed assets/voice/*.safetensors
//go:embed assets/SHA256SUMS
var embedded embed.FS

const (
	language = "LANGUAGE_PLACEHOLDER"
	sampleRate = 24000
	chunkSamples = 480 // 20 ms at 24 kHz mono
)
var voiceName = "VOICE_PLACEHOLDER"

func hashFile(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil { return "", err }
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil { return "", err }
	return hex.EncodeToString(h.Sum(nil)), nil
}

func readManifest() (map[string]string, error) {
	f, err := embedded.Open("assets/SHA256SUMS")
	if err != nil { return nil, err }
	defer f.Close()
	out := make(map[string]string)
	s := bufio.NewScanner(f)
	for s.Scan() {
		fields := strings.Fields(s.Text())
		if len(fields) != 2 { return nil, errors.New("invalid asset checksum manifest") }
		out[fields[1]] = fields[0]
	}
	return out, s.Err()
}

func extractAsset(home, name, expected string) error {
	dst := filepath.Join(home, filepath.Clean(name))
	if got, err := hashFile(dst); err == nil && got == expected { return nil }

	src, err := embedded.Open("assets/" + name)
	if err != nil { return err }
	defer src.Close()
	if err := os.MkdirAll(filepath.Dir(dst), 0700); err != nil { return err }

	tmp, err := os.CreateTemp(filepath.Dir(dst), ".ghost-tts-*")
	if err != nil { return err }
	tmpPath := tmp.Name()
	defer os.Remove(tmpPath)

	h := sha256.New()
	if _, err := io.Copy(io.MultiWriter(tmp, h), src); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil { _ = tmp.Close(); return err }
	if err := tmp.Close(); err != nil { return err }
	if hex.EncodeToString(h.Sum(nil)) != expected { return fmt.Errorf("checksum mismatch: %s", name) }
	return os.Rename(tmpPath, dst)
}

func prepareAssets(home string) (string, string, string, error) {
	manifest, err := readManifest()
	if err != nil { return "", "", "", err }
	files := []string{"model/model.safetensors", "tokenizer/tokenizer.model", "voice/" + voiceName + ".safetensors"}
	for _, name := range files {
		sum, ok := manifest[name]
		if !ok { return "", "", "", fmt.Errorf("asset missing from manifest: %s", name) }
		if err := extractAsset(home, name, sum); err != nil { return "", "", "", err }
	}
	return filepath.Join(home, files[0]), filepath.Join(home, files[1]), filepath.Join(home, files[2]), nil
}

type ttsRequest struct {
	Text string `json:"text"`
	Voice string `json:"voice,omitempty"`
}
type audioEnd struct {
	OK bool `json:"ok"`
	Error string `json:"error,omitempty"`
}

type pcmEmitter struct {
	cobra *gip.Cobra
	stream uint32
	pending []float32
}
func newPCMEmitter(c *gip.Cobra, stream uint32) *pcmEmitter {
	return &pcmEmitter{cobra:c, stream:stream, pending:make([]float32, 0, chunkSamples*2)}
}
func (e *pcmEmitter) Write(samples []float32) error {
	e.pending = append(e.pending, samples...)
	for len(e.pending) >= chunkSamples {
		if err := e.send(e.pending[:chunkSamples]); err != nil { return err }
		e.pending = e.pending[chunkSamples:]
	}
	return nil
}
func (e *pcmEmitter) Flush() error {
	if len(e.pending) == 0 { return nil }
	err := e.send(e.pending)
	e.pending = e.pending[:0]
	return err
}
func (e *pcmEmitter) send(samples []float32) error {
	pcm := make([]byte, len(samples)*2)
	var squares float64
	for i, x := range samples {
		if x > 1 { x = 1 } else if x < -1 { x = -1 }
		v := int16(x * 32767)
		pcm[2*i] = byte(v)
		pcm[2*i+1] = byte(uint16(v) >> 8)
		squares += float64(x*x)
	}
	if err := e.cobra.Write(&gip.CobraPayload{Type:gip.MsgAudioPCM, StreamID:e.stream, Data:pcm}); err != nil { return err }
	rms := float32(math.Sqrt(squares / float64(len(samples))))
	return e.cobra.Write(&gip.CobraPayload{
		Type:gip.MsgAudioRMS, StreamID:e.stream, JSON:map[string]any{"rms":rms},
	})
}
func sendEnd(c *gip.Cobra, stream uint32, err error) {
	result := audioEnd{OK:err == nil}
	flags := gip.Flags(gip.FlagFinal)
	if err != nil { result.Error = err.Error(); flags |= gip.FlagError }
	_ = c.Write(&gip.CobraPayload{Type:gip.MsgAudioEnd, Flags:flags, StreamID:stream, JSON:result})
}
func protocolError(c *gip.Cobra, id uint64, code string, err error) {
	_ = c.Write(&gip.CobraPayload{
		Type:gip.MsgError, Flags:gip.FlagError, RequestID:id,
		JSON:gip.ErrorPayload{Code:code, Message:err.Error()},
	})
}

// synthesize has no dependency on PocketTTS concrete types, keeping the IPC
// transport independent from the inference library.
type synthFunc func(context.Context, string, func([]float32) error) error

type startupRequest struct {
	mu sync.Mutex
	text string
}
func (r *startupRequest) take() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	text := r.text
	r.text = ""
	return text
}

func startSynthesis(c *gip.Cobra, activeMu *sync.Mutex, active map[uint32]context.CancelFunc, synth synthFunc, stream uint32, text string) {
	activeMu.Lock()
	if previous := active[stream]; previous != nil { previous() }
	ctx, cancel := context.WithCancel(context.Background())
	active[stream] = cancel
	activeMu.Unlock()

	go func() {
		defer cancel()
		defer func(){ activeMu.Lock(); delete(active,stream); activeMu.Unlock() }()
		if err := c.Write(&gip.CobraPayload{
			Type:gip.MsgAudioStart, StreamID:stream,
			JSON:gip.AudioFormat{Codec:"pcm_s16le",SampleRate:sampleRate,Channels:1,BitsPerSample:16,ChunkDurationMS:20},
		}); err != nil { return }

		emitter := newPCMEmitter(c,stream)
		callbackErr := error(nil)
		runErr := synth(ctx,text,func(frame []float32) error {
			if ctx.Err() != nil { return ctx.Err() }
			if callbackErr != nil { return callbackErr }
			callbackErr = emitter.Write(frame)
			return callbackErr
		})
		if callbackErr == nil && ctx.Err() == nil { callbackErr = emitter.Flush() }
		if callbackErr != nil { runErr = callbackErr } else if ctx.Err() != nil { runErr = ctx.Err() }
		sendEnd(c,stream,runErr)
	}()
}

func handleConn(conn net.Conn, synth synthFunc, startup *startupRequest) {
	defer conn.Close()
	c, err := gip.New(conn)
	if err != nil { return }

	var activeMu sync.Mutex
	active := map[uint32]context.CancelFunc{}
	defer func() {
		activeMu.Lock()
		for _, cancel := range active { cancel() }
		activeMu.Unlock()
		_ = c.Close()
	}()

	for {
		p, err := c.Read()
		if err != nil { return }
		switch p.Type {
		case gip.MsgHello:
			if err := c.Write(&gip.CobraPayload{
				Type:gip.MsgWelcome, RequestID:p.RequestID,
				JSON:gip.Welcome{Server:"ghost-tts", ServerVersion:"1.0.0", ProtocolVersion:1,
					Capabilities:[]string{"tts","audio-pcm-s16le","audio-rms","unix-domain-socket"}},
			}); err != nil { return }
			if text := startup.take(); text != "" {
				fmt.Fprintln(os.Stderr, "ghost-tts: Flutter connected; speaking command-line text")
				startSynthesis(c, &activeMu, active, synth, ^uint32(0), text)
			}
		case gip.MsgPing:
			_ = c.Write(&gip.CobraPayload{Type:gip.MsgPong, RequestID:p.RequestID})
		case gip.MsgAudioStop:
			activeMu.Lock()
			cancel := active[p.StreamID]
			activeMu.Unlock()
			if cancel != nil { cancel() }
		case gip.MsgTTSRequest:
			var req ttsRequest
			if err := p.DecodeJSON(&req); err != nil { protocolError(c,p.RequestID,"invalid_tts_request",err); continue }
			req.Text = strings.TrimSpace(req.Text)
			if req.Text == "" { protocolError(c,p.RequestID,"empty_text",errors.New("text is required")); continue }
			if req.Voice != "" && req.Voice != voiceName {
				protocolError(c,p.RequestID,"voice_not_embedded",fmt.Errorf("this binary contains voice %q only",voiceName))
				continue
			}
			stream := p.StreamID
			if stream == 0 { stream = 1 }
			startSynthesis(c, &activeMu, active, synth, stream, req.Text)

		case gip.MsgDisconnect:
			return
		default:
			protocolError(c,p.RequestID,"unsupported_message",fmt.Errorf("unsupported message type: 0x%04x",uint16(p.Type)))
		}
	}
}

func listenUnix(path string) (net.Listener,error) {
	if path == "" { return nil, errors.New("COBRA_SOCK environment variable is required") }
	if err := os.MkdirAll(filepath.Dir(path),0700); err != nil { return nil,err }
	if info,err := os.Lstat(path); err == nil {
		if info.Mode()&os.ModeSocket == 0 { return nil,fmt.Errorf("refusing to remove non-socket path: %s",path) }
		if err := os.Remove(path); err != nil { return nil,err }
	} else if !os.IsNotExist(err) { return nil,err }
	ln,err := net.Listen("unix",path)
	if err != nil { return nil,err }
	if err := os.Chmod(path,0600); err != nil { _ = ln.Close(); _ = os.Remove(path); return nil,err }
	return ln,nil
}

func run() error {
	home, err := os.UserHomeDir()
	if err != nil {
		return fmt.Errorf("resolve HOME: %w", err)
	}
	socket := strings.TrimSpace(os.Getenv("GHOST_TTS_SOCK"))
	if socket == "" {
		socket = strings.TrimSpace(os.Getenv("COBRA_SOCK"))
	}
	if socket == "" {
		socket = filepath.Join(home, "cobra.sock")
	}

	initialText := strings.TrimSpace(strings.Join(os.Args[1:], " "))
	startup := &startupRequest{text: initialText}

	// Model directory is fixed at $HOME/.tts.
	modelHome := filepath.Join(home, ".tts")
	if err := os.MkdirAll(modelHome, 0700); err != nil {
		return fmt.Errorf("create TTS model directory: %w", err)
	}

	weights,tokenizer,voicePath,err := prepareAssets(modelHome)
	if err != nil { return fmt.Errorf("prepare model assets: %w",err) }
	engine,err := pockettts.Open(pockettts.Options{Weights:weights,Tokenizer:tokenizer,Language:language})
	if err != nil { return fmt.Errorf("open PocketTTS: %w",err) }
	defer engine.Close()
	voice,err := engine.LoadVoice(voicePath)
	if err != nil { return fmt.Errorf("load voice: %w",err) }

	var inferenceMu sync.Mutex
	synthesize := func(ctx context.Context,text string,emit func([]float32)error) error {
		inferenceMu.Lock()
		defer inferenceMu.Unlock()
		if err := ctx.Err(); err != nil { return err }
		settings := pockettts.DefaultSettings(engine.Language())
		settings.Ctx = ctx
		var callbackErr error
		settings.Frame = func(frame []float32) {
			if callbackErr != nil || ctx.Err() != nil { return }
			callbackErr = emit(frame)
		}
		_,err := engine.Synthesize(text,voice,&settings)
		if callbackErr != nil { return callbackErr }
		return err
	}

	ln,err := listenUnix(socket)
	if err != nil { return fmt.Errorf("listen on Unix socket: %w",err) }
	defer func(){ _ = ln.Close(); _ = os.Remove(socket) }()
	if initialText == "" {
		fmt.Fprintln(os.Stderr,"ghost-tts: ready; waiting for Flutter CobraService")
	} else {
		fmt.Fprintln(os.Stderr,"ghost-tts: ready; waiting for Flutter CobraService to speak command-line text")
	}
	for {
		conn,err := ln.Accept()
		if err != nil { return fmt.Errorf("accept IPC connection: %w",err) }
		go handleConn(conn,synthesize,startup)
	}
}
func main() {
	if err := run(); err != nil { fmt.Fprintln(os.Stderr,"ghost-tts:",err); os.Exit(1) }
}
GOFILE

sed -i -e "s/VOICE_PLACEHOLDER/$VOICE/g" -e "s/LANGUAGE_PLACEHOLDER/$LANGUAGE/g" "$ROOT/main.go"

echo "[4/5] Resolve modules"
cd "$ROOT"
[[ -f go.mod ]] || go mod init ghost-tts-cobra-ipc
go get "github.com/ThiraSoft/golem/pockettts@$GOLEM_VERSION"
go get "github.com/sivamanivanaraj/orbitx/ipc/cobra-ipc@latest"
go mod tidy

echo "[5/5] Build Android ARM64"
CGO_ENABLED=0 GOOS=android GOARCH=arm64 \
  go build -trimpath -ldflags="-s -w -buildid=" -o "$DIST/ghost-tts" .
chmod 755 "$DIST/ghost-tts"
ls -lh "$DIST/ghost-tts"
echo
echo 'Runtime: HOME=<app-private-files>/home GHOST_TTS_SOCK="$HOME/cobra.sock"'
echo 'Start: GHOST_TTS_SOCK="$HOME/cobra.sock" "$DIST/ghost-tts" ["text to speak"]'
echo "Flutter connects with CobraService.connectUnix(socketPath)."
echo "Audio: PCM16LE, 24000 Hz, mono; 480 samples (20 ms) per packet plus RMS."
