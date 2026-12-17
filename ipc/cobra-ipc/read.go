package gip

import (
    "io"
    "net"
)

func readExactly(conn net.Conn, b []byte) (int, error) {
    return io.ReadFull(conn, b)
}
