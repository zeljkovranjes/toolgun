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

		stderr_r, stderr_w, pipe_err := os.pipe()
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
