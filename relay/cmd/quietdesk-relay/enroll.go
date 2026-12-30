package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"quietdesk/relay"
)

const officialAccount = "https://desk.xiaok.eu.org"

func startEnrolled(dir string, check bool) error {
	path := func(name string) string { return filepath.Join(dir, "credentials", name) }
	raw, err := relay.ReadEnrollmentFile(path("config.json"), 65536)
	if err != nil {
		return errors.New("cannot read enrollment; run enroll first")
	}
	var cfg relay.InstalledRelay
	if err = json.Unmarshal(raw, &cfg); err != nil || !enrollmentOrigin(cfg.Server) {
		return errors.New("invalid relay configuration")
	}
	address, err := cfg.Endpoint()
	if err != nil {
		return err
	}
	access := path("access")
	if cfg.Plan.Platform {
		access = ""
	}
	return run(":"+address.Port(), path("cert.pem"), path("key.pem"), access, path("tickets"), cfg.Plan.Issuer, cfg.Plan.Node, cfg.Server+relay.UsagePath, os.Getenv("QUIETDESK_RELAY_MANAGEMENT_PROXY"), path("usage"), filepath.Join(dir, "devices.json"), relay.EnrollmentHealthAddress(address.Port()), 1024, 4096, check, nil, exchangeOnly)
}

func enrollmentCommand(args []string, stdin io.Reader) error {
	f := flag.NewFlagSet(args[0], flag.ContinueOnError)
	f.SetOutput(io.Discard)
	dir := f.String("dir", "relay-state", "private relay data directory")
	unit := f.String("install-systemd", "", "create and enable a persistent service for this node ID on Linux")
	var expected string
	f.Func("expect-node", "require a matching relay ID", func(s string) error {
		if !relay.ValidEnrollmentNode(s) || expected != "" {
			return errors.New("expected one valid node ID")
		}
		expected = s
		return nil
	})
	var port uint16
	f.Func("port", "requested platform relay TCP and UDP port", func(s string) error {
		n, err := strconv.ParseUint(s, 10, 16)
		if err != nil || n == 0 || port != 0 {
			return errors.New("expected one port from 1 to 65535")
		}
		port = uint16(n)
		return nil
	})
	server := f.String("server", "", "official account origin (compatibility)")
	token := f.String("token", "", "short-lived one-time token")
	readToken := f.Bool("token-stdin", false, "read one-time token from stdin")
	configure := f.Bool("configure-only", false, "register without starting")
	check := f.Bool("check-config", false, "validate without listening")
	if f.Parse(args[1:]) != nil || f.NArg() != 0 || *dir == "" {
		return errors.New("usage: quietdesk-relay enroll --token-stdin [--port 1..65535] [--expect-node ID] [--dir path] [--configure-only] or serve [--dir path]; use --install-systemd node instead of --dir for a Linux service")
	}
	install, manual := false, false
	f.Visit(func(option *flag.Flag) {
		install = install || option.Name == "install-systemd"
		manual = manual || option.Name == "dir"
	})
	if args[0] == "serve" && (*configure || *readToken || *server != "" || *token != "" || port != 0 || expected != "") {
		return errors.New("serve reads an existing enrollment")
	}
	if args[0] == "enroll" {
		if *server == "" {
			*server = officialAccount
		}
		// Validate old generated commands before reading a one-time token.
		if !enrollmentOrigin(*server) {
			return errors.New("invalid QuietDesk account origin")
		}
	}
	if install {
		if expected != "" && expected != *unit {
			return errors.New("service ID must match expected relay ID")
		}
		expected = *unit
		if manual || *configure || *check {
			return errors.New("service installation selects its own data directory and starts the relay")
		}
		root, err := serviceDirectory(*unit, args[0] == "enroll")
		if err != nil {
			return err
		}
		*dir = root
	}
	if args[0] == "enroll" {
		if *readToken && *token != "" {
			return errors.New("select a single token source")
		}
		if *readToken {
			line, err := bufio.NewReader(io.LimitReader(stdin, 128)).ReadString('\n')
			if err != nil && err != io.EOF {
				return err
			}
			*token = strings.TrimSpace(line)
		}
		if install {
			// Reserve the name before redeeming the token. Remove only the empty
			// directory we created when setup fails before credentials are written.
			if err := os.Mkdir(*dir, 0700); err != nil {
				return err
			}
		}
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		err := relay.ConfigureRelayWithPort(ctx, http.DefaultClient, *dir, *server, *token, expected, port)
		*token = ""
		if err != nil {
			// A successful systemd start can turn the path into a symlink to
			// private state. Never remove that link when the installer returns.
			if install {
				if info, statErr := os.Lstat(*dir); statErr == nil && info.IsDir() {
					_ = os.Remove(*dir)
				}
			}
			return err
		}
		if *configure {
			return startEnrolled(*dir, true)
		}
	}
	if install {
		return installService(*unit)
	}
	return startEnrolled(*dir, *check)
}
