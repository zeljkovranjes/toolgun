package main

import "core:os"
import win "core:sys/windows"

// os.pipe creates two inheritable handles on Windows. The worker must not
// inherit the window's ends: otherwise closing the window cannot signal EOF.
mocap_private_pipe :: proc(file: ^os.File) -> bool {
	return bool(win.SetHandleInformation(win.HANDLE(os.fd(file)), win.HANDLE_FLAG_INHERIT, 0))
}
