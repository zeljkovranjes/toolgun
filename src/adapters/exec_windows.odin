package adapters

import "core:os"

// Runs a program in toolgun's place and waits for it: Windows cannot replace a
// process with another. The game gets no input or output: toolgun gave up its
// console window, so Steam's launch through it shows no extra window.
@(private)
exec_process :: proc(command: []string, env: []string) -> (exit_code: int, error: string) {
	process, err := os.process_start({command = command, env = with_env(env)})
	if err != nil {
		return -1, os.error_string(err)
	}
	state, wait_err := os.process_wait(process)
	if wait_err != nil {
		return -1, os.error_string(wait_err)
	}
	return state.exit_code, ""
}
