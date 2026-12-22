package e2e

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/json"
	"io"
	"net"
	"os"
	"os/exec"
	"testing"
	"time"

	"quietdesk/account/kernel"
	"quietdesk/account/wire"
	protocol "quietdesk/relay"
	"quietdesk/server/internal/accounts"
	"quietdesk/server/internal/config"
)

func TestTemporaryAssistKernelsUseScopedRelayHandoff(t *testing.T) {
	f := runServer(t)
	if err := config.Update(t.Context(), f.db, func(s *config.Settings) error { s.TemporaryAssist = true; return nil }); err != nil {
		t.Fatal(err)
	}
	address, trust := accountIDRelay(t, f)
	const username = "assist-tech"
	if _, err := f.service.Accounts.CreateAdmin(t.Context(), accounts.NewAccount{Username: username, Password: password}); err != nil {
		t.Fatal(err)
	}
	tech := openKernel(t, f.url, "Technician fixture")
	if err := tech.LoginPassword(kernel.PasswordLogin{Username: username, Password: password}); err != nil {
		t.Fatal(err)
	}
	device := waitSnapshotWithin(t, tech.Kernel, 20*time.Second, func(s kernel.Snapshot) bool {
		return s.Phase == kernel.LoggedIn && s.Server.Features.TemporaryAssist
	}).Device.UUID
	guest, err := kernel.OpenPortableAssistGuest(t.Context(), f.url, true)
	if err != nil {
		t.Fatal(err)
	}
	defer guest.Close()
	create, err := kernel.NewAssistInvitation()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := guest.Request(t.Context(), create); err != nil {
		t.Fatal(err)
	}
	if claim, err := tech.AssistDevice(t.Context(), wire.AssistRequest{Action: wire.AssistClaim, Code: create.Code}); err != nil ||
		claim.State != wire.AssistConfirmation {
		t.Fatalf("claim failed: %v", err)
	}
	reopened, err := kernel.OpenPortableAssistGuest(t.Context(), f.url, true)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	if _, err := reopened.Request(t.Context(), wire.AssistRequest{Action: wire.AssistStatus, Invite: create.Invite}); err == nil {
		t.Fatal("a new guest process inherited the old invitation")
	}
	req := wire.AssistRequest{Action: wire.AssistHandoff, Invite: create.Invite}
	if before, err := tech.AssistDevice(t.Context(), req); err != nil || before.Handoff != nil {
		t.Fatalf("claim exposed a route without host approval: %v", err)
	}
	decision := wire.AssistRequest{Action: wire.AssistDecide, Invite: req.Invite, Decision: wire.AssistView}
	if result, err := guest.Request(t.Context(), decision); err != nil || result.State != wire.AssistApproved {
		t.Fatalf("host approval failed: %v", err)
	}
	view, err := tech.AssistDevice(t.Context(), req)
	if err != nil || view.Handoff == nil || view.Permission != wire.AssistView || view.Lease <= 0 {
		t.Fatalf("viewer lease missing: %v", err)
	}
	server, err := guest.Request(t.Context(), req)
	if err != nil || server.Handoff == nil || server.Permission != view.Permission ||
		server.Handoff.Session != view.Handoff.Session || server.Handoff.Password != view.Handoff.Password ||
		server.Handoff.Relay.DeviceID == device || server.Handoff.Relay.DeviceID != view.Handoff.Relay.DeviceID ||
		server.Handoff.Relay.Ticket == view.Handoff.Relay.Ticket {
		t.Fatalf("roles did not receive scoped handoff materials: %v", err)
	}
	finishNative := func() {}
	if path := os.Getenv("QUIETDESK_ASSIST_TEST_HOST"); path != "" {
		finishNative = checkNativeAssistance(t, path, os.Getenv("QUIETDESK_ASSIST_TEST_VIEWER"), server.Handoff, view.Handoff)
	} else {
		connect := func() net.Conn {
			t.Helper()
			conn, err := tls.Dial("tcp", address, trust)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { conn.Close() })
			if err := conn.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
				t.Fatal(err)
			}
			return conn
		}
		send := func(conn net.Conn, msg protocol.Message) {
			t.Helper()
			if err := protocol.WriteMessage(conn, msg); err != nil {
				t.Fatal(err)
			}
		}
		expect := func(conn net.Conn, op string) protocol.Message {
			t.Helper()
			msg, err := protocol.ReadMessage(conn)
			if err != nil || msg.Op != op {
				t.Fatalf("expected relay operation %s, got %s (%v)", op, msg.Op, err)
			}
			return msg
		}
		hostTicket, viewerTicket := server.Handoff.Relay, view.Handoff.Relay
		owner := make([]byte, 32)
		if _, err := rand.Read(owner); err != nil {
			t.Fatal(err)
		}
		other := connect()
		send(other, protocol.Message{Op: "connect", DeviceID: device, Ticket: &viewerTicket.Ticket})
		if denied := expect(other, "error"); denied.Error != "unauthorized" {
			t.Fatal("temporary viewer ticket was accepted for an account device")
		}
		registration := connect()
		send(registration, protocol.Message{Op: "register", DeviceID: hostTicket.DeviceID, Ticket: &hostTicket.Ticket, OwnerKey: owner})
		registered := expect(registration, "registered")
		viewer := connect()
		send(viewer, protocol.Message{Op: "connect", DeviceID: viewerTicket.DeviceID, Ticket: &viewerTicket.Ticket})
		incoming := expect(registration, "incoming")
		peer := connect()
		send(peer, protocol.Message{Op: "accept", DeviceID: hostTicket.DeviceID, Ticket: &hostTicket.Ticket,
			CircuitID: incoming.CircuitID, Registration: registered.Registration})
		expect(viewer, "ready")
		expect(peer, "ready")
		if _, err := viewer.Write([]byte("fixture")); err != nil {
			t.Fatal(err)
		}
		var data [7]byte
		if _, err := io.ReadFull(peer, data[:]); err != nil || string(data[:]) != "fixture" {
			t.Fatalf("temporary relay stream did not deliver the fixture: %v", err)
		}
	}
	if reply, err := guest.Request(t.Context(), wire.AssistRequest{Action: wire.AssistConnected, Invite: req.Invite}); err != nil ||
		reply.State != wire.AssistActive || reply.Lease <= 0 {
		t.Fatalf("host could not report the connected session: %v", err)
	}
	if _, err := guest.Request(t.Context(), wire.AssistRequest{Action: wire.AssistClose, Invite: req.Invite}); err != nil {
		t.Fatal(err)
	}
	if reply, err := tech.AssistDevice(t.Context(), req); err != nil || reply.State != wire.AssistEnded || reply.Handoff != nil || reply.Lease != 0 {
		t.Fatalf("viewer did not observe the host's end: %v", err)
	}
	finishNative()
	if retry, err := tech.AssistDevice(t.Context(), wire.AssistRequest{Action: wire.AssistClaim, Code: create.Code}); err == nil &&
		(retry.State.Live() || retry.Handoff != nil) {
		t.Fatal("reusing a consumed code reopened the ended invitation")
	}
	var remaining int
	if err := f.db.QueryRow("SELECT count(*) FROM assist_sessions WHERE handoff IS NOT NULL").Scan(&remaining); err != nil || remaining != 0 {
		t.Fatal("settled assistance retained live handoff credentials")
	}
}

