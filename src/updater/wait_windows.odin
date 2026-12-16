package main

import win32 "core:sys/windows"
import "core:time"

// A Windows process keeps its creator's PID even after that process exits.
// Wait on its handle, or accept that it disappeared before we could open it.
wait_for_parent :: proc(pid: int) -> bool {
	parent := win32.OpenProcess(win32.SYNCHRONIZE, false, u32(pid))
	if parent == nil {
		return win32.GetLastError() == win32.ERROR_INVALID_PARAMETER
	}
	defer win32.CloseHandle(parent)
	return win32.WaitForSingleObject(parent, u32(PARENT_TIMEOUT / time.Millisecond)) == win32.WAIT_OBJECT_0
}
