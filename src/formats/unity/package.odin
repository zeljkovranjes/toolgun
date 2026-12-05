package unity

import "core:compress/deflate"
import "core:strconv"
import "core:strings"

// A .unitypackage: a gzipped tar with a folder per asset, named by its guid,
// holding `asset` (the file), `asset.meta`, `pathname` (where it goes under
// the project, Assets/...) and optionally `preview.png` (Unity's own
// thumbnail). Folders have only a .meta and a pathname.
Package_Entry :: struct {
	guid:    string,
	path:    string,
	asset:   []byte,
	meta:    []byte,
	preview: []byte,
}

// Unpacks a .unitypackage (data is the gzip stream, parts already joined).
// Entries keep pointing into the unpacked tar, which comes from allocator.
read_package :: proc(data: []byte, allocator := context.allocator) -> (entries: []Package_Entry, error: string) {
	context.allocator = allocator
	tar := make([dynamic]u8, 0, len(data) * 2)
	if err := deflate.decompress_gzip_from_bytes(&tar, data, allocator = allocator); err != nil {
		return nil, "not a .unitypackage (its gzip stream cannot be read)"
	}
	return read_package_tar(tar[:])
}

read_package_tar :: proc(tar: []byte, allocator := context.allocator) -> (entries: []Package_Entry, error: string) {
	context.allocator = allocator
	by_guid := make(map[string]int, 256, context.temp_allocator)
	out := make([dynamic]Package_Entry, 0, 256)
	at := 0
	long_name := ""
	ended := false
	for at + 512 <= len(tar) {
		header := tar[at:at + 512]
		if header[0] == 0 {
			ended = true
			break
		}
		name := c_string(header[0:100])
		size := octal(header[124:136])
		flag := header[156]
		if string(header[257:262]) == "ustar" {
			if prefix := c_string(header[345:500]); prefix != "" {
				name = strings.concatenate({prefix, "/", name})
			}
		}
		body_at := at + 512
		if size < 0 || body_at + size > len(tar) {
			return out[:], "the package's tar is cut short"
		}
		body := tar[body_at:body_at + size]
		at = body_at + (size + 511) / 512 * 512
		switch flag {
		case 'L':
			long_name = c_string(body)
			continue
		case 'x', 'g':
			if p := pax_path(body); p != "" {
				long_name = p
			}
			continue
		case '0', 0:
		case:
			long_name = ""
			continue
		}
		if long_name != "" {
			name, long_name = long_name, ""
		}
		name = strings.trim_prefix(name, "./")
		slash := strings.index_byte(name, '/')
		if slash <= 0 {
			continue
		}
		guid, part := name[:slash], name[slash + 1:]
		index, found := by_guid[guid]
		if !found {
			index = len(out)
			by_guid[guid] = index
			append(&out, Package_Entry{guid = guid})
		}
		e := &out[index]
		switch part {
		case "asset":
			e.asset = body
		case "asset.meta":
			e.meta = body
		case "pathname":
			// The first line; old packages add a second with "00".
			line := string(body)
			if nl := strings.index_any(line, "\r\n"); nl >= 0 {
				line = line[:nl]
			}
			e.path = strings.trim_space(line)
		case "preview.png":
			e.preview = body
		}
	}
	// Without the end-of-archive block, the last entry must fill its
	// padded blocks and nothing may trail it.
	if !ended && at != len(tar) {
		return out[:], "the package's tar is cut short"
	}
	return out[:], ""
}

@(private = "file")
c_string :: proc(b: []byte) -> string {
	n := 0
	for n < len(b) && b[n] != 0 {
		n += 1
	}
	return string(b[:n])
}

@(private = "file")
octal :: proc(b: []byte) -> int {
	// Base-256 for sizes over 8 GB.
	if len(b) > 0 && b[0] & 0x80 != 0 {
		v := 0
		for c in b[1:] {
			v = v << 8 | int(c)
		}
		return v
	}
	s := strings.trim(c_string(b), " ")
	v, _ := strconv.parse_int(s, 8)
	return v
}

// "NN path=...\n" records.
@(private = "file")
pax_path :: proc(body: []byte) -> string {
	rest := string(body)
	for line in strings.split_lines_iterator(&rest) {
		space := strings.index_byte(line, ' ')
		if space < 0 {
			continue
		}
		record := line[space + 1:]
		if strings.has_prefix(record, "path=") {
			return record[5:]
		}
	}
	return ""
}
