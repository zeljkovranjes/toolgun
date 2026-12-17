// .NET assemblies (ECMA-335): the PE file around the CLI metadata, the
// metadata's streams, its user strings (#US) and the IL of a method, read
// without loading the assembly. Enough to take the constants a compiled
// s&box engine carries (its API version, its upload storage address).
package dotnet

import "core:strings"
import "core:unicode/utf16"

Section :: struct {
	virtual_address: u32,
	virtual_size:    u32,
	raw_offset:      u32,
	raw_size:        u32,
}

Assembly :: struct {
	data:        []byte,
	sections:    []Section,
	// The metadata's streams, as slices of data; nil when absent.
	tables:      []byte,
	strings:     []byte,
	user:        []byte,
	blob:        []byte,
	guid:        []byte,
}

// Reads the PE headers and the metadata root. data must outlive the result.
read :: proc(data: []byte, allocator := context.allocator) -> (a: Assembly, error: string) {
	context.allocator = allocator
	a.data = data
	if len(data) < 0x40 || data[0] != 'M' || data[1] != 'Z' {
		return a, "not a PE file"
	}
	pe := int(le32(data, 0x3C))
	if pe < 0 || pe + 24 > len(data) || string(data[pe:][:4]) != "PE\x00\x00" {
		return a, "not a PE file"
	}
	coff := pe + 4
	section_count := int(le16(data, coff + 2))
	optional_size := int(le16(data, coff + 16))
	optional := coff + 20
	if optional + optional_size > len(data) || optional_size < 2 {
		return a, "the PE optional header is damaged"
	}
	directories: int
	switch le16(data, optional) {
	case 0x10b:
		directories = optional + 96
	case 0x20b:
		directories = optional + 112
	case:
		return a, "unknown PE optional header"
	}
	// The CLI header is data directory 14.
	cli_entry := directories + 14 * 8
	if cli_entry + 8 > optional + optional_size {
		return a, "not a .NET assembly: no CLI header"
	}
	sections := make([dynamic]Section, 0, section_count)
	at := optional + optional_size
	for _ in 0 ..< section_count {
		if at + 40 > len(data) {
			return a, "the PE section table is damaged"
		}
		append(&sections, Section{virtual_size = le32(data, at + 8), virtual_address = le32(data, at + 12), raw_size = le32(data, at + 16), raw_offset = le32(data, at + 20)})
		at += 40
	}
	a.sections = sections[:]
	cli, cli_ok := offset_of(a, le32(data, cli_entry))
	if !cli_ok || le32(data, cli_entry) == 0 || cli + 16 > len(data) {
		return a, "not a .NET assembly: no CLI header"
	}
	root, root_ok := offset_of(a, le32(data, cli + 8))
	root_size := int(le32(data, cli + 12))
	if !root_ok || root + root_size > len(data) || root + 16 > len(data) || le32(data, root) != 0x424A5342 {
		return a, "the .NET metadata is damaged"
	}
	version_length := int(le32(data, root + 12))
	at = root + 16 + version_length
	if at + 4 > len(data) {
		return a, "the .NET metadata is damaged"
	}
	stream_count := int(le16(data, at + 2))
	at += 4
	for _ in 0 ..< stream_count {
		if at + 8 > len(data) {
			return a, "the .NET metadata streams are damaged"
		}
		offset, size := int(le32(data, at)), int(le32(data, at + 4))
		name_start := at + 8
		name_end := name_start
		for name_end < len(data) && data[name_end] != 0 {
			name_end += 1
		}
		name := string(data[name_start:name_end])
		// The name with its terminator, padded to four bytes.
		at = name_start + (name_end - name_start + 4) &~ 3
		if root + offset + size > len(data) {
			return a, "a .NET metadata stream lies outside the file"
		}
		stream := data[root + offset:][:size]
		switch name {
		case "#~", "#-":
			a.tables = stream
		case "#Strings":
			a.strings = stream
		case "#US":
			a.user = stream
		case "#Blob":
			a.blob = stream
		case "#GUID":
			a.guid = stream
		}
	}
	if a.tables == nil || a.strings == nil {
		return a, "the .NET metadata has no tables"
	}
	return a, ""
}

