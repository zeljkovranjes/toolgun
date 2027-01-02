package assetcheck

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"

import "../../formats/kv3"
import "../../keyvalues"

// JSON members whose strings are names and labels, never paths: a
// GameObject named after its model ("crate.vmdl") is not a reference.
@(rodata)
JSON_NAME_KEYS := [?]string{"name", "title", "subtitle", "description", "summary", "tags", "category", "__type", "__guid", "identifier", "text", "label", "tooltip", "__references", "__version", "id", "guid", "TestName"}

// KV3 keys whose strings are not paths: a MaterialRemap's from is the
// material's name inside the mesh file.
@(rodata)
KV3_NAME_KEYS := [?]string{"from", "name", "exception_list", "_class"}

// Whether key is one of list's, ignoring case.
@(private = "file")
in_list :: proc(list: []string, key: string) -> bool {
	for k in list {
		if strings.equal_fold(k, key) {
			return true
		}
	}
	return false
}

// Reads a text file's references and what else the checks need of it into
// facts, its strings copied with allocator. extensions holds the game's own
// resource extensions.
read_text_facts :: proc(text: string, format: Text_Format, ext: string, extensions: map[string]bool, facts: ^File_Facts, allocator: runtime.Allocator) {
	facts.format = format
	switch format {
	case .None:
	case .Json:
		read_json(text, extensions, facts, allocator)
	case .Kv3:
		root := read_kv3(text, extensions, facts, allocator)
		if ext == "vmdl" || ext == "vmdl_prefab" {
			facts.source = read_model_source(root, text, allocator)
		}
	case .Kv1:
		read_kv1(text, extensions, facts, allocator)
	case .Code:
		read_code(text, ext, extensions, facts, allocator)
	}
}

// The format a resource's text is in: KV3 begins with its header, JSON
// with a brace; otherwise what its extension says.
text_format_of :: proc(text: string, by_extension: Text_Format) -> Text_Format {
	t := strings.trim_left_space(text)
	if strings.has_prefix(t, "\uFEFF") {
		t = strings.trim_left_space(t[3:])
	}
	switch {
	case strings.has_prefix(t, "<!-- kv3"):
		return .Kv3
	case by_extension == .Kv3 || by_extension == .Json:
		if strings.has_prefix(t, "{") || strings.has_prefix(t, "[") {
			return by_extension == .Kv3 && !looks_like_json(t) ? .Kv3 : .Json
		}
	}
	return by_extension
}

@(private = "file")
looks_like_json :: proc(t: string) -> bool {
	// JSON's first member is a quoted key; KV3's is a bare word.
	rest := strings.trim_left_space(t[1:])
	return len(rest) == 0 || rest[0] == '"' || rest[0] == '}' || rest[0] == ']' || t[0] == '['
}

// A map's references: the asset paths among its string values (read from
// its DMX), which cannot be edited in place.
read_map_facts :: proc(values: []string, extensions: map[string]bool, facts: ^File_Facts, allocator: runtime.Allocator) {
	refs := make([dynamic]Raw_Ref, allocator)
	for v in values {
		if is_reference(v, extensions) {
			add_ref(&refs, v, -1, len(v), 0, "", -1, allocator)
		}
	}
	facts.refs = refs[:]
}

@(private = "file")
add_ref :: proc(refs: ^[dynamic]Raw_Ref, text: string, offset, length, line: int, key: string, key_offset: int, allocator: runtime.Allocator) {
	t, at, n := text, offset, length
	// A typed reference ("prop:models/x.vmdl" in a spawn list): its path.
	if colon := strings.index_byte(t, ':'); colon >= 2 && colon < 24 && !strings.contains_any(t[:colon], "/\\. ") {
		t = t[colon + 1:]
		if at >= 0 && n == len(text) {
			at, n = at + colon + 1, n - colon - 1
		} else {
			at = -1
		}
	}
	append(refs, Raw_Ref{text = strings.clone(t, allocator), offset = at, length = n, line = line, key = strings.clone(key, allocator), key_offset = key_offset})
}

// A reference worth keeping: an asset path, or an absolute path to a file
// with an asset's extension.
@(private = "file")
is_reference :: proc(s: string, extensions: map[string]bool) -> bool {
	return looks_like_asset(s, extensions)
}

