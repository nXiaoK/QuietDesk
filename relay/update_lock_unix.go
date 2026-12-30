//go:build linux || darwin

package relay

import (
	"os"
	"path/filepath"
	"syscall"
)

func lockUpdateDirectory(directory string) (*os.File, error) {
	file, err := os.OpenFile(filepath.Join(directory, "supervisor.lock"), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	if err = syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		file.Close()
		return nil, err
	}
	return file, nil
}
