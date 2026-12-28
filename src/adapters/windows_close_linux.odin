package adapters

import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

@(private = "file")
Atom :: c.ulong
@(private = "file")
XID :: c.ulong

// XClientMessageEvent, in the room of an XEvent.
@(private = "file")
Client_Message :: struct {
	type:         c.int,
	serial:       c.ulong,
	send_event:   c.int,
	display:      rawptr,
	window:       XID,
	message_type: Atom,
	format:       c.int,
	data:         [5]c.long,
	rest:         [12]c.long,
}

@(private = "file")
X :: struct {
	XOpenDisplay:       proc "c" (name: cstring) -> rawptr,
	XCloseDisplay:      proc "c" (display: rawptr) -> c.int,
	XDefaultRootWindow: proc "c" (display: rawptr) -> XID,
	XInternAtom:        proc "c" (display: rawptr, name: cstring, only_if_exists: c.int) -> Atom,
	XGetWindowProperty: proc "c" (display: rawptr, window: XID, property: Atom, offset, length: c.long, delete: c.int, wanted: Atom, type: ^Atom, format: ^c.int, count, after: ^c.ulong, value: ^rawptr) -> c.int,
	XFree:              proc "c" (data: rawptr) -> c.int,
	XSendEvent:         proc "c" (display: rawptr, window: XID, propagate: c.int, mask: c.long, event: ^Client_Message) -> c.int,
	XSync:              proc "c" (display: rawptr, discard: c.int) -> c.int,
	XSetErrorHandler:   proc "c" (handler: rawptr) -> rawptr,
	library:            dynlib.Library,
}

// Asks the windows of pids whose title holds title to close, as the X in the
// title bar does. able is false where toolgun cannot: without an X display
// (s&box itself needs one).
@(private)
close_windows :: proc(pids: []int, title: string) -> (asked, able: bool) {
	x: X
	if _, loaded := dynlib.initialize_symbols(&x, "libX11.so.6", handle_field_name = "library"); !loaded || x.library == nil {
		return
	}
	display := x.XOpenDisplay(nil)
	if display == nil {
		return
	}
	// A window can go while it is looked at, which would end toolgun.
	before := x.XSetErrorHandler(rawptr(proc "c" (display, event: rawptr) -> c.int {return 0}))
	defer {
		x.XCloseDisplay(display)
		x.XSetErrorHandler(before)
	}
	// Under Flatpak a window names its program by the number it has in there.
	known := make([dynamic]int, context.temp_allocator)
	for pid in pids {
		append(&known, pid)
		status, _ := os.read_entire_file(fmt.tprintf("/proc/%d/status", pid), context.temp_allocator)
		_, _, inside := strings.partition(string(status), "NSpid:")
		inside, _, _ = strings.partition(inside, "\n")
		if numbers := strings.fields(inside, context.temp_allocator); len(numbers) > 1 {
			append(&known, strconv.parse_int(numbers[len(numbers) - 1]) or_else pid)
		}
	}
	root := x.XDefaultRootWindow(display)
	read :: proc(x: ^X, display: rawptr, window: XID, name: cstring) -> (value: rawptr, count: int) {
		type: Atom
		format: c.int
		length, after: c.ulong
		// Success is 0.
		if x.XGetWindowProperty(display, window, x.XInternAtom(display, name, 0), 0, 4096, 0, 0, &type, &format, &length, &after, &value) != 0 {
			return nil, 0
		}
		return value, int(length)
	}
	list, count := read(&x, display, root, "_NET_CLIENT_LIST")
	if list == nil {
		return
	}
	defer x.XFree(list)
	for window in ([^]XID)(list)[:count] {
		pid := 0
		if value, n := read(&x, display, window, "_NET_WM_PID"); value != nil {
			pid = n > 0 ? int(([^]c.ulong)(value)[0]) : 0
			x.XFree(value)
		}
		ours := false
		for p in known {
			ours ||= p == pid
		}
		if !ours {
			continue
		}
		value, n := read(&x, display, window, "_NET_WM_NAME")
		if value == nil {
			continue
		}
		named := strings.contains(string(([^]u8)(value)[:n]), title)
		x.XFree(value)
		if !named {
			continue
		}
		CLIENT_MESSAGE :: 33
		REDIRECT_AND_NOTIFY :: 1 << 20 | 1 << 19
		event := Client_Message {
			type         = CLIENT_MESSAGE,
			display      = display,
			window       = window,
			message_type = x.XInternAtom(display, "_NET_CLOSE_WINDOW", 0),
			format       = 32,
			// Now, and asked by a program that stands for the user.
			data         = {0, 2, 0, 0, 0},
		}
		asked |= x.XSendEvent(display, root, 0, REDIRECT_AND_NOTIFY, &event) != 0
	}
	x.XSync(display, 0)
	return asked, true
}
