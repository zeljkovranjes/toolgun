package adapters

import "base:runtime"
import "core:strings"
import win32 "core:sys/windows"

// Asks the windows of pids whose title holds title to close, as the X in the
// title bar does. able is false where toolgun cannot.
@(private)
close_windows :: proc(pids: []int, title: string) -> (asked, able: bool) {
	Look :: struct {
		pids:  []int,
		title: string,
		asked: bool,
	}
	look := Look{pids, title, false}
	win32.EnumWindows(proc "system" (window: win32.HWND, data: win32.LPARAM) -> win32.BOOL {
		context = runtime.default_context()
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		look := (^Look)(uintptr(data))
		if !win32.IsWindowVisible(window) {
			return true
		}
		pid: win32.DWORD
		win32.GetWindowThreadProcessId(window, &pid)
		for p in look.pids {
			if p != int(pid) {
				continue
			}
			buffer: [512]u16
			length := win32.GetWindowTextW(window, raw_data(buffer[:]), i32(len(buffer)))
			text, _ := win32.utf16_to_utf8(buffer[:max(length, 0)], context.temp_allocator)
			if strings.contains(text, look.title) {
				look.asked |= bool(win32.PostMessageW(window, win32.WM_CLOSE, 0, 0))
			}
		}
		return true
	}, win32.LPARAM(uintptr(&look)))
	return look.asked, true
}
