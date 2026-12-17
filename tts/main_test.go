package main

import (
	"encoding/json"
	"errors"
	"net"
	"testing"

	gip "github.com/sivamanivanaraj/orbitx/ipc/cobra-ipc"
)

func TestSendTextRequestUsesTextOnlyTTSMessage(t *testing.T) {
	clientConn, serverConn := net.Pipe()
	defer clientConn.Close()
	defer serverConn.Close()

	serverResult := make(chan error, 1)
	go func() {
		server, err := gip.New(serverConn)
		if err != nil {
			serverResult <- err
			return
		}

		hello, err := server.Read()
		if err != nil {
			serverResult <- err
			return
		}
		if hello.Type != gip.MsgHello {
			serverResult <- errors.New("expected MsgHello")
			return
		}
		if err := server.Write(&gip.CobraPayload{
			Type:      gip.MsgWelcome,
			Flags:     gip.FlagResponse,
			RequestID: hello.RequestID,
			JSON:      gip.Welcome{Server: "test", ProtocolVersion: 1},
		}); err != nil {
			serverResult <- err
			return
		}

		request, err := server.Read()
		if err != nil {
			serverResult <- err
			return
		}
		if request.Type != gip.MsgTTSRequest {
			serverResult <- errors.New("expected MsgTTSRequest")
			return
		}
		var payload gip.TTSRequest
		if err := json.Unmarshal(request.Data, &payload); err != nil {
			serverResult <- err
			return
		}
		if payload.Text != "hello world" {
			serverResult <- errors.New("unexpected TTS text")
			return
		}
		serverResult <- nil
	}()

	if err := sendTextRequest(clientConn, "hello world"); err != nil {
		t.Fatal(err)
	}
	if err := <-serverResult; err != nil {
		t.Fatal(err)
	}
}
