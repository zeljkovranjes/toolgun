// Steam's binary KeyValues formats: appcache/appinfo.vdf (v27, v28, v29) and
// the hex-encoded binary VDF values in userdata/*/config/localconfig.vdf under
// UserAppConfig.
package keyvalues

import "core:encoding/endian"
import "core:fmt"
import "core:strings"

APPINFO_MAGIC_V27 :: u32(0x07564427)
APPINFO_MAGIC_V28 :: u32(0x07564428)
APPINFO_MAGIC_V29 :: u32(0x07564429)

// Binary VDF type tags.
BVDF_MAP :: byte(0x00)
BVDF_STRING :: byte(0x01)
BVDF_INT32 :: byte(0x02)
BVDF_FLOAT32 :: byte(0x03)
BVDF_POINTER :: byte(0x04)
BVDF_WSTRING :: byte(0x05)
BVDF_COLOR :: byte(0x06)
BVDF_UINT64 :: byte(0x07)
BVDF_END :: byte(0x08)
BVDF_INT64 :: byte(0x0A)
BVDF_END_ALT :: byte(0x0B)

// Reads one app's KeyValues tree from Steam's binary appcache/appinfo.vdf.
// Supports v27, v28 (inline keys) and v29 (trailing string table).
// Non-matching apps are skipped in O(1) without parsing.
parse_appinfo_app :: proc(data: []byte, target_app_id: u32, allocator := context.allocator) -> (root: Node, ok: bool) {
	if len(data) < 8 {
		return {}, false
	}
	magic, _ := endian.get_u32(data[0:4], .Little)
	use_table := false
	pos := 8
	string_table: []string

	switch magic {
	case APPINFO_MAGIC_V29:
		if len(data) < 16 {
			return {}, false
		}
		table_offset_i64, _ := endian.get_i64(data[8:16], .Little)
		if table_offset_i64 < 16 || table_offset_i64 >= i64(len(data)) {
			return {}, false
		}
		table_offset := int(table_offset_i64)
		table, table_ok := read_string_table(data[table_offset:], context.temp_allocator)
		if !table_ok {
			return {}, false
		}
		string_table = table
		use_table = true
		pos = 16
	case APPINFO_MAGIC_V28, APPINFO_MAGIC_V27:
		pos = 8
	case:
		return {}, false
	}

	context.allocator = allocator
	for pos + 4 <= len(data) {
		app_id, _ := endian.get_u32(data[pos:pos + 4], .Little)
		pos += 4
		if app_id == 0 {
			break
		}
		if pos + 4 > len(data) {
			return {}, false
		}
		entry_size, _ := endian.get_u32(data[pos:pos + 4], .Little)
		pos += 4
		end := pos + int(entry_size)
		if end > len(data) || end < pos {
			return {}, false
		}
		if app_id != target_app_id {
			pos = end
			continue
		}
		entry := data[pos:end]
		header_size := appinfo_entry_header_size(magic, entry)
		if header_size < 0 || header_size >= len(entry) {
			return {}, false
		}
		br := Binary_Reader {
			data      = entry[header_size:],
			table     = string_table,
			use_table = use_table,
		}
		if !read_binary_map(&br, &root) {
			return {}, false
		}
		return root, true
	}
	return {}, false
}

// Header bytes before the binary VDF payload inside an appinfo.vdf entry:
// v27: info_state(4) + last_updated(4) + pics_token(8) + sha1(20) + change_number(4) = 40.
// v28/v29: adds binary_sha1(20) = 60. For v28 also accept 40-byte entries.
@(private = "file")
appinfo_entry_header_size :: proc(magic: u32, entry: []byte) -> int {
	switch magic {
	case APPINFO_MAGIC_V29:
		return len(entry) > 60 ? 60 : -1
	case APPINFO_MAGIC_V28:
		if len(entry) > 60 && entry[60] == BVDF_MAP {
			return 60
		}
		if len(entry) > 40 && entry[40] == BVDF_MAP {
			return 40
		}
		return len(entry) > 60 ? 60 : -1
	case APPINFO_MAGIC_V27:
		return len(entry) > 40 ? 40 : -1
	}
	return -1
}

@(private = "file")
read_string_table :: proc(section: []byte, allocator := context.allocator) -> (table: []string, ok: bool) {
	if len(section) < 4 {
		return nil, false
	}
	count, _ := endian.get_u32(section[0:4], .Little)
	if count > 10_000_000 {
		return nil, false
	}
	out := make([]string, int(count), allocator)
	pos := 4
	for i in 0 ..< int(count) {
		end := pos
		for end < len(section) && section[end] != 0 {
			end += 1
		}
		if end >= len(section) {
			return nil, false
		}
		out[i] = string(section[pos:end])
		pos = end + 1
	}
	return out, true
}

