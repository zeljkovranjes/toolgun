package godot

import "core:crypto/aes"
import "core:crypto/legacy/md5"
import "core:encoding/endian"
import "core:strings"

// Exported packs (.pck), standalone or inside an executable, versions 1
// (Godot 3), 2 (4.0 to 4.3), 3 and 4 (4.4 and later), as PackedSourcePCK
// reads them; directories and files encrypted with the export key are read
// when the key is given (AES-256-CFB, FileAccessEncrypted).

PCK_MAGIC :: 0x43504447

Pck_Entry :: struct {
	// The path inside the pack, without res:// ("player/player.tscn.remap").
	path:      string,
	offset:    i64,
	size:      i64,
	encrypted: bool,
}

Pck :: struct {
	version: int,
	major:   int,
	minor:   int,
	patch:   int,
	// Where the pack starts in the file (0, or inside an executable).
	start:   i64,
	entries: []Pck_Entry,
	// Files the pack marks as removed, delta patches and sparse bundles are
	// left out and counted.
	skipped: int,
}

// Reads part of the file: size bytes from offset (fewer at its end).
Read_At :: struct {
	data:      rawptr,
	procedure: proc(data: rawptr, offset: i64, size: int) -> ([]byte, bool),
}

@(private)
read_at :: proc(r: Read_At, offset: i64, size: int) -> []byte {
	b, ok := r.procedure(r.data, offset, size)
	return ok ? b : nil
}

// Where a pack's header is: at the start, behind an executable's trailer
// (the pack's size and the magic as its last 12 bytes), or anywhere in an
// executable's sections; -1 when there is none.
find_pck :: proc(r: Read_At, file_size: i64) -> i64 {
	plausible :: proc(head: []byte) -> bool {
		if len(head) < 12 || endian.unchecked_get_u32le(head) != PCK_MAGIC {
			return false
		}
		version := endian.unchecked_get_u32le(head[4:])
		major := endian.unchecked_get_u32le(head[8:])
		return version >= 1 && version <= 4 && major >= 3 && major <= 5
	}
	if plausible(read_at(r, 0, 16)) {
		return 0
	}
	if file_size >= 16 {
		tail := read_at(r, file_size - 12, 12)
		if len(tail) == 12 && endian.unchecked_get_u32le(tail[8:]) == PCK_MAGIC {
			size := i64(endian.unchecked_get_u64le(tail))
			start := file_size - 12 - size
			if start >= 0 && plausible(read_at(r, start, 16)) {
				return start
			}
		}
	}
	// Scanned in chunks: an executable's "pck" section.
	CHUNK :: 8 << 20
	for at: i64 = 0; at < file_size; at += CHUNK - 16 {
		chunk := read_at(r, at, CHUNK)
		if len(chunk) < 16 {
			break
		}
		for k := 0; k + 16 <= len(chunk); k += 1 {
			if chunk[k] == 'G' && chunk[k + 1] == 'D' && chunk[k + 2] == 'P' && chunk[k + 3] == 'C' && plausible(chunk[k:][:16]) {
				return at + i64(k)
			}
		}
	}
	return -1
}

