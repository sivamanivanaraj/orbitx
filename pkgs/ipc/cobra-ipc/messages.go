package gip

// MessageType identifies the meaning of a packet payload. Values are stable
// wire identifiers; never renumber an identifier after release.
type MessageType uint16

const (
	// Connection and protocol: 0x0001–0x00FF.
	MsgHello      MessageType = 0x0001
	MsgWelcome    MessageType = 0x0002
	MsgPing       MessageType = 0x0003
	MsgPong       MessageType = 0x0004
	MsgDisconnect MessageType = 0x0005
	MsgError      MessageType = 0x0006

	// Commands and responses: 0x0100–0x01FF.
	MsgCommand  MessageType = 0x0100
	MsgResponse MessageType = 0x0101
	MsgCancel   MessageType = 0x0102

	// TTY: 0x0200–0x02FF.
	MsgTTYOpen   MessageType = 0x0200
	MsgTTYInput  MessageType = 0x0201
	MsgTTYOutput MessageType = 0x0202
	MsgTTYResize MessageType = 0x0203
	MsgTTYClose  MessageType = 0x0204

	// Text-to-speech requests: 0x0300–0x03FF. Binary audio message IDs in
	// this range are retired and must not be reused.
	MsgTTSRequest MessageType = 0x0300

	// Process management: 0x0400–0x04FF.
	MsgProcessStart  MessageType = 0x0400
	MsgProcessStop   MessageType = 0x0401
	MsgProcessStatus MessageType = 0x0402
	MsgProcessEvent  MessageType = 0x0403

	// System events: 0x0500–0x05FF.
	MsgSystemEvent MessageType = 0x0500

	// Telemetry: 0x0600–0x06FF.
	MsgTelemetry MessageType = 0x0600

	// File transfer: 0x0700–0x07FF.
	MsgFileStart MessageType = 0x0700
	MsgFileChunk MessageType = 0x0701
	MsgFileEnd   MessageType = 0x0702

	// Extensions/plugins: 0x0800–0x08FF.
	MsgExtension MessageType = 0x0800

	// Peer-to-peer call signaling: 0x0900–0x09FF. Media is exchanged directly
	// by WebRTC; GIP carries only call setup and ICE signaling.
	MsgCall       MessageType = 0x0900
	MsgCallAnswer MessageType = 0x0901
)

// Flags are bit fields shared by all message types.
type Flags uint16

const (
	FlagResponse   Flags = 1 << 0
	FlagError      Flags = 1 << 1
	FlagCompressed Flags = 1 << 2
	FlagFinal      Flags = 1 << 3
	FlagAck        Flags = 1 << 4
)
