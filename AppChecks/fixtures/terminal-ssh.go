// A loopback-only SSH fixture with an ephemeral host key and one test public key.
package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"io"
	"log"
	"net"
	"os"

	"golang.org/x/crypto/ssh"
)

func main() {
	keyBytes, err := os.ReadFile(os.Args[1])
	check(err)
	clientKey, _, _, _, err := ssh.ParseAuthorizedKey(keyBytes)
	check(err)
	_, privateKey, err := ed25519.GenerateKey(rand.Reader)
	check(err)
	hostKey, err := ssh.NewSignerFromKey(privateKey)
	check(err)
	config := &ssh.ServerConfig{PublicKeyCallback: func(meta ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
		if meta.User() != "terminal-fixture" || string(key.Marshal()) != string(clientKey.Marshal()) {
			return nil, fmt.Errorf("unexpected test identity")
		}
		return nil, nil
	}}
	config.AddHostKey(hostKey)
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	check(err)
	defer listener.Close()
	check(os.WriteFile(os.Args[2], append([]byte("fixture "), ssh.MarshalAuthorizedKey(hostKey.PublicKey())...), 0600))
	fmt.Println(listener.Addr().(*net.TCPAddr).Port)
	for {
		conn, err := listener.Accept()
		check(err)
		go serve(conn, config)
	}
}

func serve(conn net.Conn, config *ssh.ServerConfig) {
	defer conn.Close()
	server, channels, requests, err := ssh.NewServerConn(conn, config)
	if err != nil {
		return
	}
	defer server.Close()
	go ssh.DiscardRequests(requests)
	for incoming := range channels {
		if incoming.ChannelType() != "session" {
			incoming.Reject(ssh.UnknownChannelType, "test session only")
			continue
		}
		channel, requests, err := incoming.Accept()
		if err != nil {
			return
		}
		defer channel.Close()
		for request := range requests {
			switch request.Type {
			case "pty-req":
				var pty struct {
					Terminal                               string
					Width, Height, PixelWidth, PixelHeight uint32
					Modes                                  string
				}
				if ssh.Unmarshal(request.Payload, &pty) != nil {
					return
				}
				request.Reply(true, nil)
				fmt.Fprintf(channel, "PTY %dx%d\n", pty.Width, pty.Height)
			case "shell":
				request.Reply(true, nil)
				fmt.Fprintln(channel, "会话已建立")
				go func() {
					defer fmt.Println("SSH closed")
					buf := make([]byte, len("你好\n"))
					if _, err := io.ReadFull(channel, buf); err == nil {
						fmt.Fprintf(channel, "输入 %s", buf)
					}
					io.Copy(io.Discard, channel)
				}()
			case "window-change":
				width := binary.BigEndian.Uint32(request.Payload)
				height := binary.BigEndian.Uint32(request.Payload[4:])
				fmt.Fprintf(channel, "RESIZE %dx%d\n", width, height)
				channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{37}))
				return
			default:
				request.Reply(false, nil)
			}
		}
		return
	}
}

func check(err error) {
	if err != nil {
		log.Fatal(err)
	}
}
