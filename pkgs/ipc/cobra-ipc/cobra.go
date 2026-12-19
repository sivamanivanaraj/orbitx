// Package gip implements GHOST IPC Protocol (GIP) v1 over a net.Conn.
//
// A Cobra supports concurrent Write calls, serialized into complete frames.
// Exactly one goroutine should call Read on a Cobra at a time.
package gip

import (
    "context"
    "encoding/json"
    "errors"
    "fmt"
    "net"
    "sync"
)

type Cobra struct {
    conn net.Conn
    maxPayload uint32

    writeMu sync.Mutex
    seqMu sync.Mutex
    sequences map[uint32]uint64

    closeOnce sync.Once
    closeErr error
}

// New wraps an established connection. It is useful for accepted server
// connections, tests, and transports other than Unix sockets.
func New(conn net.Conn, opts ...Option) (*Cobra, error) {
    if conn == nil {
        return nil, errors.New("gip: nil connection")
    }
    cfg, err := applyOptions(opts)
    if err != nil {
        return nil, err
    }
    return &Cobra{
        conn: conn,
        maxPayload: cfg.maxPayload,
        sequences: make(map[uint32]uint64),
    }, nil
}

// DialUnix connects to a Unix domain stream socket.
func DialUnix(ctx context.Context, socketPath string, opts ...Option) (*Cobra, error) {
    if socketPath == "" {
        return nil, errors.New("gip: empty Unix socket path")
    }
    d := net.Dialer{}
    conn, err := d.DialContext(ctx, "unix", socketPath)
    if err != nil {
        return nil, fmt.Errorf("gip: dial unix %q: %w", socketPath, err)
    }
    c, err := New(conn, opts...)
    if err != nil {
        _ = conn.Close()
        return nil, err
    }
    return c, nil
}

// Write serializes and writes one complete packet. Set either JSON or Data,
// but not both. A zero Sequence is assigned automatically per StreamID.
func (c *Cobra) Write(p *CobraPayload) error {
    if c == nil || c.conn == nil {
        return errors.New("gip: nil Cobra connection")
    }
    if p == nil {
        return errors.New("gip: nil packet")
    }
    if p.JSON != nil && p.Data != nil {
        return errors.New("gip: set either JSON or Data, not both")
    }

    data := p.Data
    if p.JSON != nil {
        var err error
        data, err = json.Marshal(p.JSON)
        if err != nil {
            return fmt.Errorf("gip: marshal JSON payload: %w", err)
        }
    }
    if uint64(len(data)) > uint64(c.maxPayload) {
        return ErrPayloadTooBig
    }

    c.writeMu.Lock()
    defer c.writeMu.Unlock()

    sequence := p.Sequence
    if sequence == 0 {
        c.seqMu.Lock()
        c.sequences[p.StreamID]++
        sequence = c.sequences[p.StreamID]
        c.seqMu.Unlock()
    }

    h := wireHeader{
        Version: ProtocolVersion,
        Type: p.Type,
        Flags: p.Flags,
        StreamID: p.StreamID,
        Sequence: sequence,
        RequestID: p.RequestID,
        Length: uint32(len(data)),
    }

    if err := writeAll(c.conn, marshalHeader(h)); err != nil {
        return fmt.Errorf("gip: write header: %w", err)
    }
    if err := writeAll(c.conn, data); err != nil {
        return fmt.Errorf("gip: write payload: %w", err)
    }
    return nil
}

// Read reads exactly one complete packet. Do not call it concurrently from
// multiple goroutines; use one reader and dispatch packets by StreamID/Type.
func (c *Cobra) Read() (*CobraPayload, error) {
    if c == nil || c.conn == nil {
        return nil, errors.New("gip: nil Cobra connection")
    }

    b := make([]byte, HeaderSize)
    if _, err := readFull(c.conn, b); err != nil {
        return nil, err
    }
    h, err := unmarshalHeader(b)
    if err != nil {
        return nil, err
    }
    if h.Length > c.maxPayload {
        return nil, ErrPayloadTooBig
    }

    data := make([]byte, int(h.Length))
    if _, err := readFull(c.conn, data); err != nil {
        return nil, err
    }

    return &CobraPayload{
        Type: h.Type,
        Flags: h.Flags,
        StreamID: h.StreamID,
        Sequence: h.Sequence,
        RequestID: h.RequestID,
        Data: data,
    }, nil
}

func readFull(conn net.Conn, b []byte) (int, error) {
    // io.ReadFull is used via a small helper to keep the connection API explicit.
    return readExactly(conn, b)
}

// Close closes the underlying connection. It is safe to call more than once.
func (c *Cobra) Close() error {
    if c == nil {
        return nil
    }
    c.closeOnce.Do(func() {
        if c.conn != nil {
            c.closeErr = c.conn.Close()
        }
    })
    return c.closeErr
}

// LocalAddr returns the local socket address.
func (c *Cobra) LocalAddr() net.Addr {
    if c == nil || c.conn == nil { return nil }
    return c.conn.LocalAddr()
}

// RemoteAddr returns the remote socket address.
func (c *Cobra) RemoteAddr() net.Addr {
    if c == nil || c.conn == nil { return nil }
    return c.conn.RemoteAddr()
}
