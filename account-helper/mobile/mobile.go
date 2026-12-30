// In-process account kernel & mobile terminal C ABI library for QuietDesk iOS (`c-archive`)
// and Android (`c-shared`).
package main

/*
#include <stdint.h>
#include <stdlib.h>
*/
import "C"

import (
	"io"
	"log"
	"runtime/debug"
	"sync"
	"unsafe"
)

var runtimeOnce sync.Once

func initMobileRuntime() {
	runtimeOnce.Do(func() {
		log.SetOutput(io.Discard)
		debug.SetMemoryLimit(64 << 20)
	})
}

//export qd_mobile_free_string
func qd_mobile_free_string(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

func main() {}
