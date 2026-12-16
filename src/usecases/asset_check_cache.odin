package usecases

import "core:mem"
import "core:path/filepath"
import "core:strings"

import ac "../domain/assetcheck"

// What asset check read of each file, kept in toolgun's settings folder
// between checks (never in the project): a file that kept its size and
// time is not read again. A binary file of length-prefixed fields.

@(private = "file")
CACHE_MAGIC :: "toolgun asset check\n"

@(private = "file")
Writer :: struct {
	out: [dynamic]byte,
}

@(private = "file")
put_u64 :: proc(w: ^Writer, v: u64) {
	b := transmute([8]byte)v
	append(&w.out, ..b[:])
}

@(private = "file")
put_i64 :: proc(w: ^Writer, v: i64) {put_u64(w, u64(v))}

@(private = "file")
put_int :: proc(w: ^Writer, v: int) {put_u64(w, u64(i64(v)))}

@(private = "file")
put_string :: proc(w: ^Writer, s: string) {
	put_u64(w, u64(len(s)))
	append(&w.out, ..transmute([]byte)s)
}

@(private = "file")
put_strings :: proc(w: ^Writer, list: []string) {
	put_int(w, len(list))
	for s in list {
		put_string(w, s)
	}
}

@(private = "file")
Reader :: struct {
	data: []byte,
	at:   int,
	bad:  bool,
}

@(private = "file")
get_u64 :: proc(r: ^Reader) -> u64 {
	if r.at + 8 > len(r.data) {
		r.bad = true
		return 0
	}
	v: u64
	mem.copy(&v, &r.data[r.at], 8)
	r.at += 8
	return v
}

@(private = "file")
get_int :: proc(r: ^Reader) -> int {return int(i64(get_u64(r)))}

@(private = "file")
get_string :: proc(r: ^Reader) -> string {
	n := get_u64(r)
	if r.bad || n > u64(len(r.data) - r.at) {
		r.bad = true
		return ""
	}
	s := strings.clone(string(r.data[r.at:][:n]))
	r.at += int(n)
	return s
}

@(private = "file")
get_strings :: proc(r: ^Reader) -> []string {
	n := get_int(r)
	if r.bad || n < 0 || n > (len(r.data) - r.at) / 8 {
		r.bad = true
		return nil
	}
	list := make([]string, n)
	for &s in list {
		s = get_string(r)
	}
	return list
}

@(private)
cache_save :: proc(s: Services, path, signature: string, files: []Scanned_File) {
	w := Writer{out = make([dynamic]byte, 0, 1 << 20, context.temp_allocator)}
	append(&w.out, ..transmute([]byte)string(CACHE_MAGIC))
	put_int(&w, CACHE_VERSION)
	put_string(&w, signature)
	put_int(&w, len(files))
	for f in files {
		facts := f.facts
		put_string(&w, f.file)
		put_i64(&w, facts.size)
		put_i64(&w, facts.modified)
		put_int(&w, int(facts.format))
		put_string(&w, facts.parse_error)
		put_int(&w, facts.parse_line)
		put_int(&w, len(facts.refs))
		for r in facts.refs {
			put_string(&w, r.text)
			put_int(&w, r.offset)
			put_int(&w, r.length)
			put_int(&w, r.line)
			put_string(&w, r.key)
			put_int(&w, r.key_offset)
		}
		put_strings(&w, facts.literals)
		put_strings(&w, facts.globs)
		put_strings(&w, facts.packages)
		put_int(&w, len(facts.generators))
		for g in facts.generators {
			put_string(&w, g.file_path)
			put_int(&w, g.max_size)
			put_int(&w, g.lossless ? 1 : 0)
			put_string(&w, g.format)
			put_int(&w, g.data_offset)
			put_int(&w, g.data_length)
			for span in ([3][2]int{g.max_size_span, g.lossless_span, g.format_span}) {
				put_int(&w, span[0])
				put_int(&w, span[1])
			}
		}
		put_int(&w, facts.scene.objects)
		put_int(&w, facts.scene.components)
		put_int(&w, facts.scene.embedded_bytes)
		put_int(&w, facts.scene.embedded_meshes)
		put_int(&w, facts.width)
		put_int(&w, facts.height)
		put_strings(&w, facts.materials)
		put_int(&w, len(facts.inputs))
		for input in facts.inputs {
			put_string(&w, input.path)
			put_u64(&w, u64(input.crc))
		}
		put_int(&w, facts.texture.width)
		put_int(&w, facts.texture.height)
		put_int(&w, int(facts.texture.format))
		put_int(&w, facts.texture.mips)
		put_int(&w, int(facts.texture.flags))
		m := facts.model
		put_int(&w, m.read ? 1 : 0)
		put_int(&w, m.triangles)
		put_int(&w, m.lods)
		put_int(&w, m.collision ? 1 : 0)
		put_int(&w, m.skinned ? 1 : 0)
		for v in m.size {
			put_u64(&w, u64(transmute(u32)v))
		}
		put_string(&w, facts.compiled_error)
		put_u64(&w, u64(facts.crc))
		put_u64(&w, u64(facts.hash))
		put_u64(&w, u64(facts.hash >> 64))
	}
	if s.files.make_directory(filepath.dir(path)) {
		_ = s.files.write_file(path, w.out[:])
	}
}

