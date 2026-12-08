//go:build linux

package relay

import (
	"os/exec"
	"syscall"
)

func configureUpdateWorker(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGTERM}
}
