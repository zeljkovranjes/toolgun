#+build !windows
package adapters

import "core:os"

child_pipe :: proc(child_reads: bool) -> (^os.File, ^os.File, os.Error) {
	return os.pipe()
}