// ---- JSON ---------------------------------------------------------------------------------

@(private = "file")
Json_Reader :: struct {
	text:       string,
	at:         int,
	line:       int,
	error:      string,
	error_line: int,
	extensions: map[string]bool,
	allocator:  runtime.Allocator,
	refs:       [dynamic]Raw_Ref,
	packages:   [dynamic]string,
	generators: [dynamic]Texture_Generator,
	scene:      Scene_Facts,
	depth:      int,
	// Components read whose object is not closed yet, and the models found
	// without a Prop.
	components: [dynamic]Placed_Component,
	placed:     [dynamic]Placed_Model,
}

@(private = "file")
Placed_Component :: struct {
	depth: int,
	// The type's last name, and the model it shows.
	type:  string,
	model: string,
}

@(private = "file")
Json_Kind :: enum u8 {
	Null,
	Bool,
	Number,
	String,
	Array,
	Object,
}

// A member of the object being read: its key and its value's kind, text
// (strings, unescaped) and bytes.
@(private = "file")
Json_Member :: struct {
	key:   string,
	kind:  Json_Kind,
	text:  string,
	start: int,
	end:   int,
	truth: bool,
}

@(private = "file")
read_json :: proc(text: string, extensions: map[string]bool, facts: ^File_Facts, allocator: runtime.Allocator) {
	r := Json_Reader {
		text       = text,
		line       = 1,
		extensions = extensions,
		allocator  = allocator,
		refs       = make([dynamic]Raw_Ref, allocator),
		packages   = make([dynamic]string, allocator),
		generators = make([dynamic]Texture_Generator, allocator),
		components = make([dynamic]Placed_Component, context.temp_allocator),
		placed     = make([dynamic]Placed_Model, allocator),
	}
	if strings.has_prefix(r.text, "\uFEFF") {
		r.at = 3
	}
	json_space(&r)
	_ = json_value(&r, "")
	json_space(&r)
	if r.error == "" && r.at < len(r.text) {
		json_fail(&r, "unexpected text after the document")
	}
	if r.error != "" {
		facts.parse_error = strings.clone(r.error, allocator)
		facts.parse_line = r.error_line
	}
	facts.refs = r.refs[:]
	facts.packages = r.packages[:]
	facts.generators = r.generators[:]
	facts.scene = r.scene
	facts.scene.placed = r.placed[:]
}

@(private = "file")
json_fail :: proc(r: ^Json_Reader, message: string) {
	if r.error == "" {
		r.error = fmt.aprintf("line %d: %s", r.line, message, allocator = context.temp_allocator)
		r.error_line = r.line
	}
	r.at = len(r.text)
}

// Skips spaces and comments (the engine's reader skips // and /* */).
@(private = "file")
json_space :: proc(r: ^Json_Reader) {
	for r.at < len(r.text) {
		c := r.text[r.at]
		switch {
		case c == '\n':
			r.line += 1
			r.at += 1
		case c == ' ' || c == '\t' || c == '\r':
			r.at += 1
		case c == '/' && r.at + 1 < len(r.text) && r.text[r.at + 1] == '/':
			for r.at < len(r.text) && r.text[r.at] != '\n' {
				r.at += 1
			}
		case c == '/' && r.at + 1 < len(r.text) && r.text[r.at + 1] == '*':
			end := strings.index(r.text[r.at + 2:], "*/")
			stop := end < 0 ? len(r.text) : r.at + 2 + end + 2
			r.line += strings.count(r.text[r.at:stop], "\n")
			r.at = stop
		case:
			return
		}
	}
}

// Reads a string at r.at (on its quote): its unescaped text (temp) and the
// bytes between the quotes.
@(private = "file")
json_string :: proc(r: ^Json_Reader) -> (value: string, start, end: int, ok: bool) {
	r.at += 1
	start = r.at
	escaped := false
	for r.at < len(r.text) {
		c := r.text[r.at]
		if c == '\\' {
			escaped = true
			r.at += 2
			continue
		}
		if c == '"' {
			end = r.at
			r.at += 1
			raw := r.text[start:end]
			if !escaped {
				return raw, start, end, true
			}
			return unescape_json(raw), start, end, true
		}
		if c == '\n' {
			json_fail(r, "a string runs past the end of its line")
			return
		}
		r.at += 1
	}
	json_fail(r, "a string does not end")
	return
}

