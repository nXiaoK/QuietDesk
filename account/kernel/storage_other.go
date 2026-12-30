//go:build !windows

package kernel

import "os"

func replaceFile(source, target string) error {
	return os.Rename(source, target)
}