func checkNativeAssistance(t *testing.T, hostPath, viewerPath string, hostRoute, viewerRoute *wire.AssistRoute) func() {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	t.Cleanup(cancel)
	start := func(path string, route *wire.AssistRoute, args ...string) (*exec.Cmd, *json.Encoder, *bufio.Scanner) {
		t.Helper()
		command := exec.CommandContext(ctx, path, args...)
		stdin, err := command.StdinPipe()
		if err != nil {
			t.Fatal(err)
		}
		stdout, err := command.StdoutPipe()
		if err != nil {
			t.Fatal(err)
		}
		command.Stderr = os.Stderr
		if err := command.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = stdin.Close(); _ = command.Process.Kill() })
		encoder := json.NewEncoder(stdin)
		if err := encoder.Encode(route); err != nil {
			t.Fatal("could not deliver native fixture handoff")
		}
		return command, encoder, bufio.NewScanner(stdout)
	}
	expect := func(output *bufio.Scanner, event string) {
		t.Helper()
		var value string
		if !output.Scan() || json.Unmarshal(output.Bytes(), &value) != nil || value != event {
			t.Fatalf("native assistance fixture did not emit %s", event)
		}
	}
	host, commands, hostOutput := start(hostPath, hostRoute, "assistance-fixture")
	expect(hostOutput, "ready")
	viewer, _, viewerOutput := start(viewerPath, viewerRoute)
	expect(viewerOutput, "first-frame")
	if err := commands.Encode("control"); err != nil {
		t.Fatal(err)
	}
	expect(hostOutput, "input")
	t.Log("PASS native Rust host and Swift viewer delivered and decoded an H.264 frame through the ticketed, pinned TLS relay; the subsequent permission snapshot enabled a synthetic key effect")
	return func() {
		t.Helper()
		// Ending the host process first simulates a broken mux transport. The
		// relay would then retain the circuit for its 30-second resume window.
		if err := commands.Encode("disconnect"); err != nil {
			t.Fatal(err)
		}
		if err := viewer.Wait(); err != nil {
			t.Fatalf("viewer did not observe host disconnect: %v", err)
		}
		if err := commands.Encode("end"); err != nil {
			t.Fatal(err)
		}
		if err := host.Wait(); err != nil {
			t.Fatalf("host did not exit after viewer disconnect: %v", err)
		}
		t.Log("PASS closing assistance terminated both native endpoints")
	}
}