@(private = "file")
unescape_json :: proc(raw: string) -> string {
	b := strings.builder_make(0, len(raw), context.temp_allocator)
	for i := 0; i < len(raw); i += 1 {
		c := raw[i]
		if c != '\\' || i + 1 >= len(raw) {
			strings.write_byte(&b, c)
			continue
		}
		i += 1
		switch raw[i] {
		case 'n':
			strings.write_byte(&b, '\n')
		case 't':
			strings.write_byte(&b, '\t')
		case 'r':
			strings.write_byte(&b, '\r')
		case 'b', 'f':
		case 'u':
			if i + 4 < len(raw) {
				if v, ok := strconv.parse_int(raw[i + 1:i + 5], 16); ok {
					strings.write_rune(&b, rune(v))
				}
				i += 4
			}
		case:
			strings.write_byte(&b, raw[i])
		}
	}
	return strings.to_string(b)
}

@(private = "file")
json_value :: proc(r: ^Json_Reader, key: string) -> (m: Json_Member) {
	json_space(r)
	if r.at >= len(r.text) {
		json_fail(r, "a value is missing")
		return
	}
	m.start = r.at
	line := r.line
	switch c := r.text[r.at]; c {
	case '{':
		m.kind = .Object
		json_object(r)
	case '[':
		m.kind = .Array
		r.at += 1
		r.depth += 1
		json_space(r)
		if r.at < len(r.text) && r.text[r.at] == ']' {
			r.at += 1
		} else {
			for r.error == "" {
				_ = json_value(r, key)
				json_space(r)
				if r.at >= len(r.text) {
					json_fail(r, "an array does not end")
					break
				}
				if r.text[r.at] == ',' {
					r.at += 1
					json_space(r)
					// A trailing comma, as the engine's reader allows.
					if r.at < len(r.text) && r.text[r.at] == ']' {
						r.at += 1
						break
					}
					continue
				}
				if r.text[r.at] == ']' {
					r.at += 1
					break
				}
				json_fail(r, "expected , or ] in an array")
			}
		}
		r.depth -= 1
	case '"':
		m.kind = .String
		value, start, end, ok := json_string(r)
		if !ok {
			return
		}
		m.text = value
		if strings.equal_fold(key, "__references") {
			append(&r.packages, strings.clone(value, r.allocator))
		} else if !in_list(JSON_NAME_KEYS[:], key) && is_reference(value, r.extensions) {
			add_ref(&r.refs, value, start, end - start, line, key, -1, r.allocator)
		}
		if len(value) > 4096 {
			r.scene.embedded_bytes += end - start
		}
	case 't', 'f', 'n':
		word := r.text[r.at:min(r.at + 5, len(r.text))]
		switch {
		case strings.has_prefix(word, "true"):
			m.kind, m.truth = .Bool, true
			r.at += 4
		case strings.has_prefix(word, "false"):
			m.kind = .Bool
			r.at += 5
		case strings.has_prefix(word, "null"):
			m.kind = .Null
			r.at += 4
		case:
			json_fail(r, "unexpected word")
		}
	case:
		if c == '-' || c >= '0' && c <= '9' {
			m.kind = .Number
			for r.at < len(r.text) && strings.index_byte("+-.0123456789eE", r.text[r.at]) >= 0 {
				r.at += 1
			}
			m.text = r.text[m.start:r.at]
		} else {
			json_fail(r, fmt.tprintf("unexpected character %q", rune(c)))
		}
	}
	m.end = r.at
	return
}