// The file offset of a relative virtual address.
offset_of :: proc(a: Assembly, rva: u32) -> (offset: int, ok: bool) {
	for s in a.sections {
		if rva >= s.virtual_address && rva < s.virtual_address + max(s.virtual_size, s.raw_size) {
			return int(s.raw_offset + (rva - s.virtual_address)), true
		}
	}
	return 0, false
}

// Every string literal the code uses (the #US heap), in heap order.
user_strings :: proc(a: Assembly, allocator := context.allocator) -> []string {
	list := make([dynamic]string, allocator)
	heap := a.user
	at := 1
	for at < len(heap) {
		length, size := compressed(heap, at)
		if size == 0 {
			break
		}
		at += size
		if length == 0 {
			continue
		}
		if at + length > len(heap) {
			break
		}
		// UTF-16 code units, then a flag byte.
		units := make([]u16, (length - 1) / 2, context.temp_allocator)
		for &u, i in units {
			u = u16(heap[at + 2 * i]) | u16(heap[at + 2 * i + 1]) << 8
		}
		buffer := make([]byte, len(units) * 3, context.temp_allocator)
		n := utf16.decode_to_utf8(buffer, units)
		append(&list, strings.clone(string(buffer[:n]), allocator))
		at += length
	}
	return list[:]
}

// The constant a method returns when its body is one ldc.i4 and a ret, as a
// property such as `static int Api => 36` compiles: the method name_space.
// type_name::method_name. ok is false when there is no such method or its
// body is anything else.
constant_getter :: proc(a: Assembly, name_space, type_name, method_name: string) -> (value: i64, ok: bool) {
	t := tables_of(a) or_return
	type_row := -1
	for row in 0 ..< t.rows[TYPE_DEF] {
		at := t.offsets[TYPE_DEF] + row * t.row_sizes[TYPE_DEF] + 4
		name := heap_string(a, index(t.tables, at, t.string_size))
		space := heap_string(a, index(t.tables, at + t.string_size, t.string_size))
		if name == type_name && space == name_space {
			type_row = row
			break
		}
	}
	if type_row < 0 {
		return 0, false
	}
	// The type's methods run from its MethodList to the next type's.
	method_list_at :: proc(t: Tables, row: int) -> int {
		at := t.offsets[TYPE_DEF] + row * t.row_sizes[TYPE_DEF] + 4 + 2 * t.string_size + t.type_def_or_ref_size + t.field_size
		return index(t.tables, at, t.method_size)
	}
	first := method_list_at(t, type_row) - 1
	last := t.rows[METHOD_DEF]
	if type_row + 1 < t.rows[TYPE_DEF] {
		last = method_list_at(t, type_row + 1) - 1
	}
	for row in max(first, 0) ..< min(last, t.rows[METHOD_DEF]) {
		at := t.offsets[METHOD_DEF] + row * t.row_sizes[METHOD_DEF]
		if heap_string(a, index(t.tables, at + 8, t.string_size)) != method_name {
			continue
		}
		return il_constant(a, le32(t.tables, at))
	}
	return 0, false
}

// ---- metadata tables ----------------------------------------------------------------------

@(private)
TYPE_DEF :: 2
@(private)
METHOD_DEF :: 6

@(private)
Tables :: struct {
	tables:               []byte,
	rows:                 [64]int,
	offsets:              [64]int,
	row_sizes:            [64]int,
	string_size:          int,
	guid_size:            int,
	blob_size:            int,
	type_def_or_ref_size: int,
	field_size:           int,
	method_size:          int,
}

