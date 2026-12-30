//go:build !windows

package relay

import (
	"errors"
	"io"
	"os"
	"syscall"
)

func ensureEnrollmentDir(dir string) error {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	st, err := os.Lstat(dir)
	if err != nil || !st.IsDir() || st.Mode().Perm()&0077 != 0 {
		return errors.New("use a private relay data directory (0700)")
	}
	return nil
}

// ReadPrivateFile never follows a final symlink or blocks opening a special file.
func ReadPrivateFile(path string, limit int64) ([]byte, error) {
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 || stat.Uid != uint32(os.Geteuid()) || stat.Nlink != 1 || info.Size() > limit {
		return nil, errors.New("expected a private, owned, bounded regular file")
	}
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil || int64(len(data)) > limit {
		return nil, errors.New("private file read failed or exceeded its bound")
	}
	current, err := os.Lstat(path)
	if err != nil || !os.SameFile(info, current) {
		return nil, errors.New("private file identity changed")
	}
	return data, nil
}

// ReadEnrollmentFile uses the same owner-only policy as manually installed files on Unix.
func ReadEnrollmentFile(path string, limit int64) ([]byte, error) {
	return ReadPrivateFile(path, limit)
}