@(private = "file")
json_object :: proc(r: ^Json_Reader) {
	open := r.at
	r.at += 1
	r.depth += 1
	defer r.depth -= 1
	members := make([dynamic]Json_Member, 0, 16, context.temp_allocator)
	json_space(r)
	if r.at < len(r.text) && r.text[r.at] == '}' {
		r.at += 1
		return
	}
	for r.error == "" {
		json_space(r)
		if r.at >= len(r.text) || r.text[r.at] != '"' {
			json_fail(r, "expected a member's name in quotes")
			return
		}
		key, _, _, ok := json_string(r)
		if !ok {
			return
		}
		json_space(r)
		if r.at >= len(r.text) || r.text[r.at] != ':' {
			json_fail(r, "expected : after a member's name")
			return
		}
		r.at += 1
		value := json_value(r, key)
		value.key = key
		append(&members, value)
		json_space(r)
		if r.at >= len(r.text) {
			json_fail(r, "an object does not end")
			return
		}
		if r.text[r.at] == ',' {
			r.at += 1
			json_space(r)
			if r.at < len(r.text) && r.text[r.at] == '}' {
				r.at += 1
				break
			}
			continue
		}
		if r.text[r.at] == '}' {
			r.at += 1
			break
		}
		json_fail(r, "expected , or } in an object")
	}
	json_object_facts(r, members[:], open, r.at)
}

// What one object says: a GameObject, a component, a mesh written into the
// file, a texture made from an image.
@(private = "file")
json_object_facts :: proc(r: ^Json_Reader, members: []Json_Member, start, end: int) {
	generator: Texture_Generator
	generator.max_size_span = {-1, 0}
	generator.lossless_span = {-1, 0}
	generator.format_span = {-1, 0}
	is_generator := false
	component := Placed_Component{depth = r.depth}
	for m in members {
		switch m.key {
		case "Components":
			if m.kind == .Array {
				r.scene.objects += 1
				json_object_models(r)
			}
		case "__type":
			r.scene.components += 1
			if m.kind == .String {
				component.type = m.text[strings.last_index_byte(m.text, '.') + 1:]
				r.scene.weapon ||= weapon_component(component.type)
			}
		case "Model":
			if m.kind == .String {
				component.model = m.text
			}
		case "ViewModelPrefab", "WorldModelPrefab":
			r.scene.weapon ||= m.kind != .Null
		case "Topology":
			r.scene.embedded_meshes += 1
		case "FilePath":
			if m.kind == .String && looks_like_asset(m.text, r.extensions) {
				generator.file_path = strings.clone(m.text, r.allocator)
				is_generator = true
			}
		case "MaxSize":
			if m.kind == .Number {
				generator.max_size, _ = strconv.parse_int(m.text)
				generator.max_size_span = {m.start, m.end - m.start}
			}
		case "Lossless":
			if m.kind == .Bool {
				generator.lossless = m.truth
				generator.lossless_span = {m.start, m.end - m.start}
			}
		case "FormatOverride":
			if m.kind == .String {
				generator.format = strings.clone(m.text, r.allocator)
			}
			if m.kind == .String || m.kind == .Null {
				generator.format_span = {m.start, m.end - m.start}
			}
		}
	}
	if component.type != "" {
		append(&r.components, component)
	}
	if is_generator {
		generator.data_offset = start
		generator.data_length = end - start
		if generator.max_size == 0 {
			// ImageFileTextureGenerator.MaxSize's default.
			generator.max_size = 4096
		}
		append(&r.generators, generator)
	}
}

// An object's own components, once all are read: those of the objects in it
// were taken when they closed.
@(private = "file")
json_object_models :: proc(r: ^Json_Reader) {
	first := len(r.components)
	prop := false
	for first > 0 && r.components[first - 1].depth > r.depth {
		first -= 1
		prop ||= strings.has_suffix(r.components[first].type, "Prop")
	}
	defer resize(&r.components, first)
	for c, i in r.components[first:] {
		if c.model == "" {
			continue
		}
		again := false
		for before in r.components[first:][:i] {
			again ||= before.model == c.model
		}
		bare := !prop && c.type == "ModelRenderer"
		if !again && !bare {
			continue
		}
		at := 0
		for at < len(r.placed) && r.placed[at].model != c.model {
			at += 1
		}
		if at == len(r.placed) {
			append(&r.placed, Placed_Model{model = strings.clone(c.model, r.allocator)})
		}
		r.placed[at].bare += int(bare)
		r.placed[at].again += int(again)
	}
}

