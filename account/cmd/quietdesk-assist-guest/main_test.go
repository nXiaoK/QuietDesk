package main

import (
	"os"
	"testing"
)

func TestGuestPipeFixture(t *testing.T) {
	if os.Getenv("QUIETDESK_ASSIST_GUEST_FIXTURE") != "1" {
		t.Skip("subprocess fixture")
	}
	serve(os.Stdin, os.Stdout, true)
	os.Exit(0)
}
