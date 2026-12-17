package main

import (
	"errors"
	"flag"
	"fmt"
	"net"
	"os"
	"strings"
	"time"

	gip "github.com/sivamanivanaraj/orbitx/ipc/cobra-ipc"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "tts:", err)
		os.Exit(1)
	}
}

func run() error {
	transport := flag.String("transport", "unix", "transport: unix or tcp")
	socketPath := flag.String("socket", os.Getenv("COBRA_SOCK"), "Unix socket path")
	tcpAddress := flag.String("tcp", "", "TCP address of the OrbitX app (host:8765)")
	flag.Usage = func() {
		fmt.Fprintf(flag.CommandLine.Output(), "Usage: tts [options] <text>\n")
		flag.PrintDefaults()
	}
	flag.Parse()

	text := strings.TrimSpace(strings.Join(flag.Args(), " "))
	if text == "" {
		return errors.New("text is required")
	}

	selectedTransport := *transport
	if *tcpAddress != "" {
		selectedTransport = "tcp"
	}

	var (
		conn net.Conn
		err  error
	)
	switch selectedTransport {
	case "unix":
		if *socketPath == "" {
			return errors.New("Unix socket path is required; set COBRA_SOCK or use --socket")
		}
		conn, err = net.DialTimeout("unix", *socketPath, 5*time.Second)
	case "tcp":
		if *tcpAddress == "" {
			return errors.New("TCP address is required; use --tcp host:8765")
		}
		conn, err = net.DialTimeout("tcp", *tcpAddress, 5*time.Second)
	default:
		return fmt.Errorf("unsupported transport %q", selectedTransport)
	}
	if err != nil {
		return fmt.Errorf("connect: %w", err)
	}
	defer conn.Close()

	if err := conn.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		return fmt.Errorf("set socket deadline: %w", err)
	}
	if err := sendTextRequest(conn, text); err != nil {
		return err
	}
	fmt.Println("TTS text request sent.")
	return nil
}

func sendTextRequest(conn net.Conn, text string) error {
	client, err := gip.New(conn)
	if err != nil {
		return err
	}

	if err := client.Write(&gip.CobraPayload{
		Type:      gip.MsgHello,
		RequestID: 1,
		JSON: gip.Hello{
			Client:        "orbitx-tts",
			ClientVersion: "1.0.0",
			Capabilities:  []string{"tts"},
		},
	}); err != nil {
		return fmt.Errorf("send hello: %w", err)
	}
	reply, err := client.Read()
	if err != nil {
		return fmt.Errorf("read welcome: %w", err)
	}
	if reply.Type != gip.MsgWelcome || reply.RequestID != 1 {
		return fmt.Errorf("unexpected handshake response: type=%#x request_id=%d", reply.Type, reply.RequestID)
	}

	return client.Write(&gip.CobraPayload{
		Type:     gip.MsgTTSRequest,
		StreamID: 1,
		JSON:     gip.TTSRequest{Text: text},
	})
}
