package adapters

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../usecases"

// How long a response is reused before it is fetched again. GitHub allows 60
// requests an hour without a token.
@(private = "file")
CACHE_SECONDS :: 10 * 60

// GETs through curl, which Windows 10 and later, macOS and Linux distributions
// ship, so toolgun links no TLS library. Every URL is fetched by its own curl
// at the same time, into toolgun's cache folder.
@(private)
http_get_all :: proc(urls: []string, allocator: runtime.Allocator) -> []usecases.Http_Response {
	responses := make([]usecases.Http_Response, len(urls), allocator)
	cache, _ := os.user_cache_dir(context.temp_allocator)
	cache, _ = filepath.join({cache, "toolgun"}, context.temp_allocator)
	_ = os.make_directory_all(cache)
	now := time.time_to_unix(time.now())

	Fetch :: struct {
		index:   int,
		file:    string,
		process: os.Process,
		stderr:  ^os.File,
	}
	fetches := make([dynamic]Fetch, context.temp_allocator)

	for url, i in urls {
		name := fmt.tprintf("%016x.json", hash.fnv64a(transmute([]byte)url))
		file, _ := filepath.join({cache, name}, context.temp_allocator)
		if modified, err := os.modification_time_by_path(file); err == nil && now - time.time_to_unix(modified) < CACHE_SECONDS {
			if body, read_err := os.read_entire_file(file, allocator); read_err == nil {
				responses[i].body = body
				continue
			}
		}

		stderr_r, stderr_w, pipe_err := child_pipe(child_reads = false)
		if pipe_err != nil {
			responses[i].error = fmt.aprintf("could not start curl: %s", os.error_string(pipe_err), allocator = allocator)
			continue
		}
		part := strings.concatenate({file, ".part"}, context.temp_allocator)
		command := []string{"curl", "--silent", "--show-error", "--fail", "--location", "--max-time", "10", "--header", "Accept: application/vnd.github+json", "--header", "User-Agent: toolgun", "--output", part, url}
		process, start_err := os.process_start({command = command, stderr = stderr_w})
		os.close(stderr_w)
		if start_err != nil {
			os.close(stderr_r)
			responses[i].error = fmt.aprintf("could not start curl: %s", os.error_string(start_err), allocator = allocator)
			continue
		}
		append(&fetches, Fetch{i, file, process, stderr_r})
	}

	for f in fetches {
		state, wait_err := os.process_wait(f.process)
		message, _ := os.read_entire_file(f.stderr, context.temp_allocator)
		os.close(f.stderr)
		part := strings.concatenate({f.file, ".part"}, context.temp_allocator)
		if wait_err != nil || !state.success {
			text := strings.trim_space(string(message))
			if text == "" {
				text = fmt.tprintf("curl exited with %d", state.exit_code)
			}
			responses[f.index].error = strings.clone(text, allocator)
			_ = os.remove(part)
			continue
		}
		_ = os.rename(part, f.file)
		body, _ := os.read_entire_file(f.file, allocator)
		responses[f.index].body = body
	}
	return responses
}

// Bodies up to this go to curl inside its configuration, through its stdin.
@(private = "file")
INLINE_BODY :: 64 * 1024

// Marks where curl's --write-out starts after the body on its output.
@(private = "file")
STATUS_MARK :: "\n\x01toolgun-status:"

