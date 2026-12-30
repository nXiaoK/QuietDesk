//go:build !linux && !darwin

package relay

import (
	"errors"
	"os"
)

func lockUpdateDirectory(string) (*os.File, error) {
	return nil, errors.New("relay update supervisor is unsupported on this system")
}