// Whether a component is one that a weapon's prefab has, by its type's name.
@(private = "file")
weapon_component :: proc(type: string) -> bool {
	for end in ([?]string{"ViewModel", "Weapon", "WeaponModel", "Gun", "GunModel", "MeleeModel", "Throwable"}) {
		if strings.has_suffix(type, end) {
			return true
		}
	}
	return false
}

// ---- KV3 ----------------------------------------------------------------------------------

@(private = "file")
read_kv3 :: proc(text: string, extensions: map[string]bool, facts: ^File_Facts, allocator: runtime.Allocator) -> (root: kv3.Value) {
	error: string
	if root, error = kv3.parse(text, context.temp_allocator); error != "" {
		facts.parse_error = strings.clone(strings.trim_prefix(error, "KV3: "), allocator)
		facts.parse_line = line_in_message(error)
	}
	refs := make([dynamic]Raw_Ref, allocator)
	// The key each nesting level's values belong to.
	keys := make([dynamic]string, 0, 32, context.temp_allocator)
	append(&keys, "")
	key := ""
	line := 1
	at := 0
	for at < len(text) {
		c := text[at]
		switch {
		case c == '\n':
			line += 1
			at += 1
		case c == '<' && strings.has_prefix(text[at:], "<!--"):
			end := strings.index(text[at:], "-->")
			at = end < 0 ? len(text) : at + end + 3
		case c == '/' && at + 1 < len(text) && text[at + 1] == '/':
			for at < len(text) && text[at] != '\n' {
				at += 1
			}
		case c == '/' && at + 1 < len(text) && text[at + 1] == '*':
			end := strings.index(text[at + 2:], "*/")
			stop := end < 0 ? len(text) : at + 2 + end + 2
			line += strings.count(text[at:stop], "\n")
			at = stop
		case c == '"' && strings.has_prefix(text[at:], "\"\"\""):
			end := strings.index(text[at + 3:], "\"\"\"")
			stop := end < 0 ? len(text) : at + 3 + end + 3
			line += strings.count(text[at:stop], "\n")
			at = stop
		case c == '"':
			start := at + 1
			at = start
			for at < len(text) && text[at] != '"' && text[at] != '\n' {
				at += text[at] == '\\' ? 2 : 1
			}
			end := min(at, len(text))
			at += 1
			value := text[start:end]
			if strings.contains_rune(value, '\\') {
				value = unescape_json(value)
			}
			if !in_list(KV3_NAME_KEYS[:], key) && is_reference(value, extensions) {
				add_ref(&refs, value, start, end - start, line, key, -1, allocator)
			}
		case c == '{' || c == '[':
			append(&keys, key)
			at += 1
		case c == '}' || c == ']':
			if len(keys) > 1 {
				pop(&keys)
			}
			key = keys[len(keys) - 1]
			at += 1
		case c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z':
			start := at
			for at < len(text) && (text[at] == '_' || text[at] == '.' || text[at] >= 'a' && text[at] <= 'z' || text[at] >= 'A' && text[at] <= 'Z' || text[at] >= '0' && text[at] <= '9') {
				at += 1
			}
			word := text[start:at]
			// A key is a word before "=", a flag (resource_name:) one before ":".
			rest := at
			for rest < len(text) && (text[rest] == ' ' || text[rest] == '\t') {
				rest += 1
			}
			if rest < len(text) && text[rest] == '=' {
				key = word
			}
		case:
			at += 1
		}
	}
	facts.refs = refs[:]
	return
}

// The line number a parser's message ends with ("... on line 21").
@(private = "file")
line_in_message :: proc(message: string) -> int {
	i := strings.last_index(message, "line ")
	if i < 0 {
		return 0
	}
	n, _ := strconv.parse_int(strings.trim_right(message[i + 5:], " .:)"))
	return n
}

// ---- KeyValues 1 (.vmat) ------------------------------------------------------------------