// Where the tables up to MethodDef start and how wide their rows are.
@(private)
tables_of :: proc(a: Assembly) -> (t: Tables, ok: bool) {
	b := a.tables
	if len(b) < 24 {
		return t, false
	}
	t.tables = b
	heap_sizes := b[6]
	valid := le64(b, 8)
	at := 24
	for i in 0 ..< 64 {
		if valid & (1 << u64(i)) != 0 {
			if at + 4 > len(b) {
				return t, false
			}
			t.rows[i] = int(le32(b, at))
			at += 4
		}
	}
	if heap_sizes & 0x40 != 0 {
		at += 4
	}
	t.string_size = heap_sizes & 0x01 != 0 ? 4 : 2
	t.guid_size = heap_sizes & 0x02 != 0 ? 4 : 2
	t.blob_size = heap_sizes & 0x04 != 0 ? 4 : 2
	simple :: proc(t: ^Tables, table: int) -> int {return t.rows[table] < 0x10000 ? 2 : 4}
	coded :: proc(t: ^Tables, bits: uint, tables: ..int) -> int {
		most := 0
		for table in tables {
			most = max(most, t.rows[table])
		}
		return most < 1 << (16 - bits) ? 2 : 4
	}
	resolution_scope := coded(&t, 2, 0x00, 0x1A, 0x23, 0x01)
	t.type_def_or_ref_size = coded(&t, 2, 0x02, 0x01, 0x1B)
	t.field_size = simple(&t, 0x04)
	t.method_size = simple(&t, 0x06)
	param_size := simple(&t, 0x08)
	t.row_sizes[0] = 2 + t.string_size + 3 * t.guid_size
	t.row_sizes[1] = resolution_scope + 2 * t.string_size
	t.row_sizes[2] = 4 + 2 * t.string_size + t.type_def_or_ref_size + t.field_size + t.method_size
	t.row_sizes[3] = t.field_size
	t.row_sizes[4] = 2 + t.string_size + t.blob_size
	t.row_sizes[5] = t.method_size
	t.row_sizes[6] = 4 + 2 + 2 + t.string_size + t.blob_size + param_size
	for i in 0 ..= METHOD_DEF {
		t.offsets[i] = at
		at += t.rows[i] * t.row_sizes[i]
	}
	return t, at <= len(b)
}

@(private)
index :: proc(b: []byte, at, size: int) -> int {
	return size == 2 ? int(le16(b, at)) : int(le32(b, at))
}

@(private)
heap_string :: proc(a: Assembly, at: int) -> string {
	if at >= len(a.strings) {
		return ""
	}
	end := at
	for end < len(a.strings) && a.strings[end] != 0 {
		end += 1
	}
	return string(a.strings[at:end])
}

// A method body's first instruction when it loads a 32-bit constant.
@(private)
il_constant :: proc(a: Assembly, rva: u32) -> (value: i64, ok: bool) {
	at := offset_of(a, rva) or_return
	b := a.data
	if rva == 0 || at >= len(b) {
		return 0, false
	}
	code: int
	switch b[at] & 3 {
	case 2:
		code = at + 1
	case 3:
		if at + 12 > len(b) {
			return 0, false
		}
		code = at + int(le16(b, at) >> 12) * 4
	case:
		return 0, false
	}
	if code >= len(b) {
		return 0, false
	}
	switch op := b[code]; op {
	case 0x15:
		return -1, true
	case 0x16 ..= 0x1E:
		return i64(op - 0x16), true
	case 0x1F:
		if code + 1 < len(b) {
			return i64(i8(b[code + 1])), true
		}
	case 0x20:
		if code + 4 < len(b) {
			return i64(i32(le32(b, code + 1))), true
		}
	}
	return 0, false
}

// An ECMA-335 compressed length and how many bytes it took (0 when damaged).
@(private)
compressed :: proc(b: []byte, at: int) -> (value: int, size: int) {
	first := b[at]
	switch {
	case first & 0x80 == 0:
		return int(first), 1
	case first & 0xC0 == 0x80:
		if at + 2 > len(b) {
			return 0, 0
		}
		return int(first & 0x3F) << 8 | int(b[at + 1]), 2
	case first & 0xE0 == 0xC0:
		if at + 4 > len(b) {
			return 0, 0
		}
		return int(first & 0x1F) << 24 | int(b[at + 1]) << 16 | int(b[at + 2]) << 8 | int(b[at + 3]), 4
	}
	return 0, 0
}

@(private)
le16 :: proc(b: []byte, at: int) -> u16 {
	if at < 0 || at + 2 > len(b) {
		return 0
	}
	return u16(b[at]) | u16(b[at + 1]) << 8
}

@(private)
le32 :: proc(b: []byte, at: int) -> u32 {
	if at < 0 || at + 4 > len(b) {
		return 0
	}
	return u32(b[at]) | u32(b[at + 1]) << 8 | u32(b[at + 2]) << 16 | u32(b[at + 3]) << 24
}

@(private)
le64 :: proc(b: []byte, at: int) -> u64 {
	return u64(le32(b, at)) | u64(le32(b, at + 4)) << 32
}