@(private = "file")
Binary_Reader :: struct {
	data:      []byte,
	pos:       int,
	table:     []string,
	use_table: bool,
}

@(private = "file")
read_binary_key :: proc(r: ^Binary_Reader) -> (key: string, ok: bool) {
	if r.use_table {
		if r.pos + 4 > len(r.data) {
			return "", false
		}
		idx, _ := endian.get_u32(r.data[r.pos:r.pos + 4], .Little)
		r.pos += 4
		if int(idx) >= len(r.table) {
			return "", false
		}
		return strings.clone(r.table[idx]), true
	}
	return read_cstring(r)
}

@(private = "file")
read_cstring :: proc(r: ^Binary_Reader) -> (s: string, ok: bool) {
	start := r.pos
	for r.pos < len(r.data) && r.data[r.pos] != 0 {
		r.pos += 1
	}
	if r.pos >= len(r.data) {
		return "", false
	}
	s = strings.clone(string(r.data[start:r.pos]))
	r.pos += 1
	return s, true
}

@(private = "file")
read_binary_map :: proc(r: ^Binary_Reader, node: ^Node) -> bool {
	for r.pos < len(r.data) {
		tag := r.data[r.pos]
		r.pos += 1
		if tag == BVDF_END || tag == BVDF_END_ALT {
			return true
		}
		key := read_binary_key(r) or_return
		child := Node{key = key}
		switch tag {
		case BVDF_MAP:
			read_binary_map(r, &child) or_return
		case BVDF_STRING:
			child.value = read_cstring(r) or_return
		case BVDF_INT32:
			if r.pos + 4 > len(r.data) {
				return false
			}
			v, _ := endian.get_u32(r.data[r.pos:r.pos + 4], .Little)
			r.pos += 4
			child.value = fmt.aprintf("%d", v)
		case BVDF_FLOAT32, BVDF_POINTER, BVDF_COLOR:
			if r.pos + 4 > len(r.data) {
				return false
			}
			r.pos += 4
		case BVDF_WSTRING:
			found := false
			for r.pos + 2 <= len(r.data) {
				ch, _ := endian.get_u16(r.data[r.pos:r.pos + 2], .Little)
				r.pos += 2
				if ch == 0 {
					found = true
					break
				}
			}
			if !found {
				return false
			}
		case BVDF_UINT64:
			if r.pos + 8 > len(r.data) {
				return false
			}
			v, _ := endian.get_u64(r.data[r.pos:r.pos + 8], .Little)
			r.pos += 8
			child.value = fmt.aprintf("%d", v)
		case BVDF_INT64:
			if r.pos + 8 > len(r.data) {
				return false
			}
			v, _ := endian.get_i64(r.data[r.pos:r.pos + 8], .Little)
			r.pos += 8
			child.value = fmt.aprintf("%d", v)
		case:
			return false
		}
		append(&node.children, child)
	}
	return true
}

// Lossless entry for inline binary VDF (such as localconfig.vdf's UserAppConfig).
@(private = "file")
Binary_Entry :: struct {
	tag:      byte,
	key:      string,
	raw:      []byte,
	children: [dynamic]Binary_Entry,
}

// Patches a hex-encoded inline binary VDF from localconfig.vdf's UserAppConfig
// so that UserConfig.BetaKey is set to beta_key while preserving all other
// entries (such as language). When existing_hex is empty, a fresh UserConfig
// block is created.
patch_user_app_config_hex :: proc(existing_hex: string, beta_key: string, allocator := context.allocator) -> (patched_hex: string, ok: bool) {
	entries: [dynamic]Binary_Entry
	entries.allocator = context.temp_allocator

	if strings.trim_space(existing_hex) != "" {
		raw := decode_hex(strings.trim_space(existing_hex), context.temp_allocator) or_return
		pos := 0
		if !read_raw_entries(raw, &pos, &entries) {
			return "", false
		}
	}

	// Find UserConfig section; if only "internal" exists (apps that never had a
	// BetaKey override yet), promote it to UserConfig keeping its fields.
	section_idx := -1
	internal_idx := -1
	for entry, i in entries {
		if entry.tag != BVDF_MAP {
			continue
		}
		if strings.equal_fold(entry.key, "UserConfig") {
			section_idx = i
			break
		}
		if strings.equal_fold(entry.key, "internal") && internal_idx < 0 {
			internal_idx = i
		}
	}

	if section_idx < 0 {
		if internal_idx >= 0 {
			entries[internal_idx].key = "UserConfig"
			section_idx = internal_idx
		} else {
			section := Binary_Entry {
				tag = BVDF_MAP,
				key = "UserConfig",
			}
			section.children.allocator = context.temp_allocator
			append(&entries, section)
			section_idx = len(entries) - 1
		}
	}

	sec := &entries[section_idx]
	found_beta := false
	for &child in sec.children {
		if strings.equal_fold(child.key, "BetaKey") {
			child.tag = BVDF_STRING
			child.raw = transmute([]byte)beta_key
			found_beta = true
			break
		}
	}
	if !found_beta {
		append(&sec.children, Binary_Entry{tag = BVDF_STRING, key = "BetaKey", raw = transmute([]byte)beta_key})
	}

	out := make([dynamic]byte, context.temp_allocator)
	write_raw_entries(&out, entries[:])
	return encode_hex(out[:], allocator), true
}

