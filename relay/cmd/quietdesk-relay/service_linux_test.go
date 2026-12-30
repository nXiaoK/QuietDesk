package main

import (
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestInstallPublishesOnlyOneUnit(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "quietdesk-rtest.service")
	old := []byte("original service")
	if err := publishUnit(path, old); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"alias", "missing"} {
		link := filepath.Join(dir, name)
		target := path
		if name == "missing" {
			target += ".absent"
		}
		if err := os.Symlink(target, link); err != nil {
			t.Fatal(err)
		}
		if err := publishUnit(link, []byte("replacement")); !errors.Is(err, os.ErrExist) {
			t.Fatalf("published over a link: %v", err)
		}
	}
	if err := publishUnit(path, []byte("replacement")); !errors.Is(err, os.ErrExist) {
		t.Fatalf("overwrote service: %v", err)
	}
	data, err := os.ReadFile(path)
	if err != nil || string(data) != string(old) {
		t.Fatal("existing service changed", err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 3 {
		t.Fatal("unexpected staging files", err)
	}
}

func TestServiceReadinessRequiresExplicitOptIn(t *testing.T) {
	socket := filepath.Join(t.TempDir(), "notify")
	t.Setenv("NOTIFY_SOCKET", socket)
	t.Setenv("QUIETDESK_RELAY_NOTIFY", "")
	if err := reportServiceReady(); err != nil {
		t.Fatal("unrelated invocation tried to notify", err)
	}
	t.Setenv("QUIETDESK_RELAY_NOTIFY", "1")
	if err := reportServiceReady(); err == nil {
		t.Fatal("accepted missing manager")
	}
	conn, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: socket, Net: "unixgram"})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err = reportServiceReady(); err != nil {
		t.Fatal(err)
	}
	if err = conn.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	packet := make([]byte, 64)
	n, err := conn.Read(packet)
	if err != nil || string(packet[:n]) != "READY=1" {
		t.Fatal("missing readiness notification", err)
	}
}

func TestServiceInstallRejectsAmbiguousSettings(t *testing.T) {
	for _, args := range [][]string{
		{"serve", "--install-systemd", "r1", "--server", "https://example.invalid"},
		{"serve", "--install-systemd", "r1", "--check-config"},
		{"enroll", "--install-systemd", "r1", "--dir", "relay-state"},
		{"enroll", "--install-systemd", "r1", "--configure-only"},
		{"enroll", "--install-systemd", "../r1"},
		{"enroll", "--install-systemd", "r1\nExecStart=ignored"},
		{"serve", "--install-systemd="},
	} {
		if err := enrollmentCommand(args, strings.NewReader("")); err == nil {
			t.Fatalf("unsafe installation flags: %q", args)
		}
	}
}
