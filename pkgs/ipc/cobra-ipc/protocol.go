package gip

import (
    "encoding/binary"
    "errors"
    "fmt"
    "io"
)

const (
    ProtocolVersion uint8 = 1
    HeaderSize            = 40
    magic           uint32 = 0x47495031 // "GIP1"
)

var (
    ErrInvalidMagic   = errors.New("gip: invalid packet magic")
    ErrInvalidHeader  = errors.New("gip: invalid header length")
    ErrInvalidVersion = errors.New("gip: unsupported protocol version")
    ErrPayloadTooBig  = errors.New("gip: payload exceeds configured maximum")
    ErrReservedBits   = errors.New("gip: reserved header fields must be zero")
)

type wireHeader struct {
    Version   uint8
    Type      MessageType
    Flags     Flags
    StreamID  uint32
    Sequence  uint64
    RequestID uint64
    Length    uint32
}

func marshalHeader(h wireHeader) []byte {
    b := make([]byte, HeaderSize)
    binary.BigEndian.PutUint32(b[0:4], magic)
    b[4] = h.Version
    b[5] = HeaderSize
    binary.BigEndian.PutUint16(b[6:8], uint16(h.Type))
    binary.BigEndian.PutUint16(b[8:10], uint16(h.Flags))
    // 10:12 reserved
    binary.BigEndian.PutUint32(b[12:16], h.StreamID)
    binary.BigEndian.PutUint64(b[16:24], h.Sequence)
    binary.BigEndian.PutUint64(b[24:32], h.RequestID)
    binary.BigEndian.PutUint32(b[32:36], h.Length)
    // 36:40 reserved
    return b
}

func unmarshalHeader(b []byte) (wireHeader, error) {
    if len(b) != HeaderSize {
        return wireHeader{}, ErrInvalidHeader
    }
    if binary.BigEndian.Uint32(b[0:4]) != magic {
        return wireHeader{}, ErrInvalidMagic
    }
    if b[5] != HeaderSize {
        return wireHeader{}, fmt.Errorf("%w: got %d, want %d", ErrInvalidHeader, b[5], HeaderSize)
    }
    if b[4] != ProtocolVersion {
        return wireHeader{}, fmt.Errorf("%w: got %d", ErrInvalidVersion, b[4])
    }
    if binary.BigEndian.Uint16(b[10:12]) != 0 ||
        binary.BigEndian.Uint32(b[36:40]) != 0 {
        return wireHeader{}, ErrReservedBits
    }
    return wireHeader{
        Version: b[4],
        Type: MessageType(binary.BigEndian.Uint16(b[6:8])),
        Flags: Flags(binary.BigEndian.Uint16(b[8:10])),
        StreamID: binary.BigEndian.Uint32(b[12:16]),
        Sequence: binary.BigEndian.Uint64(b[16:24]),
        RequestID: binary.BigEndian.Uint64(b[24:32]),
        Length: binary.BigEndian.Uint32(b[32:36]),
    }, nil
}

func writeAll(w io.Writer, b []byte) error {
    for len(b) > 0 {
        n, err := w.Write(b)
        if err != nil {
            return err
        }
        if n == 0 {
            return io.ErrShortWrite
        }
        b = b[n:]
    }
    return nil
}
