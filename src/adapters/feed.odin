package adapters

import "base:runtime"
import "core:os"
import "core:strings"

import "../usecases"

@(private = "file")
Fed :: struct {
	process:   os.Process,
	input:     ^os.File,
	output:    ^os.File,
	allocator: runtime.Allocator,
}

feed :: proc(command: []string) -> (fed: usecases.Feed, error: string) {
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
	process, start_err := os.process_start({command = command, stdin = child_in, stdout = child_out, stderr = child_out})
	os.close(child_in)
	os.close(child_out)
	if start_err != nil {
		os.close(write)
		os.close(read)
		return {}, os.error_string(start_err)
	}
	ignore_broken_pipes()
	f := new(Fed)
	f^ = {process, write, read, context.allocator}
	return {data = f, write = fed_write, close = fed_close}, ""
}

@(private = "file")
fed_write :: proc(data: rawptr, bytes: []byte) -> bool {
	f := (^Fed)(data)
	for rest := bytes; len(rest) > 0; {
		n, err := os.write(f.input, rest)
		if err != nil || n <= 0 {
			return false
		}
		rest = rest[n:]
	}
	return true
}

@(private = "file")
fed_close :: proc(data: rawptr, allocator: runtime.Allocator) -> (exit_code: int, said: string) {
	f := (^Fed)(data)
	os.close(f.input)
	text := make([dynamic]byte, context.temp_allocator)
	buffer: [4096]byte
	for {
		n, err := os.read(f.output, buffer[:])
		append(&text, ..buffer[:max(n, 0)])
		if err != nil || n <= 0 {
			break
		}
	}
	state, _ := os.process_wait(f.process)
	os.close(f.output)
	free(f, f.allocator)
	return state.exit_code, strings.clone(strings.trim_space(string(text[:])), allocator)
}