@(private = "file")
read_kv1 :: proc(text: string, extensions: map[string]bool, facts: ^File_Facts, allocator: runtime.Allocator) {
	if _, ok := keyvalues.parse(text, context.temp_allocator); !ok {
		facts.parse_error = strings.clone("its blocks do not close: a { has no }", allocator)
	}
	refs := make([dynamic]Raw_Ref, allocator)
	line := 1
	at := 0
	// The last string read on its line, which the next one is the value of.
	pending, pending_line, pending_start := "", -1, -1
	for at < len(text) {
		c := text[at]
		switch {
		case c == '\n':
			line += 1
			at += 1
		case c == '/' && at + 1 < len(text) && text[at + 1] == '/':
			for at < len(text) && text[at] != '\n' {
				at += 1
			}
		case c == '{' || c == '}':
			pending, pending_line = "", -1
			at += 1
		case c == '[':
			// A platform conditional ([$WIN32]).
			for at < len(text) && text[at] != ']' && text[at] != '\n' {
				at += 1
			}
			at += 1
		case c == ' ' || c == '\t' || c == '\r':
			at += 1
		case:
			start, end := at, at
			if c == '"' {
				start = at + 1
				at = start
				for at < len(text) && text[at] != '"' && text[at] != '\n' {
					at += text[at] == '\\' ? 2 : 1
				}
				end = min(at, len(text))
				at += 1
			} else {
				for at < len(text) && !strings.contains_rune(" \t\r\n{}\"", rune(text[at])) {
					at += 1
				}
				end = at
			}
			word := text[start:end]
			if pending_line == line {
				if is_reference(word, extensions) || strings.equal_fold(pending, "shader") {
					add_ref(&refs, word, start, end - start, line, pending, pending_start, allocator)
				}
				pending, pending_line = "", -1
			} else {
				pending, pending_line, pending_start = word, line, start
			}
		}
	}
	facts.refs = refs[:]
}

// ---- code ---------------------------------------------------------------------------------

// Literals worth keeping for matching names: path-like words.
@(private = "file")
is_name_literal :: proc(s: string) -> bool {
	if len(s) < 2 || len(s) > 160 {
		return false
	}
	for c in transmute([]byte)s {
		if !(c == '_' || c == '-' || c == '.' || c == '/' || c == '\\' || c == '*' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') {
			return false
		}
	}
	return true
}

@(private = "file")
Code_Reader :: struct {
	text:       string,
	at:         int,
	line:       int,
	extensions: map[string]bool,
	allocator:  runtime.Allocator,
	refs:       [dynamic]Raw_Ref,
	literals:   [dynamic]string,
	globs:      [dynamic]string,
	// C# reads 'x' as a character; styles and markup as a string.
	csharp:     bool,
}

@(private = "file")
read_code :: proc(text: string, ext: string, extensions: map[string]bool, facts: ^File_Facts, allocator: runtime.Allocator) {
	r := Code_Reader {
		text       = text,
		line       = 1,
		extensions = extensions,
		allocator  = allocator,
		refs       = make([dynamic]Raw_Ref, allocator),
		literals   = make([dynamic]string, allocator),
		globs      = make([dynamic]string, allocator),
		csharp     = ext == "cs" || ext == "csx",
	}
	styles := ext == "scss" || ext == "css"
	razor := ext == "razor"
	for r.at < len(text) {
		c := text[r.at]
		switch {
		case c == '\n':
			r.line += 1
			r.at += 1
		case c == '/' && r.at + 1 < len(text) && text[r.at + 1] == '/' && !(styles && r.at > 0 && text[r.at - 1] == ':'):
			for r.at < len(text) && text[r.at] != '\n' {
				r.at += 1
			}
		case c == '/' && r.at + 1 < len(text) && text[r.at + 1] == '*':
			end := strings.index(text[r.at + 2:], "*/")
			stop := end < 0 ? len(text) : r.at + 2 + end + 2
			r.line += strings.count(text[r.at:stop], "\n")
			r.at = stop
		case razor && c == '@' && r.at + 1 < len(text) && text[r.at + 1] == '*':
			end := strings.index(text[r.at + 2:], "*@")
			stop := end < 0 ? len(text) : r.at + 2 + end + 2
			r.line += strings.count(text[r.at:stop], "\n")
			r.at = stop
		case !r.csharp && (c == 'u' || c == 'U') && r.at + 3 < len(text) && text[r.at + 1] | 0x20 == 'r' && text[r.at + 2] | 0x20 == 'l' && text[r.at + 3] == '(':
			r.at += 4
			for r.at < len(text) && (text[r.at] == ' ' || text[r.at] == '\t') {
				r.at += 1
			}
			if r.at < len(text) && (text[r.at] == '"' || text[r.at] == '\'') {
				continue
			}
			start := r.at
			for r.at < len(text) && text[r.at] != ')' && text[r.at] != '\n' {
				r.at += 1
			}
			raw := text[start:r.at]
			value := strings.trim_space(raw)
			code_literal(&r, value, start + (len(raw) - len(strings.trim_left_space(raw))), len(value), r.line, false)
		case c == '"' || c == '\'' || c == '$' && r.at + 1 < len(text) && (text[r.at + 1] == '"' || text[r.at + 1] == '@') || c == '@' && r.at + 1 < len(text) && (text[r.at + 1] == '"' || text[r.at + 1] == '$'):
			code_string(&r)
		case c == 'G' && strings.has_prefix(text[r.at:], "GetAll<"):
			// ResourceLibrary.GetAll<PrefabFile>(): every resource of a type is loaded.
			start := r.at + 7
			end := strings.index_byte(text[start:], '>')
			if end > 0 && end < 64 {
				append(&r.globs, strings.concatenate({"type:", strings.to_lower(strings.trim_space(text[start:start + end]), context.temp_allocator)}, allocator))
			}
			r.at = start
		case:
			r.at += 1
		}
	}
	facts.refs = r.refs[:]
	facts.literals = r.literals[:]
	facts.globs = r.globs[:]
}

