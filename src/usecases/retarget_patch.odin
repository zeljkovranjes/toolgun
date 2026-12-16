package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"

// Patch matching (step 6) rebuilds a motion from clips on the target: these
// load them and size the search's thread pool.

// Example clips for patch matching, each spec FILE or FILE:CLIP (every clip
// of FILE, or the one named), carried onto target's skeleton by bone name.
// FILE may be the target itself; with no specs the target's own clips are
// the examples.
retarget_load_examples :: proc(s: Services, target: Retarget_Source, specs: []string, allocator := context.allocator) -> (clips: []domain.Clip, error: string) {
	context.allocator = allocator
	out := make([dynamic]domain.Clip)
	if len(specs) == 0 {
		if len(target.clips) == 0 {
			return nil, fmt.aprintf("%s has no clips to match against: name example clips on the target (--examples FILE[:CLIP])", filepath.base(target.path))
		}
		error = append_examples(s, target, target, "", &out)
		return out[:], error
	}
	for spec in specs {
		file, name := split_example(spec)
		from := target
		if file != "" && file != target.path {
			opened, open_error := retarget_open(s, file, images = false)
			if open_error != "" {
				return nil, open_error
			}
			from = opened
		}
		if error = append_examples(s, from, target, name, &out); error != "" {
			return nil, error
		}
	}
	return out[:], ""
}

// Threads the patch search may add to the caller's: one fewer than the
// machine runs at once, at most 31.
retarget_patch_threads :: proc(s: Services) -> int {
	if s.system.read == nil {
		return 0
	}
	return clamp(s.system.read(context.temp_allocator).threads - 1, 0, 31)
}

// The clips of from named name (all of them for ""; a name matches exactly,
// then case-insensitively, then as the part after an FBX take's "Armature|").
@(private = "file")
append_examples :: proc(s: Services, from, target: Retarget_Source, name: string, out: ^[dynamic]domain.Clip) -> string {
	picked := make([dynamic]int, context.temp_allocator)
	for info, i in from.clips {
		if name == "" || info.name == name {
			append(&picked, i)
		}
	}
	if len(picked) == 0 {
		for info, i in from.clips {
			if strings.equal_fold(info.name, name) {
				append(&picked, i)
			}
		}
	}
	if len(picked) == 0 {
		for info, i in from.clips {
			bar := strings.last_index_byte(info.name, '|')
			if bar >= 0 && strings.equal_fold(info.name[bar + 1:], name) {
				append(&picked, i)
			}
		}
	}
	if len(picked) == 0 {
		if name == "" {
			return fmt.aprintf("%s has no clips", filepath.base(from.path))
		}
		return fmt.aprintf("%s has no clip %s", filepath.base(from.path), name)
	}
	same := from.path == target.path
	if !same {
		// Otherwise fit_clip would manufacture a rest pose for every
		// frame and patch matching would use it as an example.
		found := false
		for b in from.skeleton.bones {
			if domain.find_bone(target.skeleton, b.name) >= 0 {
				found = true
				break
			}
		}
		if !found {
			return fmt.aprintf("%s moves none of the target's bones", filepath.base(from.path))
		}
	}
	for i in picked {
		clip, error := retarget_load_clip(s, from, i)
		if error != "" {
			return error
		}
		if !same {
			clip = fit_clip(clip, from.skeleton, target.skeleton, {start = -1, end = -1, scale = 1})
		}
		append(out, clip)
	}
	return ""
}

// FILE:CLIP, the clip after the last colon unless that colon is a Windows
// drive's or what follows it is a path.
@(private = "file")
split_example :: proc(value: string) -> (file, clip: string) {
	colon := strings.last_index_byte(value, ':')
	if colon <= 1 || strings.contains_any(value[colon + 1:], `/\`) {
		return value, ""
	}
	return value[:colon], value[colon + 1:]
}
