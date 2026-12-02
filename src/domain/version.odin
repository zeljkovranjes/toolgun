package domain

import "core:strings"

// A released install's build, from the .version file in its folder, which the
// engine reads in Application.TryLoadVersionInfo: the version, the build's id,
// the branch it was built from, who built it and when (dd/MM/yyyy HH:mm:ss,
// UTC), one per line. Source builds have none.
Engine_Version :: struct {
	version: string,
	build:   string,
	branch:  string,
	builder: string,
	built:   string,
}

ENGINE_VERSION_FILE :: ".version"

parse_engine_version :: proc(text: string) -> (version: Engine_Version, ok: bool) {
	lines := strings.split_lines(text, context.temp_allocator)
	if len(lines) < 5 {
		return
	}
	date := strings.trim_space(lines[4])
	// dd/MM/yyyy HH:mm:ss
	if len(date) != 19 || date[2] != '/' || date[5] != '/' || date[10] != ' ' {
		return
	}
	version = Engine_Version {
		version = strings.clone(strings.trim_space(lines[0])),
		build   = strings.clone(strings.trim_space(lines[1])),
		branch  = strings.clone(strings.trim_space(lines[2])),
		builder = strings.clone(strings.trim_space(lines[3])),
		built   = strings.concatenate({date[6:10], "-", date[3:5], "-", date[0:2], " ", date[11:16], " UTC"}),
	}
	return version, version.version != ""
}

// The release a version belongs to: 26.11.24a, a hotfix, is release 26.11.24.
release_of :: proc(version: string) -> string {
	return strings.trim_right_proc(version, proc(r: rune) -> bool {return r >= 'a' && r <= 'z'})
}

// Whether a tag names a release: yy.mm.dd, as s&box tags them.
is_release_tag :: proc(tag: string) -> bool {
	if len(tag) != 8 || tag[2] != '.' || tag[5] != '.' {
		return false
	}
	for c, i in transmute([]byte)tag {
		if i != 2 && i != 5 && (c < '0' || c > '9') {
			return false
		}
	}
	return true
}
