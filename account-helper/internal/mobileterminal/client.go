package mobileterminal

import (
	"errors"
	"net"
	"time"

	"golang.org/x/crypto/ssh"
)

var errStopped = errors.New("desktop session ended")

func (s *session) verify(_ string, _ net.Addr, key ssh.PublicKey) error {
	fingerprint := ssh.FingerprintSHA256(key)
	s.mu.Lock()
	if s.phase != "connectingSSH" {
		// A rekey may repeat verification. Never accept a different key.
		match := s.phase != "ended" && fingerprint == s.fingerprint
		s.mu.Unlock()
		if !match {
			return errStopped
		}
		return nil
	}
	s.phase, s.fingerprint = "verify", fingerprint
	s.waitUntil(s.lease, "expired")
	s.mu.Unlock()
	select {
	case <-s.done:
		return errStopped
	case <-s.confirm:
		return nil
	}
}

func (s *session) authenticate() (string, error) {
	s.mu.Lock()
	if s.phase != "authenticating" {
		s.mu.Unlock()
		return "", errStopped
	}
	s.phase = "password"
	s.mu.Unlock()
	select {
	case <-s.done:
		return "", errStopped
	case value := <-s.password:
		return value, nil
	}
}

func (s *session) run(local net.Conn, login string) {
	reason := "failed"
	defer func() {
		local.Close()
		s.mu.Lock()
		defer s.mu.Unlock()
		s.end(reason, true)
	}()
	// There is no local SSH endpoint and no key agent or port forwarding.
	conn, channels, requests, err := ssh.NewClientConn(local, "desktop:22", &ssh.ClientConfig{
		User: login, HostKeyCallback: s.verify, Auth: []ssh.AuthMethod{ssh.PasswordCallback(s.authenticate)},
	})
	if err != nil {
		s.mu.Lock()
		if s.phase == "authenticating" {
			reason = "authentication"
		}
		s.mu.Unlock()
		return
	}
	client := ssh.NewClient(conn, channels, requests)
	defer client.Close()
	shell, err := client.NewSession()
	if err != nil {
		return
	}
	defer shell.Close()
	stdin, err := shell.StdinPipe()
	if err != nil {
		return
	}
	shell.Stdout, shell.Stderr = s, s
	if shell.RequestPty("dumb", 24, 80, ssh.TerminalModes{ssh.ECHO: 1}) != nil || shell.Shell() != nil {
		return
	}
	s.mu.Lock()
	if s.phase == "ended" {
		s.mu.Unlock()
		return
	}
	s.phase = "active"
	s.mu.Unlock()
	go func() {
		for {
			select {
			case <-s.done:
				return
			case input := <-s.input:
				s.mu.Lock()
				allowed := s.phase == "active" && time.Now().Before(s.lease)
				s.mu.Unlock()
				if !allowed {
					return
				}
				if _, err := stdin.Write([]byte(input)); err != nil {
					local.Close()
					return
				}
			}
		}
	}()
	_ = shell.Wait()
	reason = "closed"
}

func (s *session) Write(data []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.phase == "ended" {
		return 0, errStopped
	}
	s.screen.append(data)
	return len(data), nil
}
