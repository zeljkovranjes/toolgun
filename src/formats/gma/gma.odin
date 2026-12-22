// Garry's Mod Addon (GMAD) v1-v3 reader and v3 geometry-overlay writer.
package gma

import "base:intrinsics"
import "core:hash"
import "core:strings"

@(private)
MAGIC :: "GMAD"
@(private)
FORMAT_VERSION :: byte(3)
@(private)
HEADER_FIXED_BYTES :: 21 // 4 magic + 1 version + 8 steamid + 8 timestamp
@(private)
MAX_PATH_LEN :: 512
@(private)
MAX_META_LEN :: 64 * 1024
@(private)
MAX_REQUIRED_CONTENT :: 1024
@(private)
MAX_FILES :: 65536

@(private)
ADDON_NAME :: "toolgun"
@(private)
ADDON_DESC :: "{\"description\":\"toolgun geometry overlay\",\"type\":\"model\",\"tags\":[]}"
@(private)
ADDON_AUTHOR :: "toolgun"
@(private)
ADDON_VERSION :: i32(1)

Entry :: struct {
	path: string,
	data: []byte,
}

@(private)
Index_Record :: struct {
	path: string,
	size: int,
	crc:  u32,
}

// Reads an uncompressed GMAD archive, returning Entry slices that reference data directly.
read :: proc(data: []byte) -> (entries: []Entry, error: string) {
	if len(data) < HEADER_FIXED_BYTES + 12 || string(data[:4]) != MAGIC {
		return nil, "gma: invalid header"
	}
	version := data[4]
	if version < 1 || version > 3 {
		return nil, "gma: unsupported version"
	}

	pos := HEADER_FIXED_BYTES
	if version > 1 {
		count := 0
		for {
			s, ok := read_cstr(data, &pos, MAX_META_LEN)
			if !ok {
				return nil, "gma: truncated header"
			}
			if len(s) == 0 {
				break
			}
			count += 1
			if count > MAX_REQUIRED_CONTENT {
				return nil, "gma: too many required-content entries"
			}
		}
	}

	for _ in 0 ..< 3 {
		if _, ok := read_cstr(data, &pos, MAX_META_LEN); !ok {
			return nil, "gma: truncated header"
		}
	}
	if pos + 4 > len(data) {
		return nil, "gma: truncated header"
	}
	pos += 4 // addon version

	records := make([dynamic]Index_Record, context.temp_allocator)
	seen := make(map[string]struct{}, 64, context.temp_allocator)
	total_payload: i64

	for {
		if pos + 4 > len(data) {
			return nil, "gma: truncated file index"
		}
		file_number := u32_at(data, pos)
		pos += 4
		if file_number == 0 {
			break
		}

		if len(records) >= MAX_FILES {
			return nil, "gma: too many entries"
		}
		path, ok := read_cstr(data, &pos, MAX_PATH_LEN)
		if !ok {
			return nil, "gma: invalid or overlong entry path"
		}
		has_upper, valid := validate_path(path)
		if !valid {
			return nil, "gma: unsafe entry path"
		}
		key := has_upper ? ascii_lower(path, context.temp_allocator) : path
		if key in seen {
			return nil, "gma: duplicate entry path"
		}
		seen[key] = {}

		if pos + 12 > len(data) {
			return nil, "gma: truncated file index"
		}
		size := i64_at(data, pos)
		crc := u32_at(data, pos + 8)
		pos += 12

		if size < 0 || size > i64(len(data)) - total_payload {
			return nil, "gma: invalid entry size"
		}
		total_payload += size
		append(&records, Index_Record{path = path, size = int(size), crc = crc})
	}

	data_offset := pos
	if i64(data_offset) + total_payload + 4 != i64(len(data)) {
		return nil, "gma: archive length mismatch"
	}

	archive_crc := u32_at(data, len(data) - 4)
	if archive_crc != 0 && hash.crc32(data[:len(data) - 4]) != archive_crc {
		return nil, "gma: archive CRC mismatch"
	}

	if len(records) == 0 {
		return nil, ""
	}

	entries = make([]Entry, len(records))
	defer if error != "" {
		delete(entries)
		entries = nil
	}

	cursor := data_offset
	for rec, i in records {
		slice := data[cursor : cursor + rec.size]
		if hash.crc32(slice) != rec.crc {
			return nil, "gma: entry CRC mismatch"
		}
		entries[i] = Entry{path = rec.path, data = slice}
		cursor += rec.size
	}
	return entries, ""
}

