package main

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"os"
	"os/signal"
	"syscall"
	"time"

	"quietdesk/account/kernel"
	"quietdesk/account/wire"
)

type request struct {
	Server string `json:"server,omitempty"`
	New    bool   `json:"new,omitempty"`
	wire.AssistRequest
}

type response struct {
	Result any      `json:"result,omitempty"`
	Error  *failure `json:"error,omitempty"`
}

type failure struct {
	kernel.Error
	RetryAfter int `json:"retryAfter,omitempty"`
}

func main() {
	signal.Ignore(syscall.SIGPIPE)
	serve(os.Stdin, os.Stdout, false)
}

func serve(stdin io.Reader, stdout io.Writer, allowLoopback bool) {
	// The portable frontend owns the pipe. EOF also covers an abnormal frontend exit.
	input := bufio.NewScanner(stdin)
	output := json.NewEncoder(stdout)
	var guest *kernel.AssistGuest
	var invite string
	defer func() {
		if guest != nil {
			guest.Close()
		}
	}()
	for input.Scan() {
		var req request
		var reply response
		ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
		var err error
		switch {
		case json.Unmarshal(input.Bytes(), &req) != nil:
			err = kernel.ErrInvalid
		case guest == nil:
			guest, err = kernel.OpenPortableAssistGuest(ctx, req.Server, allowLoopback)
			reply.Result = guest != nil
		case req.New:
			var created wire.AssistRequest
			created, err = kernel.NewAssistInvitation()
			invite = created.Invite
			reply.Result = created
		default:
			status, actionErr := guest.Request(ctx, req.AssistRequest)
			if actionErr == nil {
				invite = status.Invite
				if !status.State.Live() {
					invite = ""
				}
				reply.Result = status
			}
			err = actionErr
		}
		cancel()
		if err != nil {
			reply = response{Error: &failure{Error: kernel.PublicError(err), RetryAfter: kernel.AssistRetryAfter(err)}}
		}
		if output.Encode(reply) != nil {
			break
		}
	}
	if guest != nil && invite != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_, _ = guest.Request(ctx, wire.AssistRequest{Action: wire.AssistClose, Invite: invite})
	}
}
