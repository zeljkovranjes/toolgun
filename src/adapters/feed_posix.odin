#+build !windows
package adapters

import "core:sys/posix"

// Writing to a program that has ended is an error to handle, not a reason to
// end as well.
ignore_broken_pipes :: proc() {
	posix.sigignore(.SIGPIPE)
}
