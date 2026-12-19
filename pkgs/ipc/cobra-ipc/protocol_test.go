package gip

import (
    "bytes"
    "encoding/binary"
    "net"
    "testing"
    "time"
)

func TestPacketRoundTrip(t *testing.T) {
    a, b := net.Pipe()
    defer a.Close()
    defer b.Close()

    sender, _ := New(a)
    receiver, _ := New(b)

    want := &CobraPayload{
        Type: MsgTTYOutput,
        StreamID: 44,
        RequestID: 99,
        Data: []byte("hello terminal"),
    }

    done := make(chan error, 1)
    go func() { done <- sender.Write(want) }()

    got, err := receiver.Read()
    if err != nil {
        t.Fatal(err)
    }
    if err := <-done; err != nil {
        t.Fatal(err)
    }

    if got.Type != want.Type || got.StreamID != want.StreamID ||
        got.RequestID != want.RequestID || !bytes.Equal(got.Data, want.Data) {
        t.Fatalf("packet mismatch: got %#v", got)
    }
    if got.Sequence != 1 {
        t.Fatalf("sequence = %d, want 1", got.Sequence)
    }
}

func TestRejectBadMagic(t *testing.T) {
    b := make([]byte, HeaderSize)
    binary.BigEndian.PutUint32(b[:4], 0x12345678)
    b[4] = ProtocolVersion
    b[5] = HeaderSize
    _, err := unmarshalHeader(b)
    if err != ErrInvalidMagic {
        t.Fatalf("got %v, want ErrInvalidMagic", err)
    }
}

func TestConcurrentWritesAreFramed(t *testing.T) {
    a, b := net.Pipe()
    defer a.Close()
    defer b.Close()
    sender, _ := New(a)
    receiver, _ := New(b)

    const count = 32
    writeDone := make(chan error, count)
    for i := 0; i < count; i++ {
        i := i
        go func() {
            writeDone <- sender.Write(&CobraPayload{
                Type: MsgTelemetry,
                StreamID: uint32(i % 2),
                Data: []byte{byte(i)},
            })
        }()
    }

    readDone := make(chan error, 1)
    go func() {
        for i := 0; i < count; i++ {
            p, err := receiver.Read()
            if err != nil { readDone <- err; return }
            if len(p.Data) != 1 { readDone <- errBadPayload; return }
        }
        readDone <- nil
    }()

    for i := 0; i < count; i++ {
        if err := <-writeDone; err != nil { t.Fatal(err) }
    }
    if err := <-readDone; err != nil { t.Fatal(err) }
}

var errBadPayload = timeoutError("bad payload")
type timeoutError string
func (e timeoutError) Error() string { return string(e) }

func TestReadTimeoutCanBeSetOnUnderlyingConn(t *testing.T) {
    a, b := net.Pipe()
    defer a.Close()
    defer b.Close()
    receiver, _ := New(a)
    _ = a.SetReadDeadline(time.Now().Add(10 * time.Millisecond))
    _, err := receiver.Read()
    if err == nil { t.Fatal("expected read deadline error") }
}