// One request through curl. Everything that can carry a secret (the URL,
// the headers, a small body) goes to curl as its configuration on stdin
// (--config -), never on its command line; the body comes back on its
// stdout, the status after it.
@(private)
http_request :: proc(request: usecases.Http_Request, allocator: runtime.Allocator) -> (reply: usecases.Http_Reply) {
	config := strings.builder_make(context.temp_allocator)
	option :: proc(b: ^strings.Builder, name, value: string) {
		strings.write_string(b, name)
		strings.write_string(b, " = \"")
		for c in transmute([]byte)value {
			switch c {
			case '"':
				strings.write_string(b, `\"`)
			case '\\':
				strings.write_string(b, `\\`)
			case '\n':
				strings.write_string(b, `\n`)
			case '\r':
				strings.write_string(b, `\r`)
			case '\t':
				strings.write_string(b, `\t`)
			case:
				strings.write_byte(b, c)
			}
		}
		strings.write_string(b, "\"\n")
	}
	method := request.method != "" ? request.method : "GET"
	strings.write_string(&config, "silent\nshow-error\n")
	option(&config, "url", request.url)
	option(&config, "request", method)
	for h in request.headers {
		option(&config, "header", h)
	}
	option(&config, "max-time", fmt.tprint(request.timeout > 0 ? request.timeout : 120))
	option(&config, "connect-timeout", "20")
	option(&config, "write-out", strings.concatenate({STATUS_MARK, "%{http_code}"}, context.temp_allocator))
	temporary := ""
	defer if temporary != "" {
		_ = os.remove(temporary)
	}
	switch {
	case request.body_file != "":
		if method == "PUT" {
			option(&config, "upload-file", request.body_file)
		} else {
			option(&config, "data-binary", strings.concatenate({"@", request.body_file}, context.temp_allocator))
		}
	case len(request.body) > INLINE_BODY:
		file, err := os.create_temp_file("", "toolgun-request-*")
		if err != nil {
			reply.error = fmt.aprintf("could not write the request: %s", os.error_string(err), allocator = allocator)
			return
		}
		temporary = strings.clone(os.name(file), context.temp_allocator)
		_, write_err := os.write(file, request.body)
		os.close(file)
		if write_err != nil {
			reply.error = fmt.aprintf("could not write the request: %s", os.error_string(write_err), allocator = allocator)
			return
		}
		option(&config, "data-binary", strings.concatenate({"@", temporary}, context.temp_allocator))
	case len(request.body) > 0:
		option(&config, "data-binary", string(request.body))
	}

	stdin_r, stdin_w, in_err := child_pipe(child_reads = true)
	if in_err != nil {
		reply.error = fmt.aprintf("could not start curl: %s", os.error_string(in_err), allocator = allocator)
		return
	}
	stdout_r, stdout_w, out_err := child_pipe(child_reads = false)
	if out_err != nil {
		os.close(stdin_r)
		os.close(stdin_w)
		reply.error = fmt.aprintf("could not start curl: %s", os.error_string(out_err), allocator = allocator)
		return
	}
	stderr_r, stderr_w, err_err := child_pipe(child_reads = false)
	if err_err != nil {
		os.close(stdin_r)
		os.close(stdin_w)
		os.close(stdout_r)
		os.close(stdout_w)
		reply.error = fmt.aprintf("could not start curl: %s", os.error_string(err_err), allocator = allocator)
		return
	}
	process, start_err := os.process_start({command = {"curl", "--config", "-"}, stdin = stdin_r, stdout = stdout_w, stderr = stderr_w})
	os.close(stdin_r)
	os.close(stdout_w)
	os.close(stderr_w)
	defer os.close(stdout_r)
	defer os.close(stderr_r)
	if start_err != nil {
		os.close(stdin_w)
		reply.error = fmt.aprintf("could not start curl: %s", os.error_string(start_err), allocator = allocator)
		return
	}
	// curl reads all of its configuration before it sends anything.
	_, _ = os.write(stdin_w, config.buf[:])
	os.close(stdin_w)
	strings.builder_reset(&config)

	output := make([dynamic]byte, 0, 4096, context.temp_allocator)
	errors := make([dynamic]byte, 0, 256, context.temp_allocator)
	buffer: [64 * 1024]byte
	drain :: proc(r: ^os.File, buffer: []byte, into: ^[dynamic]byte) {
		for {
			ready, err := os.pipe_has_data(r)
			if err != nil || !ready {
				return
			}
			n, read_err := os.read(r, buffer)
			if n > 0 {
				append(into, ..buffer[:n])
			}
			if n <= 0 || read_err != nil {
				return
			}
		}
	}
	state: os.Process_State
	for !state.exited {
		if usecases.progress_cancelled(request.progress) && !reply.cancelled {
			reply.cancelled = true
			_ = os.process_kill(process)
		}
		drain(stdout_r, buffer[:], &output)
		drain(stderr_r, buffer[:], &errors)
		wait_err: os.Error
		state, wait_err = os.process_wait(process, 50 * time.Millisecond)
		if wait_err != nil && wait_err != .Timeout {
			reply.error = fmt.aprintf("could not wait for curl: %s", os.error_string(wait_err), allocator = allocator)
			return
		}
	}
	drain(stdout_r, buffer[:], &output)
	drain(stderr_r, buffer[:], &errors)
	if reply.cancelled {
		reply.error = strings.clone("cancelled", allocator)
		return
	}
	body := output[:]
	if mark := strings.last_index(string(body), STATUS_MARK); mark >= 0 {
		code := string(body[mark + len(STATUS_MARK):])
		for c in transmute([]byte)strings.trim_space(code) {
			if c >= '0' && c <= '9' {
				reply.status = reply.status * 10 + int(c - '0')
			}
		}
		body = body[:mark]
	}
	if !state.success || state.exit_code != 0 || reply.status == 0 {
		text := strings.trim_space(string(errors[:]))
		// curl's message names the host; the address's query can be a secret.
		text, _ = strings.replace_all(text, request.url, "the address", context.temp_allocator)
		if text == "" {
			text = fmt.tprintf("curl exited with %d", state.exit_code)
		}
		reply.error = strings.clone(text, allocator)
		return
	}
	reply.body = make([]byte, len(body), allocator)
	copy(reply.body, body)
	return
}
