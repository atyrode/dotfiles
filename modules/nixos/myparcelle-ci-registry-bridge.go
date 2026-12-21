// Static TCP-to-Unix stream relay for a CI job's DinD container.
//
// Listens on a container-local loopback address (127.0.0.1:<port>) and forwards
// each accepted connection to the host's read-only Docker Hub pull-through
// mirror socket mounted inside the engine container. Built with CGO_ENABLED=0
// so it runs inside the Alpine DinD image with no shared-library dependencies.
package main

import (
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"
)

const (
	maxConns    = 64
	dialTimeout = 5 * time.Second
)

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintf(os.Stderr, "usage: %s <127.0.0.1:port> <unix-socket>\n", os.Args[0])
		os.Exit(2)
	}
	listenAddr, sockPath := os.Args[1], os.Args[2]
	host, _, err := net.SplitHostPort(listenAddr)
	if err != nil || host != "127.0.0.1" {
		fmt.Fprintf(os.Stderr, "myparcelle-ci-registry-bridge: listen address must bind 127.0.0.1, got %q\n", listenAddr)
		os.Exit(2)
	}

	ln, err := net.Listen("tcp4", listenAddr)
	if err != nil {
		fmt.Fprintf(os.Stderr, "myparcelle-ci-registry-bridge: listen %s: %v\n", listenAddr, err)
		os.Exit(1)
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		_ = ln.Close()
	}()

	sem := make(chan struct{}, maxConns)
	for {
		conn, err := ln.Accept()
		if err != nil {
			select {
			case <-sigCh:
				return
			default:
			}
			// Closed listener from the signal goroutine exits cleanly.
			if opErr, ok := err.(*net.OpError); ok && opErr.Err.Error() == "use of closed network connection" {
				return
			}
			time.Sleep(50 * time.Millisecond)
			continue
		}
		select {
		case sem <- struct{}{}:
			go func(c net.Conn) {
				defer func() { <-sem }()
				proxyConn(c, sockPath)
			}(conn)
		default:
			_ = conn.Close()
		}
	}
}

func proxyConn(client net.Conn, sockPath string) {
	defer client.Close()

	upstream, err := net.DialTimeout("unix", sockPath, dialTimeout)
	if err != nil {
		return
	}
	defer upstream.Close()

	type closeWriter interface {
		CloseWrite() error
	}

	var wg sync.WaitGroup
	wg.Add(2)
	copyHalf := func(dst, src net.Conn) {
		defer wg.Done()
		_, _ = io.Copy(dst, src)
		if cw, ok := dst.(closeWriter); ok {
			_ = cw.CloseWrite()
		}
	}
	go copyHalf(upstream, client)
	go copyHalf(client, upstream)
	wg.Wait()
}