// Reads a C#, Razor or style string at r.at: "...", '...', @"...", $"...",
// $@"..." and """...""". An interpolation's holes ({x}, @x in Razor)
// become * in a glob.
@(private = "file")
code_string :: proc(r: ^Code_Reader) {
	text := r.text
	interpolated, verbatim := false, false
	// A string added to another ("mount://" + ident + "/models/x.vmdl") is
	// a piece of a path: it keeps names in use but is no path itself.
	before := r.at - 1
	for before >= 0 && (text[before] == ' ' || text[before] == '\t' || text[before] == '\n' || text[before] == '\r') {
		before -= 1
	}
	fragment := before >= 0 && text[before] == '+'
	for r.at < len(text) && (text[r.at] == '$' || text[r.at] == '@') {
		interpolated ||= text[r.at] == '$'
		verbatim ||= text[r.at] == '@'
		r.at += 1
	}
	if r.at >= len(text) {
		return
	}
	quote := text[r.at]
	if quote == '"' && strings.has_prefix(text[r.at:], "\"\"\"") {
		end := strings.index(text[r.at + 3:], "\"\"\"")
		stop := end < 0 ? len(text) : r.at + 3 + end + 3
		r.line += strings.count(text[r.at:stop], "\n")
		r.at = stop
		return
	}
	if quote == '\'' && r.csharp {
		// A character literal.
		r.at += 1
		for r.at < len(text) && text[r.at] != '\'' && text[r.at] != '\n' {
			r.at += text[r.at] == '\\' ? 2 : 1
		}
		r.at += 1
		return
	}
	line := r.line
	r.at += 1
	start := r.at
	b := strings.builder_make(0, 64, context.temp_allocator)
	holes := false
	plain := true
	for r.at < len(text) {
		c := text[r.at]
		if c == quote {
			if verbatim && r.at + 1 < len(text) && text[r.at + 1] == quote {
				strings.write_byte(&b, c)
				plain = false
				r.at += 2
				continue
			}
			break
		}
		if c == '\n' {
			if !verbatim {
				break
			}
			r.line += 1
		}
		if c == '\\' && !verbatim && r.at + 1 < len(text) {
			plain = false
			next := text[r.at + 1]
			switch next {
			case 'n', 't', 'r', '0':
				strings.write_byte(&b, ' ')
			case:
				strings.write_byte(&b, next)
			}
			r.at += 2
			continue
		}
		if interpolated && c == '{' {
			if r.at + 1 < len(text) && text[r.at + 1] == '{' {
				strings.write_byte(&b, '{')
				r.at += 2
				continue
			}
			depth := 0
			for r.at < len(text) {
				if text[r.at] == '{' {
					depth += 1
				} else if text[r.at] == '}' {
					depth -= 1
					if depth == 0 {
						break
					}
				} else if text[r.at] == '\n' {
					break
				}
				r.at += 1
			}
			strings.write_byte(&b, '*')
			holes = true
			r.at += 1
			continue
		}
		if !r.csharp && c == '@' && r.at + 1 < len(text) && (text[r.at + 1] == '(' || text[r.at + 1] == '_' || text[r.at + 1] >= 'A' && text[r.at + 1] <= 'Z' || text[r.at + 1] >= 'a' && text[r.at + 1] <= 'z') {
			// A Razor expression inside an attribute: @Icon, @(x.Path).
			r.at += 1
			if text[r.at] == '(' {
				depth := 0
				for r.at < len(text) && text[r.at] != '\n' {
					if text[r.at] == '(' {
						depth += 1
					} else if text[r.at] == ')' {
						depth -= 1
						if depth == 0 {
							r.at += 1
							break
						}
					}
					r.at += 1
				}
			} else {
				for r.at < len(text) && (text[r.at] == '_' || text[r.at] == '.' || text[r.at] >= 'A' && text[r.at] <= 'Z' || text[r.at] >= 'a' && text[r.at] <= 'z' || text[r.at] >= '0' && text[r.at] <= '9') {
					r.at += 1
				}
			}
			strings.write_byte(&b, '*')
			holes = true
			continue
		}
		strings.write_byte(&b, c)
		r.at += 1
	}
	end := min(r.at, len(text))
	r.at += 1
	value := strings.to_string(b)
	if holes {
		_, key := normalize_reference(value)
		if useful_glob(key, r.extensions) {
			append(&r.globs, strings.clone(key, r.allocator))
		}
		return
	}
	after := r.at
	for after < len(text) && (text[after] == ' ' || text[after] == '\t' || text[after] == '\n' || text[after] == '\r') {
		after += 1
	}
	if fragment || after < len(text) && text[after] == '+' && (after + 1 >= len(text) || text[after + 1] != '+') {
		if is_name_literal(value) {
			_, key := normalize_reference(value)
			append(&r.literals, strings.clone(key, r.allocator))
		}
		return
	}
	code_literal(r, value, start, end - start, line, !plain)
}

