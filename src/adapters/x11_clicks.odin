package adapters

import "core:c"

// X11 sends every press and release twice: once from the mouse or touchpad
// itself and once from the pointer all of them move. SDL listens to both and
// takes the second of two presses in a row for a copy. A window manager holds
// the pointer's events back while it raises the window, so of a click too
// short for that, such as a tap on a touchpad, the copies come after its
// release: press, release, press, release. SDL then reports two clicks, and a
// button opens two file pickers. Copies carry the same server time, which
// tells them apart from a second click.

X11_Clicks :: struct {
	// The server's time of the button event SDL is handling, 0 for any other.
	now:  c.ulong,
	// When SDL last reported a press and a release of each button.
	last: [2][16]c.ulong,
}

// The first members of Xlib's XEvent, XButtonEvent, XGenericEventCookie and
// XInput's XIDeviceEvent.
@(private = "file")
X_Button_Event :: struct {
	type:                    c.int,
	serial:                  c.ulong,
	send_event:              b32,
	display:                 rawptr,
	window, root, subwindow: c.ulong,
	time:                    c.ulong,
}

@(private = "file")
X_Generic_Event :: struct {
	type:              c.int,
	serial:            c.ulong,
	send_event:        b32,
	display:           rawptr,
	extension, evtype: c.int,
	cookie:            c.uint,
	data:              rawptr,
}

@(private = "file")
X_Device_Event :: struct {
	type:              c.int,
	serial:            c.ulong,
	send_event:        b32,
	display:           rawptr,
	extension, evtype: c.int,
	time:              c.ulong,
}

// Takes each X event before SDL does.
x11_clicks_event :: proc "contextless" (clicks: ^X11_Clicks, event: rawptr) {
	// Button presses and releases have the same numbers in the core protocol
	// and in XInput 2.
	PRESS, RELEASE, GENERIC :: 4, 5, 35
	clicks.now = 0
	switch (^c.int)(event)^ {
	case PRESS, RELEASE:
		clicks.now = (^X_Button_Event)(event).time
	case GENERIC:
		generic := (^X_Generic_Event)(event)
		if generic.data != nil && (generic.evtype == PRESS || generic.evtype == RELEASE) {
			clicks.now = (^X_Device_Event)(generic.data).time
		}
	}
}

// Whether a press or release SDL reports is the copy of one it reported.
x11_click_copied :: proc "contextless" (clicks: ^X11_Clicks, down: bool, button: u8) -> bool {
	// The copies of two clicks can come after both.
	LATE_MS :: 5000
	last := &clicks.last[down ? 0 : 1][button % 16]
	// The server's milliseconds start over after 32 bits.
	since := i32(u32(clicks.now) - u32(last^))
	if clicks.now != 0 && last^ != 0 && since <= 0 && since > -LATE_MS {
		return true
	}
	last^ = clicks.now
	return false
}
