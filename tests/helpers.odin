// Tests for toolgun's packages. Run with ./build.sh test.
package tests

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

import "../src/formats/gltf"

// A folder for one test, removed by the caller with os.remove_all: an absolute
// path with links resolved, as the adapters give paths back (macOS's temporary
// folder is behind /var -> /private/var).
temp_folder :: proc(t: ^testing.T) -> string {
	path, err := os.make_directory_temp("", "toolgun-test-*", context.allocator)
	testing.expect_value(t, err, nil)
	absolute, _ := os.get_absolute_path(path, context.allocator)
	return absolute
}

// A path as it is written on every system but Windows, to compare by.
slashed :: proc(path: string) -> string {
	out, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	return out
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

// A GLB of boxes (metres, Y up, Z ahead), each of its low and high corners.
boxes_glb :: proc(boxes: [][2][3]f32) -> []byte {
	positions := make([dynamic][3]f32)
	indices := make([dynamic]u16)
	for b in boxes {
		first := u16(len(positions))
		for i in 0 ..< 8 {
			append(&positions, [3]f32{b[i >> 2 & 1].x, b[i >> 1 & 1].y, b[i & 1].z})
		}
		for f in ([6][4]u16{{0, 1, 3, 2}, {4, 6, 7, 5}, {0, 4, 5, 1}, {2, 3, 7, 6}, {0, 2, 6, 4}, {1, 5, 7, 3}}) {
			append(&indices, first + f[0], first + f[1], first + f[2], first + f[0], first + f[2], first + f[3])
		}
	}
	return mesh_glb(positions[:], indices[:])
}

mesh_glb :: proc(positions: [][3]f32, indices: []u16) -> []byte {
	low, high := positions[0], positions[0]
	for p in positions {
		for k in 0 ..< 3 {
			low[k], high[k] = min(low[k], p[k]), max(high[k], p[k])
		}
	}
	data := make([dynamic]byte)
	append(&data, ..mem.slice_to_bytes(positions))
	append(&data, ..mem.slice_to_bytes(indices))
	for len(data) % 4 != 0 {
		append(&data, 0)
	}
	doc := fmt.aprintf(
		`{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0]}}],"nodes":[{{"mesh":0,"name":"body"}}],"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}},"indices":1}}]}}],"buffers":[{{"byteLength":%d}}],"bufferViews":[{{"buffer":0,"byteLength":%d}},{{"buffer":0,"byteOffset":%d,"byteLength":%d}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":%d,"type":"VEC3","min":[%f,%f,%f],"max":[%f,%f,%f]}},{{"bufferView":1,"componentType":5123,"count":%d,"type":"SCALAR"}}]}}`,
		len(data), len(positions) * 12, len(positions) * 12, len(indices) * 2, len(positions), low.x, low.y, low.z, high.x, high.y, high.z, len(indices),
	)
	return gltf.write_glb(transmute([]byte)doc, data[:], context.allocator)
}

// A contract was written; backup is the copy of the one before it.
contract_kept :: proc(t: ^testing.T, backup, error: string, loc := #caller_location) -> string {
	testing.expect_value(t, error, "", loc = loc)
	return backup
}
