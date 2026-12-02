#+build !windows
package main

// Only Windows opens a console window for toolgun.
detach_console :: proc() {}
