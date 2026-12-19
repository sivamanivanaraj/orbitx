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
	AuthToken     string   `json:"auth_token,omitempty"`
}

// Welcome is the server handshake response.
type Welcome struct {
	Server          string   `json:"server"`
	ServerVersion   string   `json:"server_version"`
	ProtocolVersion uint8    `json:"protocol_version"`
	Capabilities    []string `json:"capabilities,omitempty"`
}

// TTSRequest asks the receiver to synthesize text on its local speech engine.
type TTSRequest struct {
	Text  string `json:"text"`
	Voice string `json:"voice,omitempty"`
}

// ErrorPayload is a structured protocol/application error.
type ErrorPayload struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}
