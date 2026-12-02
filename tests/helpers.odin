// Tests for toolgun's packages. Run with ./build.sh test.
package tests

import "core:os"
import "core:path/filepath"
import "core:testing"

// A folder for one test, removed by the caller with os.remove_all: an absolute
// path with links resolved, as the adapters give paths back (macOS's temporary
// folder is behind /var -> /private/var).
temp_folder :: proc(t: ^testing.T) -> string {
	path, err := os.make_directory_temp("", "toolgun-test-*", context.allocator)
	testing.expect_value(t, err, nil)
	absolute, _ := os.get_absolute_path(path, context.allocator)
	return absolute
}

// Writes a file, making its folder first.
put_file :: proc(t: ^testing.T, path, text: string) {
	_ = os.make_directory_all(filepath.dir(path))
	testing.expect_value(t, os.write_entire_file(path, text), nil)
}

read_text :: proc(path: string) -> string {
	data, _ := os.read_entire_file(path, context.allocator)
	return string(data)
}

join :: proc(parts: ..string) -> string {
	path, _ := filepath.join(parts, context.allocator)
	return path
}
