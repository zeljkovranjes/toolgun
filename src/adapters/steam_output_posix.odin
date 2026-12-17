#+build linux, darwin, netbsd, openbsd, freebsd
package adapters

import "core:sys/posix"

// Steam's library prints its own lines (the client it loaded, its crash
// reporter's app) on toolgun's console as it starts and stops. Both standard
// outputs go to the null device meanwhile, so only toolgun's lines show.
@(private)
Steam_Output :: struct {
	out, err: posix.FD,
}

@(private)
steam_output_divert :: proc() -> (saved: Steam_Output) {
	saved = {-1, -1}
	null := posix.open("/dev/null", {.WRONLY})
	if null < 0 {
		return
	}
	defer posix.close(null)
	saved.out = posix.dup(posix.STDOUT_FILENO)
	saved.err = posix.dup(posix.STDERR_FILENO)
	if saved.out >= 0 {
		posix.dup2(null, posix.STDOUT_FILENO)
	}
	if saved.err >= 0 {
		posix.dup2(null, posix.STDERR_FILENO)
	}
	return
}

@(private)
steam_output_restore :: proc(saved: Steam_Output) {
	if saved.out >= 0 {
		posix.dup2(saved.out, posix.STDOUT_FILENO)
		posix.close(saved.out)
	}
	if saved.err >= 0 {
		posix.dup2(saved.err, posix.STDERR_FILENO)
		posix.close(saved.err)
	}
}