func TestTemporaryAssistPortableGuestProcessCancellationAndCrash(t *testing.T) {
	path := os.Getenv("QUIETDESK_ASSIST_TEST_GUEST")
	if path == "" {
		t.Skip("portable guest subprocess fixture")
	}
	f := runServer(t)
	if err := config.Update(t.Context(), f.db, func(s *config.Settings) error { s.TemporaryAssist = true; return nil }); err != nil {
		t.Fatal(err)
	}
	accountIDRelay(t, f)
	const username = "assist-process-tech"
	if _, err := f.service.Accounts.CreateAdmin(t.Context(), accounts.NewAccount{Username: username, Password: password}); err != nil {
		t.Fatal(err)
	}
	tech := openKernel(t, f.url, "Technician fixture")
	if err := tech.LoginPassword(kernel.PasswordLogin{Username: username, Password: password}); err != nil {
		t.Fatal(err)
	}
	waitSnapshotWithin(t, tech.Kernel, 20*time.Second, func(s kernel.Snapshot) bool { return s.Phase == kernel.LoggedIn })

	type result struct {
		Payload json.RawMessage `json:"result"`
		Error   *kernel.Error   `json:"error"`
	}
	launch := func() (*exec.Cmd, io.WriteCloser, func(any, any) *kernel.Error) {
		t.Helper()
		command := exec.CommandContext(t.Context(), path, "-test.run=^TestGuestPipeFixture$")
		command.Env = append(os.Environ(), "QUIETDESK_ASSIST_GUEST_FIXTURE=1")
		stdin, err := command.StdinPipe()
		if err != nil {
			t.Fatal(err)
		}
		stdout, err := command.StdoutPipe()
		if err != nil {
			t.Fatal(err)
		}
		if err := command.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = stdin.Close(); _ = command.Process.Kill() })
		writer, reader := json.NewEncoder(stdin), json.NewDecoder(stdout)
		return command, stdin, func(request, output any) *kernel.Error {
			t.Helper()
			var reply result
			if writer.Encode(request) != nil || reader.Decode(&reply) != nil {
				t.Fatal("portable guest IPC failed")
			}
			if reply.Error == nil && json.Unmarshal(reply.Payload, output) != nil {
				t.Fatal("portable guest IPC reply could not be decoded")
			}
			return reply.Error
		}
	}

	command, pipe, request := launch()
	unreachable, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address := unreachable.Addr().String()
	_ = unreachable.Close()
	var opened bool
	if err := request(map[string]string{"server": "http://" + address}, &opened); err == nil || err.Code != "network" {
		t.Fatal("unreachable account server did not return a network failure")
	}
	if err := request(map[string]string{"server": f.url}, &opened); err != nil || !opened {
		t.Fatal("portable guest failed to open")
	}
	var invite wire.AssistRequest
	var status wire.AssistStatusResponse
	if request(map[string]bool{"new": true}, &invite) != nil || request(invite, &status) != nil {
		t.Fatal("portable guest failed to create an invitation")
	}
	if claim, err := tech.AssistDevice(t.Context(), wire.AssistRequest{Action: wire.AssistClaim, Code: invite.Code}); err != nil ||
		claim.State != wire.AssistConfirmation {
		t.Fatal("technician did not receive the consent stage")
	}
	_ = pipe.Close()
	if err := command.Wait(); err != nil {
		t.Fatal(err)
	}
	if cancelled, err := tech.AssistDevice(t.Context(), wire.AssistRequest{Action: wire.AssistStatus, Invite: invite.Invite}); err != nil ||
		cancelled.State != wire.AssistRevoked {
		t.Fatal("leaving the portable guest did not revoke confirmation")
	}

	crashed, _, request := launch()
	if request(map[string]string{"server": f.url}, &opened) != nil ||
		request(map[string]bool{"new": true}, &invite) != nil || request(invite, &status) != nil {
		t.Fatal("portable guest retry could not create an invitation")
	}
	if err := crashed.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	if err := crashed.Wait(); err == nil {
		t.Fatal("guest fixture did not terminate unexpectedly")
	}
	reborn, pipe, request := launch()
	if request(map[string]string{"server": f.url}, &opened) != nil {
		t.Fatal("new guest process could not start")
	}
	if failure := request(wire.AssistRequest{Action: wire.AssistStatus, Invite: invite.Invite}, &status); failure == nil {
		t.Fatal("crash/reopen retained the old guest identity")
	}
	var fresh wire.AssistRequest
	if request(map[string]bool{"new": true}, &fresh) != nil || fresh.Invite == invite.Invite {
		t.Fatal("the reopened guest did not obtain a new invitation identity")
	}
	_ = pipe.Close()
	if err := reborn.Wait(); err != nil {
		t.Fatal(err)
	}
	t.Log("PASS production guest pipe handler reported unreachable network, revoked on frontend EOF, and used a fresh identity after a killed helper was restarted")
}
