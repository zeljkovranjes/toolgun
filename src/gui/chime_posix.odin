#+build !windows
package main

import "core:os"
import "core:strings"

import "../usecases"

// macOS and Linux play the chime from a WAV in toolgun's cache folder with
// the system's own player: afplay, or the first of pw-play, paplay and aplay
// found. Without one there is no sound, and nothing says so.
chime_run :: proc(s: usecases.Services) {
	cache, cache_error := os.user_cache_dir(context.temp_allocator)
	if cache_error != nil {
		return
	}
	folder := strings.concatenate({cache, "/toolgun"}, context.temp_allocator)
	path := strings.concatenate({folder, "/chime.wav"}, context.temp_allocator)
	if !s.files.make_directory(folder) || !s.files.write_file(path, chime_sound) {
		return
	}
	players := []string{"afplay"} when ODIN_OS == .Darwin else []string{"pw-play", "paplay", "aplay"}
	search, _ := s.env.get("PATH", context.temp_allocator)
	for player in players {
		for dir in strings.split(search, ":", context.temp_allocator) {
			program := strings.concatenate({dir, "/", player}, context.temp_allocator)
			if dir != "" && s.files.kind(program) == .File {
				// Waited for here, on the job's thread, so it leaves nothing behind.
				_, _ = s.processes.run({program, path}, "", {}, nil)
				return
			}
		}
	}
}
