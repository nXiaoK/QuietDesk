package main

/*
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"path/filepath"
	"sync"
	"sync/atomic"
	"unsafe"

	"quietdesk/account-helper/internal/fixture"
	"quietdesk/account/kernel"
	"quietdesk/account/kernel/bridge"
)

type accountStartConfig struct {
	bridge.StartParams
	StateDir string `json:"stateDir"`
}

type accountStartResult struct {
	OK     bool   `json:"ok"`
	Handle uint64 `json:"handle,omitempty"`
	Error  string `json:"error,omitempty"`
}

type accountHandle struct {
	bridge *bridge.Bridge
	cancel context.CancelFunc
}

var (
	accountRegistryMu sync.Mutex
	accountRegistry   = make(map[uint64]accountHandle)
	nextAccountHandle atomic.Uint64
)

func accountJSON(value any) []byte {
	encoded, _ := json.Marshal(value)
	return encoded
}

func StartAccountJSON(data []byte) []byte {
	var config accountStartConfig
	if len(data) > bridge.MaxRequestBytes || json.Unmarshal(data, &config) != nil || !filepath.IsAbs(config.StateDir) {
		return accountJSON(accountStartResult{Error: "账号启动配置无效"})
	}
	initMobileRuntime()
	_, cancel := context.WithCancel(context.Background())
	instance := bridge.New(kernel.Options{StateDir: config.StateDir, AllowLoopbackHTTP: fixture.Enabled})
	if _, err := instance.Start(config.StartParams); err != nil {
		cancel()
		return accountJSON(accountStartResult{Error: kernel.PublicError(err).Message})
	}
	id := nextAccountHandle.Add(1)
	accountRegistryMu.Lock()
	accountRegistry[id] = accountHandle{bridge: instance, cancel: cancel}
	accountRegistryMu.Unlock()
	return accountJSON(accountStartResult{OK: true, Handle: id})
}

func RequestAccountJSON(handle uint64, data []byte) []byte {
	accountRegistryMu.Lock()
	instance, ok := accountRegistry[handle]
	accountRegistryMu.Unlock()
	if ok {
		return instance.bridge.DispatchJSON(context.Background(), data)
	}
	var request bridge.Request
	failure := kernel.ErrInvalid
	if len(data) <= bridge.MaxRequestBytes && json.Unmarshal(data, &request) == nil && request.ID != 0 && request.Op != "" {
		failure = kernel.Error{Code: "not_started", Message: "账号内核尚未启动"}
	}
	return accountJSON(bridge.Response{ID: request.ID, Error: &failure})
}

func StopAccount(handle uint64) {
	accountRegistryMu.Lock()
	instance, ok := accountRegistry[handle]
	delete(accountRegistry, handle)
	accountRegistryMu.Unlock()
	if ok {
		instance.cancel()
		instance.bridge.Close()
	}
}

func accountInput(data *C.char) []byte {
	if data == nil {
		return nil
	}
	length := C.strnlen(data, C.size_t(bridge.MaxRequestBytes+1))
	if length > C.size_t(bridge.MaxRequestBytes) {
		return nil
	}
	return C.GoBytes(unsafe.Pointer(data), C.int(length))
}

//export qd_account_start
func qd_account_start(start *C.char) *C.char {
	data := accountInput(start)
	defer clear(data)
	return C.CString(string(StartAccountJSON(data)))
}

//export qd_account_request
func qd_account_request(handle C.uint64_t, request *C.char) *C.char {
	data := accountInput(request)
	defer clear(data)
	return C.CString(string(RequestAccountJSON(uint64(handle), data)))
}

//export qd_account_stop
func qd_account_stop(handle C.uint64_t) {
	StopAccount(uint64(handle))
}
