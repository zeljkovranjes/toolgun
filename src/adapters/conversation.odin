package adapters

import "base:runtime"
import "core:bytes"
import "core:os"
import "core:strings"
import "core:time"

import "../usecases"

@(private = "file")
Talk :: struct {
	process:   os.Process,
	input:     ^os.File,
	output:    ^os.File,
	// What was read past the last line handed out.
	pending:   [dynamic]byte,
	allocator: runtime.Allocator,
}

// How long a program may take to exit once its input closed.
@(private = "file")
EXIT_GRACE :: 2 * time.Second

converse :: proc(command: []string, working_directory: string) -> (conversation: usecases.Conversation, error: string) {
	child_in, write, in_err := child_pipe(child_reads = true)
	if in_err != nil {
		return {}, os.error_string(in_err)
	}
	read, child_out, out_err := child_pipe(child_reads = false)
	if out_err != nil {
		os.close(child_in)
		os.close(write)
		return {}, os.error_string(out_err)
	}
	process, start_err := os.process_start({command = command, working_dir = working_directory, stdin = child_in, stdout = child_out})
	os.close(child_in)
	os.close(child_out)
	if start_err != nil {
		os.close(write)
		os.close(read)
		return {}, os.error_string(start_err)
	}
	talk := new(Talk)
	talk^ = {process = process, input = write, output = read, allocator = context.allocator}
	talk.pending = make([dynamic]byte)
	return {data = talk, write = talk_write, read = talk_read, close = talk_close}, ""
}

@(private = "file")
talk_write :: proc(data: rawptr, line: string) -> bool {
	talk := (^Talk)(data)
	text := strings.concatenate({line, "\n"}, context.temp_allocator)
	for rest := transmute([]byte)text; len(rest) > 0; {
		n, err := os.write(talk.input, rest)
		if err != nil || n <= 0 {
			return false
		}
		rest = rest[n:]
	}
	return true
}

@(private = "file")
talk_read :: proc(data: rawptr, allocator: runtime.Allocator) -> (line: string, ok: bool) {
	talk := (^Talk)(data)
	buffer: [16 * 1024]byte
	// Where the search for a line break goes on from.
	seen := 0
	for {
		if at := bytes.index_byte(talk.pending[seen:], '\n'); at >= 0 {
			end := seen + at
			line = strings.clone(strings.trim_right(string(talk.pending[:end]), "\r"), allocator)
			remove_range(&talk.pending, 0, end + 1)
			return line, true
		}
		seen = len(talk.pending)
		n, err := os.read(talk.output, buffer[:])
		if err != nil || n <= 0 {
			return "", false
		}
		append(&talk.pending, ..buffer[:n])
	}
}

@(private = "file")
talk_close :: proc(data: rawptr) {
	talk := (^Talk)(data)
	context.allocator = talk.allocator
	os.close(talk.input)
	if state, err := os.process_wait(talk.process, EXIT_GRACE); err != nil || !state.exited {
		_ = os.process_kill(talk.process)
		_, _ = os.process_wait(talk.process)
	}
	os.close(talk.output)
	delete(talk.pending)
	free(talk)
}
