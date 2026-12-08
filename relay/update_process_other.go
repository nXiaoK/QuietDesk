//go:build !linux

package relay

import "os/exec"

func configureUpdateWorker(*exec.Cmd) {}
