#+build windows
package adapters

import "core:sys/windows"

// Steam's library can print its own lines on toolgun's console as it loads,
// starts and stops. The process's standard outputs, which it takes when it
// loads, go to NUL meanwhile, so only toolgun's lines show.
foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system", private = "file")
foreign kernel32 {
	SetStdHandle :: proc(which: windows.DWORD, handle: windows.HANDLE) -> windows.BOOL ---
}

@(private)
Steam_Output :: struct {
	out, err, null: windows.HANDLE,
}

@(private)
steam_output_divert :: proc() -> (saved: Steam_Output) {
	null := windows.CreateFileW(windows.L("NUL"), windows.GENERIC_WRITE, windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE, nil, windows.OPEN_EXISTING, 0, nil)
	if null == windows.INVALID_HANDLE_VALUE {
		return
	}
	saved = {windows.GetStdHandle(windows.STD_OUTPUT_HANDLE), windows.GetStdHandle(windows.STD_ERROR_HANDLE), null}
	SetStdHandle(windows.STD_OUTPUT_HANDLE, null)
	SetStdHandle(windows.STD_ERROR_HANDLE, null)
	return
}

@(private)
steam_output_restore :: proc(saved: Steam_Output) {
	if saved.null == nil {
		return
	}
	SetStdHandle(windows.STD_OUTPUT_HANDLE, saved.out)
	SetStdHandle(windows.STD_ERROR_HANDLE, saved.err)
	windows.CloseHandle(saved.null)
}
