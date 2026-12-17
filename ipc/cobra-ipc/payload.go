package gip

import (
    "encoding/json"
    "errors"
)

// CobraPayload is the public packet API. Set exactly one of JSON or Data.
// JSON is encoded with encoding/json; Data is written unchanged.
type CobraPayload struct {
    Type      MessageType
    Flags     Flags
    StreamID  uint32
    Sequence  uint64
    RequestID uint64

    JSON any
    Data []byte
}

// DecodeJSON decodes a received packet's raw Data into dst.
func (p *CobraPayload) DecodeJSON(dst any) error {
    if p == nil {
        return errors.New("gip: nil payload")
    }
    if p.JSON != nil {
        return errors.New("gip: DecodeJSON is for received payloads; JSON is already set")
    }
    return json.Unmarshal(p.Data, dst)
}

// Hello is the initial client handshake payload.
type Hello struct {
    Client        string   `json:"client"`
    ClientVersion string   `json:"client_version"`
    Capabilities  []string `json:"capabilities,omitempty"`
}

// Welcome is the server handshake response.
type Welcome struct {
    Server          string   `json:"server"`
    ServerVersion   string   `json:"server_version"`
    ProtocolVersion uint8    `json:"protocol_version"`
    Capabilities    []string `json:"capabilities,omitempty"`
}

// AudioFormat describes the binary audio stream announced by MsgAudioStart.
type AudioFormat struct {
    Codec           string `json:"codec"` // e.g. pcm_s16le
    SampleRate      int    `json:"sample_rate"`
    Channels        int    `json:"channels"`
    BitsPerSample   int    `json:"bits_per_sample"`
    ChunkDurationMS int    `json:"chunk_duration_ms,omitempty"`
}

// ErrorPayload is a structured protocol/application error.
type ErrorPayload struct {
    Code    string `json:"code"`
    Message string `json:"message"`
}