// The cache of a project, empty when there is none, it is damaged, or it
// was made by another version or with other resource extensions.
@(private)
cache_load :: proc(s: Services, path, signature: string) -> (cache: Fact_Cache) {
	cache.entries = make(map[string]ac.File_Facts, 4096)
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok || !strings.has_prefix(string(data), CACHE_MAGIC) {
		return
	}
	r := Reader{data = data, at = len(CACHE_MAGIC)}
	if get_int(&r) != CACHE_VERSION || get_string(&r) != signature {
		return
	}
	count := get_int(&r)
	// Even an empty entry has the fixed-width counts, facts and spans.
	if r.bad || count < 0 || count > (len(data) - r.at) / (36 * 8) {
		return
	}
	entries := make(map[string]ac.File_Facts, count)
	for _ in 0 ..< count {
		file := get_string(&r)
		f: ac.File_Facts
		f.size = i64(get_u64(&r))
		f.modified = i64(get_u64(&r))
		f.format = ac.Text_Format(get_int(&r))
		f.parse_error = get_string(&r)
		f.parse_line = get_int(&r)
		n := get_int(&r)
		if r.bad || n < 0 || n > (len(data) - r.at) / (6 * 8) {
			return
		}
		refs := make([]ac.Raw_Ref, n)
		for &ref in refs {
			ref.text = get_string(&r)
			ref.offset = get_int(&r)
			ref.length = get_int(&r)
			ref.line = get_int(&r)
			ref.key = get_string(&r)
			ref.key_offset = get_int(&r)
		}
		f.refs = refs
		f.literals = get_strings(&r)
		f.globs = get_strings(&r)
		f.packages = get_strings(&r)
		n = get_int(&r)
		if r.bad || n < 0 || n > (len(data) - r.at) / (12 * 8) {
			return
		}
		generators := make([]ac.Texture_Generator, n)
		for &g in generators {
			g.file_path = get_string(&r)
			g.max_size = get_int(&r)
			g.lossless = get_int(&r) != 0
			g.format = get_string(&r)
			g.data_offset = get_int(&r)
			g.data_length = get_int(&r)
			g.max_size_span = {get_int(&r), get_int(&r)}
			g.lossless_span = {get_int(&r), get_int(&r)}
			g.format_span = {get_int(&r), get_int(&r)}
		}
		f.generators = generators
		f.scene = {get_int(&r), get_int(&r), get_int(&r), get_int(&r)}
		f.width = get_int(&r)
		f.height = get_int(&r)
		f.materials = get_strings(&r)
		n = get_int(&r)
		if r.bad || n < 0 || n > (len(data) - r.at) / (2 * 8) {
			return
		}
		inputs := make([]ac.Compiled_Input, n)
		for &input in inputs {
			input.path = get_string(&r)
			input.crc = u32(get_u64(&r))
		}
		f.inputs = inputs
		f.texture.width = get_int(&r)
		f.texture.height = get_int(&r)
		f.texture.format = ac.Texture_Format(get_int(&r))
		f.texture.mips = get_int(&r)
		f.texture.flags = u16(get_int(&r))
		f.model.read = get_int(&r) != 0
		f.model.triangles = get_int(&r)
		f.model.lods = get_int(&r)
		f.model.collision = get_int(&r) != 0
		f.model.skinned = get_int(&r) != 0
		for &v in f.model.size {
			v = transmute(f32)u32(get_u64(&r))
		}
		f.compiled_error = get_string(&r)
		f.crc = u32(get_u64(&r))
		low := get_u64(&r)
		high := get_u64(&r)
		f.hash = u128(high) << 64 | u128(low)
		if r.bad {
			return
		}
		entries[file] = f
	}
	cache.entries = entries
	return
}
