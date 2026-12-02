#+build !windows
package adapters

import "core:strings"
import "core:sys/posix"

// Replaces toolgun with the program, as env does: it keeps toolgun's process,
// open files and process group, which Steam's launch chain hands down
// (steam-runtime-launch-client forwards file descriptors to the game). Returns
// only when the program could not start.
@(private)
exec_process :: proc(command: []string, env: []string) -> (exit_code: int, error: string) {
	for entry in env {
		name, equals, value := strings.partition(entry, "=")
		if equals == "" {
			posix.unsetenv(strings.clone_to_cstring(name, context.temp_allocator))
		} else {
			posix.setenv(strings.clone_to_cstring(name, context.temp_allocator), strings.clone_to_cstring(value, context.temp_allocator), true)
		}
	}
	argv := make([]cstring, len(command) + 1, context.temp_allocator)
	for arg, i in command {
		argv[i] = strings.clone_to_cstring(arg, context.temp_allocator)
	}
	posix.execvp(argv[0], raw_data(argv))
	return -1, string(posix.strerror(posix.errno()))
}