@(private = "file")
read_raw_entries :: proc(data: []byte, pos: ^int, out: ^[dynamic]Binary_Entry) -> bool {
	for pos^ < len(data) {
		tag := data[pos^]
		pos^ += 1
		if tag == BVDF_END || tag == BVDF_END_ALT {
			return true
		}
		key_start := pos^
		for pos^ < len(data) && data[pos^] != 0 {
			pos^ += 1
		}
		if pos^ >= len(data) {
			return false
		}
		key := string(data[key_start:pos^])
		pos^ += 1

		entry := Binary_Entry{tag = tag, key = key}
		entry.children.allocator = out.allocator
		switch tag {
		case BVDF_MAP:
			if !read_raw_entries(data, pos, &entry.children) {
				return false
			}
		case BVDF_STRING:
			val_start := pos^
			for pos^ < len(data) && data[pos^] != 0 {
				pos^ += 1
			}
			if pos^ >= len(data) {
				return false
			}
			entry.raw = data[val_start:pos^]
			pos^ += 1
		case BVDF_INT32, BVDF_FLOAT32, BVDF_POINTER, BVDF_COLOR:
			if pos^ + 4 > len(data) {
				return false
			}
			entry.raw = data[pos^:pos^ + 4]
			pos^ += 4
		case BVDF_UINT64, BVDF_INT64:
			if pos^ + 8 > len(data) {
				return false
			}
			entry.raw = data[pos^:pos^ + 8]
			pos^ += 8
		case BVDF_WSTRING:
			val_start := pos^
			found := false
			for pos^ + 2 <= len(data) {
				ch, _ := endian.get_u16(data[pos^:pos^ + 2], .Little)
				pos^ += 2
				if ch == 0 {
					found = true
					break
				}
			}
			if !found {
				return false
			}
			entry.raw = data[val_start:pos^]
		case:
			return false
		}
		append(out, entry)
	}
	return true
}

@(private = "file")
write_raw_entries :: proc(out: ^[dynamic]byte, entries: []Binary_Entry) {
	for entry in entries {
		append(out, entry.tag)
		append(out, ..transmute([]byte)entry.key)
		append(out, 0)
		switch entry.tag {
		case BVDF_MAP:
			write_raw_entries(out, entry.children[:])
		case BVDF_STRING:
			append(out, ..entry.raw)
			append(out, 0)
		case:
			append(out, ..entry.raw)
		}
	}
	append(out, BVDF_END)
}

decode_hex :: proc(hex: string, allocator := context.allocator) -> (bytes: []byte, ok: bool) {
	if len(hex) % 2 != 0 {
		return nil, false
	}
	out := make([]byte, len(hex) / 2, allocator)
	for i := 0; i < len(hex); i += 2 {
		hi, hi_ok := hex_nibble(hex[i])
		lo, lo_ok := hex_nibble(hex[i + 1])
		if !hi_ok || !lo_ok {
			return nil, false
		}
		out[i / 2] = (hi << 4) | lo
	}
	return out, true
}

encode_hex :: proc(bytes: []byte, allocator := context.allocator) -> string {
	hex := "0123456789abcdef"
	out := make([]byte, len(bytes) * 2, allocator)
	for b, i in bytes {
		out[i * 2] = hex[b >> 4]
		out[i * 2 + 1] = hex[b & 0x0F]
	}
	return string(out)
}

@(private = "file")
hex_nibble :: proc(c: byte) -> (n: byte, ok: bool) {
	switch c {
	case '0' ..= '9':
		return c - '0', true
	case 'a' ..= 'f':
		return c - 'a' + 10, true
	case 'A' ..= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}
