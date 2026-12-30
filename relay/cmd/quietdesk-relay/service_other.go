//go:build !linux

package main

import "errors"

func reportServiceReady() error { return nil }

var errNoSystemd = errors.New("systemd installation requires Linux")

func serviceDirectory(string, bool) (string, error) { return "", errNoSystemd }
func installService(string) error                   { return errNoSystemd }
