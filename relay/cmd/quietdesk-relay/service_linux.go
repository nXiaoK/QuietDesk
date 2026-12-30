package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"syscall"
	"time"

	"quietdesk/relay"
)

const serviceBinary = "/usr/local/bin/quietdesk-relay"
const unitRoot = "/etc/systemd/system"

func systemctl(args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/systemctl", args...)
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C"}
	cmd.Stderr = os.Stderr
	return cmd.Output()
}

// Validate the requested unit before reading a token. No server-supplied
// address, label, path or secret is interpolated into the service definition.
func serviceDirectory(node string, fresh bool) (string, error) {
	if !relay.ValidEnrollmentNode(node) || os.Geteuid() != 0 {
		return "", errors.New("systemd installation requires root and a valid node ID")
	}
	self, err := os.Stat("/proc/self/exe")
	binary, statErr := os.Lstat(serviceBinary)
	if err != nil || statErr != nil || !os.SameFile(self, binary) || !binary.Mode().IsRegular() ||
		binary.Sys().(*syscall.Stat_t).Uid != 0 || binary.Mode().Perm()&0022 != 0 || binary.Mode().Perm()&0001 == 0 {
		return "", errors.New("install the root-owned executable at " + serviceBinary + " with mode 0755")
	}
	name := "quietdesk-" + node
	unit := name + ".service"
	if _, err := os.Lstat(filepath.Join(unitRoot, unit)); !errors.Is(err, os.ErrNotExist) {
		return "", fmt.Errorf("refusing to replace %s", unit)
	}
	state, err := systemctl("show", unit, "--property=LoadState", "--value")
	if err != nil || string(bytes.TrimSpace(state)) != "not-found" {
		return "", fmt.Errorf("no systemd manager or %s is already defined", unit)
	}
	dir := filepath.Join("/var/lib", name)
	if _, err := os.Lstat(filepath.Join("/var/lib/private", name)); !errors.Is(err, os.ErrNotExist) {
		return "", errors.New("a service already owns private state for this node")
	}
	if info, err := os.Lstat(dir); err == nil {
		if fresh || !info.IsDir() || info.Mode().Perm()&0077 != 0 || info.Sys().(*syscall.Stat_t).Uid != 0 {
			return "", errors.New("existing relay directory; keep it and use serve --install-systemd with its original node ID")
		}
	} else if !errors.Is(err, os.ErrNotExist) || !fresh {
		return "", errors.New("cannot use the relay state directory")
	}
	return dir, nil
}

// With Type=notify, enable --now must wait for the actual relay listeners.
func reportServiceReady() error {
	if os.Getenv("QUIETDESK_RELAY_NOTIFY") != "1" {
		return nil
	}
	socket := os.Getenv("NOTIFY_SOCKET")
	if socket == "" {
		return errors.New("missing systemd notification socket")
	}
	conn, err := net.DialUnix("unixgram", nil, &net.UnixAddr{Name: socket, Net: "unixgram"})
	if err != nil {
		return err
	}
	defer conn.Close()
	if err = conn.SetWriteDeadline(time.Now().Add(3 * time.Second)); err != nil {
		return err
	}
	_, err = conn.Write([]byte("READY=1"))
	return err
}

// Publish a complete unit without renaming over an operator's existing file.
func publishUnit(path string, data []byte) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".quietdesk-unit-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(data); err == nil {
		err = f.Chmod(0644)
	}
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Link(f.Name(), path)
}

func installService(node string) error {
	dir, err := serviceDirectory(node, false)
	if err != nil {
		return err
	}
	cfg, err := relay.ReadPrivateFile(filepath.Join(dir, "credentials/config.json"), 65536)
	var installed relay.InstalledRelay
	if err != nil || json.Unmarshal(cfg, &installed) != nil || installed.Plan.Node != node {
		return errors.New("service ID does not match the installed enrollment")
	}
	endpoint, err := installed.Endpoint()
	if err != nil {
		return err
	}
	if err := startEnrolled(dir, true); err != nil {
		return err
	}
	port, err := strconv.Atoi(endpoint.Port())
	if err != nil {
		return err
	}
	capability := ""
	if port < 1024 {
		capability = "AmbientCapabilities=CAP_NET_BIND_SERVICE\n"
	}
	name := "quietdesk-" + node
	unit := name + ".service"
	content := fmt.Sprintf(`[Unit]
Description=QuietDesk relay %s
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
NotifyAccess=main
Environment=QUIETDESK_RELAY_NOTIFY=1
TimeoutStartSec=25
DynamicUser=yes
StateDirectory=%s
StateDirectoryMode=0700
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
%sExecStart=%s serve --dir %s
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
`, node, name, capability, serviceBinary, dir)
	if err = publishUnit(filepath.Join(unitRoot, unit), []byte(content)); err != nil {
		return fmt.Errorf("credentials retained; cannot install %s: %w", unit, err)
	}
	if _, err = systemctl("daemon-reload"); err == nil {
		_, err = systemctl("enable", "--now", unit)
	}
	if err != nil {
		return fmt.Errorf("credentials and unit retained; check systemctl status %s before retrying enable --now: %w", unit, err)
	}
	fmt.Println("Enabled", unit)
	return nil
}
