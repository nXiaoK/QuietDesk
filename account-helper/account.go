package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"io"
	"log"
	"os"
	"path/filepath"
	"sync"

	"quietdesk/account-helper/internal/fixture"
	"quietdesk/account/kernel"
	accountbridge "quietdesk/account/kernel/bridge"
)

func runAccount(args []string, in io.Reader, out, stderr io.Writer) error {
	flags := flag.NewFlagSet("QuietDeskAccountHelper --account", flag.ContinueOnError)
	flags.SetOutput(stderr)
	stateDir := flags.String("state-dir", "", "private account state directory")
	var allowLoopback bool
	if fixture.Enabled {
		flags.BoolVar(&allowLoopback, "test-loopback", true, "allow only isolated loopback services")
	}
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 || !filepath.IsAbs(*stateDir) {
		return errors.New("account mode requires an absolute --state-dir")
	}
	log.SetOutput(io.Discard)
	if fixture.Enabled && !allowLoopback {
		return errors.New("fixture helpers only support loopback services")
	}
	return serveAccount(in, out, *stateDir, allowLoopback)
}

func serveAccount(in io.Reader, out io.Writer, directory string, allowLoopbackHTTP bool) error {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	b := accountbridge.New(kernel.Options{StateDir: directory, AllowLoopbackHTTP: allowLoopbackHTTP})
	defer b.Close()

	input := bufio.NewScanner(in)
	input.Buffer(make([]byte, 8192), accountbridge.MaxRequestBytes+2)
	var writers sync.Mutex
	write := func(response []byte) error {
		writers.Lock()
		defer writers.Unlock()
		if err := ctx.Err(); err != nil {
			return err
		}
		_, err := out.Write(append(response, '\n'))
		return err
	}
	stopReading := func() {
		cancel()
		if reader, ok := in.(*os.File); ok {
			_ = reader.Close()
		}
	}
	var workers sync.WaitGroup
	workersAvailable := make(chan struct{}, 128)
	started := false
	for input.Scan() {
		if ctx.Err() != nil {
			break
		}
		raw := input.Bytes()
		data := append([]byte(nil), raw...)
		clear(raw)
		if !started {
			response := b.DispatchJSON(ctx, data)
			clear(data)
			if err := write(response); err != nil {
				return err
			}
			var result struct {
				Result *accountbridge.StartResult `json:"result"`
			}
			if json.Unmarshal(response, &result) == nil && result.Result != nil && result.Result.Rev != 0 {
				started = true
			}
			continue
		}
		select {
		case <-ctx.Done():
			clear(data)
			continue
		case workersAvailable <- struct{}{}:
			workers.Go(func() {
				defer func() { <-workersAvailable }()
				defer clear(data)
				if err := write(b.DispatchJSON(ctx, data)); err != nil {
					stopReading()
				}
			})
		default:
			var correlation struct {
				ID uint64 `json:"id"`
			}
			_ = json.Unmarshal(data, &correlation)
			clear(data)
			busy := kernel.Error{Code: "internal", Message: "账号请求繁忙，请重试"}
			reply, _ := json.Marshal(accountbridge.Response{ID: correlation.ID, Error: &busy})
			if err := write(reply); err != nil {
				stopReading()
			}
		}
	}
	cancel()
	if writer, ok := out.(*os.File); ok {
		_ = writer.Close()
	}
	b.Close()
	workers.Wait()
	return input.Err()
}
