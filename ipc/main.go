package main

import (
	"bufio"
	"fmt"
	"log"
	"net"
	"os"
)

func main() {
	sockPath := os.Getenv("COBRA_SOCK")
	if sockPath == "" {
		log.Fatal("COBRA_SOCK environment variable is not set")
	}

	conn, err := net.Dial("unix", sockPath)
	if err != nil {
		log.Fatal(err)
	}
	defer conn.Close()

	if _, err := fmt.Fprintln(conn, `{"type":"hello"}`); err != nil {
		log.Fatal(err)
	}

	reply, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil {
		log.Fatal(err)
	}

	fmt.Print(reply)
}
