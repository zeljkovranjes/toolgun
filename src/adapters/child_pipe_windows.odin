package adapters

import "core:os"
import win "core:sys/windows"

// os.pipe makes both ends inheritable on Windows. A child holding its own
// stdin writer never sees EOF. Start private so even a concurrent launch
// cannot inherit the parent's handle.
child_pipe :: proc(child_reads: bool) -> (reader, writer: ^os.File, err: os.Error) {
	r, w: win.HANDLE
	if !win.CreatePipe(&r, &w, nil, 0) {
		return nil, nil, os.Platform_Error(win.GetLastError())
	}
	if !win.SetHandleInformation(child_reads ? r : w, win.HANDLE_FLAG_INHERIT, win.HANDLE_FLAG_INHERIT) {
		err = os.Platform_Error(win.GetLastError())
		win.CloseHandle(r)
		win.CloseHandle(w)
		return
	}
	return os.new_file(uintptr(r), ""), os.new_file(uintptr(w), ""), nil
}
