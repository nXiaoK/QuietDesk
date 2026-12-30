package main

import "C"

import "quietdesk/account-helper/internal/mobileterminal"

//export qd_terminal_request
func qd_terminal_request(request *C.char) *C.char {
	data := accountInput(request)
	defer clear(data)
	return C.CString(string(mobileterminal.Dispatch(data)))
}
