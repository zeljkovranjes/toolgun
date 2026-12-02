package domain

import "core:fmt"
import "core:slice"
import "core:strings"

import "../jsondoc"

// The public s&box repository, whose tags are its releases.
UPSTREAM_REPOSITORY :: "Facepunch/sbox-public"
UPSTREAM_BRANCH :: "master"

UPSTREAM_TAGS_URL :: "https://api.github.com/repos/" + UPSTREAM_REPOSITORY + "/tags?per_page=100"
UPSTREAM_MASTER_URL :: "https://api.github.com/repos/" + UPSTREAM_REPOSITORY + "/commits?sha=" + UPSTREAM_BRANCH + "&per_page=1"

// Compares a commit with master; per_page=1 keeps GitHub from listing every commit.
upstream_compare_url :: proc(commit: string, allocator := context.allocator) -> string {
	return fmt.aprintf("https://api.github.com/repos/%s/compare/%s...%s?per_page=1", UPSTREAM_REPOSITORY, commit, UPSTREAM_BRANCH, allocator = allocator)
}

Upstream :: struct {
	// Release tags, newest first.
	releases:       []string,
	master_commit:  string,
	// ISO 8601, UTC.
	master_date:    string,
	master_subject: string,
	// Commits a source checkout is behind master.
	behind_by:      Maybe(int),
}

// The release tags of GitHub's tag list, newest first.
parse_upstream_releases :: proc(tags: jsondoc.Value, allocator := context.allocator) -> []string {
	array, _ := tags.(jsondoc.Array)
	releases := make([dynamic]string, 0, len(array), allocator)
	for tag in array {
		object, _ := tag.(jsondoc.Object)
		if name := string_member(object, "name"); is_release_tag(name) {
			append(&releases, name)
		}
	}
	slice.reverse_sort(releases[:])
	return releases[:]
}

// The newest commit of GitHub's commit list for master.
parse_upstream_master :: proc(commits: jsondoc.Value, upstream: ^Upstream) -> bool {
	array, _ := commits.(jsondoc.Array)
	if len(array) == 0 {
		return false
	}
	head, _ := array[0].(jsondoc.Object)
	commit := object_member(head, "commit")
	upstream.master_commit = string_member(head, "sha")
	upstream.master_date = string_member(object_member(commit, "committer"), "date")
	upstream.master_subject, _, _ = strings.partition(string_member(commit, "message"), "\n")
	return upstream.master_commit != ""
}

// How many commits master has that a checkout's commit lacks: the comparison's
// ahead_by, as it compares the commit (base) with master (head).
parse_upstream_behind :: proc(comparison: jsondoc.Value) -> (behind_by: int, ok: bool) {
	object := comparison.(jsondoc.Object) or_return
	value := jsondoc.get(object, "ahead_by") or_return
	number := value.(jsondoc.Number) or_return
	for c in transmute([]byte)string(number) {
		if c < '0' || c > '9' {
			return 0, false
		}
		behind_by = behind_by * 10 + int(c - '0')
	}
	return behind_by, true
}

// How many releases came out after this one, when it is in the list.
releases_behind :: proc(releases: []string, release: string) -> (count: int, known: bool) {
	for r, i in releases {
		if r == release {
			return i, true
		}
	}
	return 0, false
}