@(private = "file")
code_literal :: proc(r: ^Code_Reader, value: string, offset, length, line: int, escaped: bool) {
	if strings.contains_rune(value, '*') {
		// A search pattern: FindFile( "ui", "*.png" ).
		_, key := normalize_reference(value)
		if useful_glob(key, r.extensions) {
			append(&r.globs, strings.clone(key, r.allocator))
		}
		return
	}
	// A path with a folder is one code loads; a bare file name is joined
	// with one somewhere else, so it only keeps what it names in use.
	if _, normalized := normalize_reference(value); is_reference(value, r.extensions) && strings.contains_rune(normalized, '/') {
		// An escaped literal is kept, but not offered for an edit.
		add_ref(&r.refs, value, escaped ? -1 : offset, length, line, "", -1, r.allocator)
		_, key := normalize_reference(value)
		append(&r.literals, strings.clone(key, r.allocator))
		return
	}
	if is_name_literal(value) {
		_, key := normalize_reference(value)
		append(&r.literals, strings.clone(key, r.allocator))
	}
}

// A pattern that narrows what it matches: a folder before its first hole
// ("ui/icons/*") or an asset's extension after its last ("*.png"), never
// one that takes everything ("*/*").
useful_glob :: proc(key: string, extensions: map[string]bool) -> bool {
	if len(key) > 200 || strings.contains_any(key, " \t\n") {
		return false
	}
	first := strings.index_byte(key, '*')
	if first < 0 {
		return false
	}
	prefix := key[:first]
	if slash := strings.last_index_byte(prefix, '/'); slash >= 2 {
		return true
	}
	last := strings.last_index_byte(key, '*')
	suffix := key[last + 1:]
	return strings.has_prefix(suffix, ".") && looks_like_asset(strings.concatenate({"x", suffix}, context.temp_allocator), extensions)
}