// Reads a pack's directory. key is the 32-byte export key, nil for none.
read_pck :: proc(r: Read_At, file_size: i64, key: []byte = nil, allocator := context.allocator) -> (pck: Pck, error: string) {
	context.allocator = allocator
	start := find_pck(r, file_size)
	if start < 0 {
		return pck, "no Godot pack (.pck) in it"
	}
	pck.start = start
	head := read_at(r, start, 4 + 4 * 5 + 8 + 8 + 32 + 64)
	if len(head) < 24 {
		return pck, "the pack's header is cut short"
	}
	h := Reader {
		data = head,
		pos  = 4,
	}
	pck.version = int(u32_at(&h))
	pck.major = int(u32_at(&h))
	pck.minor = int(u32_at(&h))
	pck.patch = int(u32_at(&h))
	flags: u32
	file_base: i64
	dir_offset: i64
	switch pck.version {
	case 1:
		h.pos += 16 * 4
		dir_offset = start + i64(h.pos)
	case 2:
		flags = u32_at(&h)
		file_base = i64(u64_at(&h))
		if flags & 2 != 0 {
			file_base += start
		}
		h.pos += 16 * 4
		dir_offset = start + i64(h.pos)
	case 3, 4:
		flags = u32_at(&h)
		file_base = i64(u64_at(&h)) + start
		dir_offset = i64(u64_at(&h)) + start
		if pck.version == 4 && flags & 4 != 0 && flags & 1 != 0 {
			return pck, "the pack is a sparse bundle with an encrypted directory, which toolgun does not read"
		}
	case:
		return pck, "a pack version toolgun does not read"
	}
	if flags & 4 != 0 {
		return pck, "the pack is a sparse bundle (an Android split export), which toolgun does not read"
	}
	// The directory: a count, then (path, offset, size, md5, flags) each.
	if dir_offset < 0 || dir_offset > file_size - 4 {
		return pck, "the pack's directory is missing"
	}
	count_bytes := read_at(r, dir_offset, 4)
	if len(count_bytes) < 4 {
		return pck, "the pack's directory is missing"
	}
	count := int(endian.unchecked_get_u32le(count_bytes))
	if count < 0 || i64(count) > file_size / 8 {
		return pck, "the pack's directory is broken"
	}
	dir_size := int(min(file_size - dir_offset - 4, i64(count) * 512 + 4096))
	dir := read_at(r, dir_offset + 4, dir_size)
	if flags & 1 != 0 {
		if len(key) != 32 {
			return pck, "the pack's directory is encrypted: give its key (--key, 64 hex digits)"
		}
		plain, ok := decrypt(dir, key)
		if !ok {
			return pck, "the pack's directory does not decrypt with that key"
		}
		dir = plain
	}
	d := Reader {
		data = dir,
	}
	entries := make([dynamic]Pck_Entry, 0, count)
	for _ in 0 ..< count {
		n := int(u32_at(&d))
		name := bytes_at(&d, n)
		for len(name) > 0 && name[len(name) - 1] == 0 {
			name = name[:len(name) - 1]
		}
		offset := i64(u64_at(&d))
		size := i64(u64_at(&d))
		_ = bytes_at(&d, 16)
		file_flags: u32
		if pck.version >= 2 {
			file_flags = u32_at(&d)
		}
		if d.error != "" {
			return pck, "the pack's directory is cut short"
		}
		if file_flags & (2 | 4) != 0 {
			pck.skipped += 1
			continue
		}
		path := string(name)
		path = strings.trim_prefix(path, "res://")
		e := Pck_Entry {
			path      = strings.clone(path),
			offset    = (pck.version == 1 ? start : file_base) + offset,
			size      = size,
			encrypted = file_flags & 1 != 0,
		}
		if offset < 0 || size < 0 || size > file_size || e.offset < 0 {
			return pck, "the pack has an invalid file range"
		}
		append(&entries, e)
	}
	// Godot 3's offsets in an executable count from the file's start.
	if pck.version == 1 && start > 0 && len(entries) > 0 {
		if e := entries[0]; e.offset > file_size - e.size {
			for &f in entries {
				f.offset -= start
			}
		}
	}
	for e in entries {
		if e.offset < 0 || e.offset > file_size - e.size {
			return pck, "the pack ends before the file does"
		}
	}
	pck.entries = entries[:]
	return pck, ""
}

// A pack entry's bytes, decrypted when it is encrypted.
pck_file :: proc(r: Read_At, e: Pck_Entry, key: []byte, allocator := context.allocator) -> (data: []byte, error: string) {
	raw := read_at(r, e.offset, int(e.size))
	if len(raw) < int(e.size) {
		return nil, "the pack ends before the file does"
	}
	if !e.encrypted {
		return raw, ""
	}
	if len(key) != 32 {
		return nil, "the file is encrypted: give the pack's key (--key)"
	}
	plain, ok := decrypt(raw, key, allocator)
	if !ok {
		return nil, "the file does not decrypt with that key"
	}
	return plain, ""
}

// FileAccessEncrypted's layout without its magic: the plain text's MD5, its
// length, the IV, then AES-256-CFB blocks.
@(private)
decrypt :: proc(data: []byte, key: []byte, allocator := context.allocator) -> (plain: []byte, ok: bool) {
	if len(data) < 40 {
		return nil, false
	}
	digest := data[:16]
	length := int(endian.unchecked_get_u64le(data[16:]))
	iv: [16]byte
	copy(iv[:], data[24:40])
	body := data[40:]
	if length < 0 || length > len(body) {
		return nil, false
	}
	padded := length + (16 - length % 16) % 16
	if padded > len(body) {
		return nil, false
	}
	ctx: aes.Context_ECB
	aes.init_ecb(&ctx, key)
	out := make([]byte, padded, allocator)
	stream: [16]byte
	previous := iv
	for at := 0; at < padded; at += 16 {
		aes.encrypt_ecb(&ctx, stream[:], previous[:])
		for k in 0 ..< 16 {
			c := body[at + k]
			out[at + k] = c ~ stream[k]
			previous[k] = c
		}
	}
	plain = out[:length]
	sum: [16]byte
	md5_ctx: md5.Context
	md5.init(&md5_ctx)
	md5.update(&md5_ctx, plain)
	md5.final(&md5_ctx, sum[:])
	return plain, string(sum[:]) == string(digest)
}