// Writes an uncompressed GMAD v3 archive containing only models/**/*.dx90.vtx entries.
write :: proc(entries: []Entry) -> (data: []byte, error: string) {
	if len(entries) > MAX_FILES {
		return nil, "gma: too many entries"
	}

	seen := make(map[string]struct{}, max(len(entries), 8), context.temp_allocator)
	header_bytes := HEADER_FIXED_BYTES + 1 + (len(ADDON_NAME) + 1) + (len(ADDON_DESC) + 1) + (len(ADDON_AUTHOR) + 1) + 4
	index_bytes := 4 // 0 file_number terminator
	payload_bytes := 0

	for entry in entries {
		has_upper, valid := validate_path(entry.path)
		if !valid {
			return nil, "gma: unsafe entry path"
		}
		key := has_upper ? ascii_lower(entry.path, context.temp_allocator) : entry.path
		if !is_geometry_overlay_path(key) {
			return nil, "gma: path must match models/**/*.dx90.vtx"
		}
		if key in seen {
			return nil, "gma: duplicate entry path"
		}
		seen[key] = {}

		entry_index_bytes := 4 + len(entry.path) + 1 + 8 + 4
		if index_bytes > max(int) - entry_index_bytes {
			return nil, "gma: archive too large"
		}
		index_bytes += entry_index_bytes
		if payload_bytes > max(int) - len(entry.data) {
			return nil, "gma: archive too large"
		}
		payload_bytes += len(entry.data)
	}

	if header_bytes > max(int) - index_bytes - 4 ||
	   payload_bytes > max(int) - (header_bytes + index_bytes + 4) {
		return nil, "gma: archive too large"
	}
	total_bytes := header_bytes + index_bytes + payload_bytes + 4

	out := make([]byte, total_bytes)
	pos := 0

	copy(out[pos:], MAGIC)
	pos += 4
	out[pos] = FORMAT_VERSION
	pos += 1
	put_u64(out, pos, 0) // steamid (unused)
	pos += 8
	put_u64(out, pos, 0) // timestamp (fixed local metadata)
	pos += 8
	out[pos] = 0 // empty required content list
	pos += 1

	pos = write_cstr(out, pos, ADDON_NAME)
	pos = write_cstr(out, pos, ADDON_DESC)
	pos = write_cstr(out, pos, ADDON_AUTHOR)
	put_i32(out, pos, ADDON_VERSION)
	pos += 4

	for entry, i in entries {
		put_u32(out, pos, u32(i + 1))
		pos += 4
		pos = write_cstr(out, pos, entry.path)
		put_i64(out, pos, i64(len(entry.data)))
		pos += 8
		put_u32(out, pos, hash.crc32(entry.data))
		pos += 4
	}
	put_u32(out, pos, 0)
	pos += 4

	for entry in entries {
		if len(entry.data) > 0 {
			copy(out[pos:], entry.data)
			pos += len(entry.data)
		}
	}

	put_u32(out, pos, hash.crc32(out[:pos]))
	return out, ""
}

@(private)
read_cstr :: proc(data: []byte, pos: ^int, max_len: int) -> (s: string, ok: bool) {
	if pos^ >= len(data) {
		return "", false
	}
	rem := data[pos^:]
	limit := min(len(rem), max_len + 1)
	end := strings.index_byte(string(rem[:limit]), 0)
	if end < 0 {
		return "", false
	}
	s = string(rem[:end])
	pos^ += end + 1
	return s, true
}

@(private)
write_cstr :: proc(dst: []byte, pos: int, s: string) -> int {
	copy(dst[pos:], s)
	dst[pos + len(s)] = 0
	return pos + len(s) + 1
}

@(private)
validate_path :: proc(path: string) -> (has_upper: bool, ok: bool) {
	if len(path) == 0 || len(path) > MAX_PATH_LEN {
		return false, false
	}
	seg_start := 0
	for i := 0; i < len(path); i += 1 {
		c := path[i]
		if c < 0x20 || c == 0x7f || c == '\\' || c == ':' {
			return false, false
		}
		if c >= 'A' && c <= 'Z' {
			has_upper = true
		}
		if c == '/' {
			seg := path[seg_start:i]
			if len(seg) == 0 || seg == "." || seg == ".." {
				return false, false
			}
			seg_start = i + 1
		}
	}
	last := path[seg_start:]
	if len(last) == 0 || last == "." || last == ".." {
		return false, false
	}
	return has_upper, true
}

@(private)
ascii_lower :: proc(s: string, allocator := context.temp_allocator) -> string {
	buf := make([]byte, len(s), allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		buf[i] = c
	}
	return string(buf)
}

@(private)
is_geometry_overlay_path :: proc(lower_path: string) -> bool {
	PREFIX :: "models/"
	SUFFIX :: ".dx90.vtx"
	if !strings.has_prefix(lower_path, PREFIX) || !strings.has_suffix(lower_path, SUFFIX) {
		return false
	}
	slash := strings.last_index_byte(lower_path, '/')
	return len(lower_path) - (slash + 1) > len(SUFFIX)
}

@(private)
u32_at :: #force_inline proc(data: []byte, at: int) -> u32 {
	return u32(intrinsics.unaligned_load((^u32le)(&data[at])))
}

@(private)
i64_at :: #force_inline proc(data: []byte, at: int) -> i64 {
	return i64(intrinsics.unaligned_load((^i64le)(&data[at])))
}

@(private)
put_u32 :: #force_inline proc(dst: []byte, at: int, v: u32) {
	intrinsics.unaligned_store((^u32le)(&dst[at]), u32le(v))
}

@(private)
put_i32 :: #force_inline proc(dst: []byte, at: int, v: i32) {
	intrinsics.unaligned_store((^i32le)(&dst[at]), i32le(v))
}

@(private)
put_i64 :: #force_inline proc(dst: []byte, at: int, v: i64) {
	intrinsics.unaligned_store((^i64le)(&dst[at]), i64le(v))
}

@(private)
put_u64 :: #force_inline proc(dst: []byte, at: int, v: u64) {
	intrinsics.unaligned_store((^u64le)(&dst[at]), u64le(v))
}
