package main

import "core:sys/windows"

// Gives up the console window Windows opened for toolgun.
detach_console :: proc() {
	windows.FreeConsole()
}
