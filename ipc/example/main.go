package main

import (
	"context"
	"fmt"
	"log"
	"os"

	gip "github.com/sivamanivanaraj/orbitx/ipc/cobra-ipc"
)

func main() {
	fmt.Println("Cobra IPC test module")
}

func SayHello() error {
	sockPath := os.Getenv("ORBITX_SOCK")
	if sockPath == "" {
		log.Fatal("ORBITX_SOCK environment variable is not set")
	}

	ctx := context.Background()
	cobra, err := gip.DialUnix(ctx, sockPath)
	if err != nil {
		return err
	}
	defer cobra.Close()

	err = cobra.Write(&gip.CobraPayload{
		Type:      gip.MsgHello,
		RequestID: 1,
		JSON: gip.Hello{
			Client:        "ghost",
			ClientVersion: "1.0.0",
			Capabilities: []string{
				"tty",
				"tts",
				"process",
				"telemetry",
			},
		},
	})
}
