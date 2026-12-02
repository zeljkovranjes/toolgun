package vmdl

import "core:strconv"
import "core:strings"

import "../kv3"

// Writing ModelDoc files the way s&box's editor and humanoid-retargeter write
// them: a new model (.vmdl) around a mesh file and its clips, clips spliced
// into a model that exists without changing a byte of the rest, AnimGraph2
// clips (.anim) and graphs pointed at them, and materials (.vmat).

// The KV3 headers ModelDoc and AnimGraph2 sources are written with.
MODELDOC_HEADER :: "<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->"
GENERIC_HEADER :: "<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:generic:version{7412167c-06e9-4698-aff2-e63eb59037e7} -->"

// One AnimFile: a sequence named name playing source's first take.
Anim_Entry :: struct {
	name:    string,
	// An s&box path (models/x/y.dmx).
	source:  string,
	looping: bool,
}

// A model of its own: one mesh file, its materials remapped to .vmat files,
// a scale onto s&box's inches and its clips.
New_Model :: struct {
	mesh_file:  string,
	mesh_name:  string,
	// ModelModifier_ScaleAndMirror's scale; 1 writes none.
	scale:      f32,
	remaps:     []Material_Remap,
	animations: []Anim_Entry,
	// The bone motion is extracted on; the first root.
	root_bone:  string,
}

write_model :: proc(m: New_Model, allocator := context.allocator) -> string {
	w := Writer {
		b       = strings.builder_make(0, 4096 + len(m.animations) * 900, allocator),
		newline = "\n",
	}
	strings.write_string(&w.b, MODELDOC_HEADER)
	strings.write_string(&w.b, w.newline)
	open_object(&w, "")
	open_object(&w, "rootNode")
	str_member(&w, "_class", "RootNode")
	open_array(&w, "children")

	open_object(&w, "")
	str_member(&w, "_class", "RenderMeshList")
	open_array(&w, "children")
	open_object(&w, "")
	str_member(&w, "_class", "RenderMeshFile")
	str_member(&w, "name", m.mesh_name)
	str_member(&w, "filename", m.mesh_file)
	raw_member(&w, "import_translation", "[ 0.0, 0.0, 0.0 ]")
	raw_member(&w, "import_rotation", "[ 0.0, 0.0, 0.0 ]")
	number(&w, "import_scale", 1)
	str_member(&w, "align_origin_x_type", "None")
	str_member(&w, "align_origin_y_type", "None")
	str_member(&w, "align_origin_z_type", "None")
	str_member(&w, "parent_bone", "")
	open_object(&w, "import_filter")
	boolean(&w, "exclude_by_default", false)
	raw_member(&w, "exception_list", "[  ]")
	close_object(&w, false)
	close_object(&w, true)
	close_array(&w)
	close_object(&w, true)

	// Clips may drive bones no vertex weighs (roots, helpers): ModelDoc
	// would otherwise cull them.
	open_object(&w, "")
	str_member(&w, "_class", "BoneMarkupList")
	raw_member(&w, "children", "[  ]")
	str_member(&w, "bone_cull_type", "None")
	close_object(&w, true)

	if len(m.remaps) > 0 {
		open_object(&w, "")
		str_member(&w, "_class", "MaterialGroupList")
		open_array(&w, "children")
		open_object(&w, "")
		str_member(&w, "_class", "DefaultMaterialGroup")
		open_array(&w, "remaps")
		for r in m.remaps {
			open_object(&w, "")
			str_member(&w, "from", r.from)
			str_member(&w, "to", r.to)
			close_object(&w, true)
		}
		close_array(&w)
		boolean(&w, "use_global_default", false)
		str_member(&w, "global_default_material", "")
		close_object(&w, true)
		close_array(&w)
		close_object(&w, true)
	}

	if m.scale != 1 && m.scale > 0 {
		open_object(&w, "")
		str_member(&w, "_class", "ModelModifierList")
		open_array(&w, "children")
		open_object(&w, "")
		str_member(&w, "_class", "ModelModifier_ScaleAndMirror")
		number(&w, "scale", m.scale)
		boolean(&w, "mirror_x", false)
		boolean(&w, "mirror_y", false)
		boolean(&w, "mirror_z", false)
		boolean(&w, "flip_bone_forward", false)
		boolean(&w, "swap_left_and_right_bones", false)
		close_object(&w, true)
		close_array(&w)
		close_object(&w, true)
	}

	open_object(&w, "")
	str_member(&w, "_class", "AnimationList")
	open_array(&w, "children")
	for a in m.animations {
		anim_file(&w, a, m.root_bone)
	}
	close_array(&w)
	str_member(&w, "default_root_bone_name", m.root_bone)
	close_object(&w, true)

	close_array(&w)
	str_member(&w, "model_archetype", "")
	str_member(&w, "primary_associated_entity", "")
	str_member(&w, "anim_graph_name", "")
	str_member(&w, "base_model_name", "")
	close_object(&w, false)
	close_object(&w, false)
	return strings.to_string(w.b)
}

// A model's text with clips added to its own AnimationList (made at the end
// of its root's children when it has none): before the list's end, or for
// the entry named replace, in that AnimFile's place. Every other byte stays.
// error says what stood in the way; nothing is changed then.
splice_animations :: proc(text: string, entries: []Anim_Entry, replace: string, root_bone: string, allocator := context.allocator) -> (result: string, error: string) {
	context.allocator = allocator
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", parse_error
	}
	node, _, found := member_of(root, "rootNode")
	if !found {
		return "", "VMDL: no rootNode"
	}
	children, children_member, has_children := member_of(node, "children")
	if !has_children {
		return "", "VMDL: its root has no children list"
	}
	newline := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	children_start, _, span_ok := kv3.member_span(text, children_member)
	if !span_ok {
		return "", "VMDL: its root's children cannot be located"
	}
	items, children_close, items_ok := kv3.item_spans(text, children_start, context.temp_allocator)
	list_items, _ := children.(kv3.Array)
	if !items_ok || len(items) != len(list_items) {
		return "", "VMDL: its root's children cannot be located"
	}
	list_at := -1
	for item, i in list_items {
		if kv3.get_string(item, "_class") == "AnimationList" {
			list_at = i
			break
		}
	}

	edits := make([dynamic]Edit, context.temp_allocator)
	added := make([dynamic]Anim_Entry, 0, len(entries), context.temp_allocator)
	for e in entries {
		if replace != "" && strings.equal_fold(e.name, replace) {
			continue
		}
		append(&added, e)
	}
	if replace != "" {
		if list_at < 0 {
			return "", strings.concatenate({"VMDL: it lists no animation ", replace})
		}
		span, ok := find_anim_file(text, list_items[list_at], replace)
		if !ok {
			return "", strings.concatenate({"VMDL: it lists no AnimFile named ", replace, " of its own"})
		}
		replacement: Anim_Entry
		for e in entries {
			if strings.equal_fold(e.name, replace) {
				replacement = e
			}
		}
		w := Writer {
			b       = strings.builder_make(context.temp_allocator),
			newline = newline,
			indent  = line_indent(text, span[0]),
			inline  = true,
		}
		anim_file(&w, replacement, root_bone, last_comma = false)
		append(&edits, Edit{span[0], span[1], strings.to_string(w.b)})
	}

	if len(added) > 0 {
		if list_at >= 0 {
			list := list_items[list_at]
			_, anim_member, has := member_of(list, "children")
			if !has {
				return "", "VMDL: its AnimationList has no children list"
			}
			// The members' offsets are in the whole text, as the list was parsed with it.
			start, _, ok := kv3.member_span(text, anim_member)
			if !ok {
				return "", "VMDL: its AnimationList cannot be located"
			}
			list_spans, close, spans_ok := kv3.item_spans(text, start, context.temp_allocator)
			if !spans_ok {
				return "", "VMDL: its AnimationList cannot be located"
			}
			append(&edits, insertion(text, start, close, list_spans, newline, proc(w: ^Writer, data: rawptr) {
				a := (^Added)(data)
				for e in a.entries {
					anim_file(w, e, a.root_bone)
				}
			}, &Added{added[:], root_bone}))
		} else {
			append(&edits, insertion(text, children_start, children_close, items, newline, proc(w: ^Writer, data: rawptr) {
				a := (^Added)(data)
				open_object(w, "")
				str_member(w, "_class", "AnimationList")
				open_array(w, "children")
				for e in a.entries {
					anim_file(w, e, a.root_bone)
				}
				close_array(w)
				str_member(w, "default_root_bone_name", a.root_bone)
				close_object(w, true)
			}, &Added{added[:], root_bone}))
		}
	}
	return apply(text, edits[:]), ""
}

// The names of the AnimFiles and other named nodes a model's own text lists
// in its AnimationList (prefabs it pulls in not included), and whether each is
// an AnimFile.
Listed_Node :: struct {
	name:      string,
	class:     string,
}

listed_animations :: proc(text: string, allocator := context.allocator) -> (nodes: []Listed_Node, error: string) {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return nil, parse_error
	}
	out := make([dynamic]Listed_Node, allocator)
	node := kv3.get(root, "rootNode")
	for child in kv3.get_array(node, "children") {
		if kv3.get_string(child, "_class") == "AnimationList" {
			collect_named(kv3.get_array(child, "children"), &out, allocator)
		}
	}
	return out[:], ""
}

@(private)
collect_named :: proc(items: kv3.Array, out: ^[dynamic]Listed_Node, allocator := context.allocator) {
	for item in items {
		class := kv3.get_string(item, "_class")
		if name := kv3.get_string(item, "name"); name != "" {
			append(out, Listed_Node{strings.clone(name, allocator), strings.clone(class, allocator)})
		}
		if class == "Folder" {
			collect_named(kv3.get_array(item, "children"), out, allocator)
		}
	}
}

// An AnimGraph2 clip (.anim) playing source's first take on skeleton (a
// .skel), its translations scaled by scale.
write_clip_document :: proc(source, skeleton: string, scale: f32, allocator := context.allocator) -> string {
	w := Writer {
		b       = strings.builder_make(0, 512, allocator),
		newline = "\n",
	}
	strings.write_string(&w.b, GENERIC_HEADER)
	strings.write_string(&w.b, w.newline)
	open_object(&w, "")
	str_member(&w, "_class", "CClipDocument")
	str_member(&w, "m_sourceFilename", source)
	str_member(&w, "m_animationSkeletonName", skeleton)
	number(&w, "m_nTake", 0)
	number(&w, "m_flImportScale", scale)
	close_object(&w, false)
	return strings.to_string(w.b)
}

// A random (version 4) GUID's text, lower case as s&box writes it, from 16
// random bytes.
guid_text :: proc(random: [16]byte, allocator := context.allocator) -> string {
	hex := "0123456789abcdef"
	b := random
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	out := make([]byte, 36, allocator)
	o := 0
	for v, i in b {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out[o] = '-'
			o += 1
		}
		out[o], out[o + 1] = hex[v >> 4], hex[v & 15]
		o += 2
	}
	return string(out)
}

// The .meta file beside a resource giving it its GUID, by which AnimGraph2
// graphs reference it ({"Id": guid, "Path": ...}), as the editor writes it.
write_resource_meta :: proc(guid: string, allocator := context.allocator) -> string {
	return strings.concatenate({"{\n  \"guid\": \"", guid, "\"\n}"}, allocator)
}

// An AnimGraph2 graph (.ag, JSON) with every clip and pose node playing an
// animation named stem (models/x/walk.anim for "walk") pointed at anim
// instead; count says how many. A reference is a path or a resource object
// ({"Id": ..., "Path": ...}); each becomes the object the s&box editor writes,
// {"Id": id, "Path": anim}, id being the GUID anim's .meta gives it (see
// write_resource_meta), laid out as the graph's own. The rest of the text
// stays as it is.
repoint_graph :: proc(text, stem, anim, id: string, allocator := context.allocator) -> (result: string, count: int) {
	KEY :: `"AnimationName"`
	edits := make([dynamic]Edit, context.temp_allocator)
	newline := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	at := 0
	for {
		i := strings.index(text[at:], KEY)
		if i < 0 {
			break
		}
		at += i + len(KEY)
		k := skip_json_space(text, at)
		if k >= len(text) || text[k] != ':' {
			continue
		}
		k = skip_json_space(text, k + 1)
		if k >= len(text) {
			break
		}
		value, start, end := "", k, k
		switch text[k] {
		case '"':
			value, end = json_string(text, k)
		case '{':
			// The object's end, and its "Path".
			depth := 0
			scan: for end < len(text) {
				switch text[end] {
				case '"':
					_, end = json_string(text, end)
					continue scan
				case '{':
					depth += 1
				case '}':
					depth -= 1
				}
				end += 1
				if depth == 0 {
					break scan
				}
			}
			if p := strings.index(text[start:end], `"Path"`); p >= 0 {
				q := skip_json_space(text, start + p + len(`"Path"`))
				if q < end && text[q] == ':' {
					q = skip_json_space(text, q + 1)
					if q < end && text[q] == '"' {
						value, _ = json_string(text, q)
					}
				}
			}
		case:
			continue
		}
		at = max(end, at)
		name := value
		if slash := strings.last_index_any(name, `/\`); slash >= 0 {
			name = name[slash + 1:]
		}
		if dot := strings.last_index_byte(name, '.'); dot >= 0 {
			name = name[:dot]
		}
		if value != "" && strings.equal_fold(name, stem) {
			// The key line's indentation, and the object one level (two
			// spaces, as the editor writes) deeper.
			line := strings.last_index_byte(text[:start], '\n') + 1
			indent := line
			for indent < start && (text[indent] == ' ' || text[indent] == '\t') {
				indent += 1
			}
			pad := text[line:indent]
			object := strings.concatenate({"{", newline, pad, `  "Id": "`, id, `",`, newline, pad, `  "Path": "`, anim, `"`, newline, pad, "}"}, context.temp_allocator)
			append(&edits, Edit{start, end, object})
		}
	}
	return apply(text, edits[:], allocator), len(edits)
}

// A JSON string at text[at] (its quote): its raw content and the offset past it.
@(private)
json_string :: proc(text: string, at: int) -> (value: string, end: int) {
	end = at + 1
	for end < len(text) && text[end] != '"' {
		end += text[end] == '\\' ? 2 : 1
	}
	end = min(end, len(text))
	return text[at + 1:end], min(end + 1, len(text))
}

@(private)
skip_json_space :: proc(text: string, at: int) -> int {
	k := at
	for k < len(text) && (text[k] == ' ' || text[k] == '\t' || text[k] == '\r' || text[k] == '\n') {
		k += 1
	}
	return k
}

// What a .vmat holds for a material toolgun writes: complex.shader with a
// colour texture or tint, and its alpha.
Material_Spec :: struct {
	// s&box paths; "" for none.
	color:        string,
	translucency: string,
	tint:         [3]f32,
	alpha_test:   bool,
	cutoff:       f32,
	translucent:  bool,
	double_sided: bool,
	// Where it came from, for the comment on top.
	note:         string,
}

write_material :: proc(m: Material_Spec, allocator := context.allocator) -> string {
	b := strings.builder_make(0, 512, allocator)
	buffer: [64]byte
	if m.note != "" {
		strings.write_string(&b, "// ")
		strings.write_string(&b, m.note)
		strings.write_byte(&b, '\n')
	}
	strings.write_string(&b, "Layer0\n{\n\tshader \"shaders/complex.shader\"\n")
	if m.alpha_test {
		strings.write_string(&b, "\tF_ALPHA_TEST 1\n\tg_flAlphaTestReference \"")
		strings.write_string(&b, format_number(buffer[:], m.cutoff > 0 ? m.cutoff : 0.5))
		strings.write_string(&b, "\"\n")
	}
	if m.translucent {
		strings.write_string(&b, "\tF_TRANSLUCENT 1\n")
	}
	if m.double_sided {
		strings.write_string(&b, "\tF_RENDER_BACKFACES 1\n")
	}
	// Without a texture the shader's own white is tinted.
	if m.color != "" {
		strings.write_string(&b, "\tTextureColor \"")
		strings.write_string(&b, m.color)
		strings.write_string(&b, "\"\n")
	}
	if m.tint != {1, 1, 1} {
		strings.write_string(&b, "\tg_vColorTint \"[")
		for c, i in m.tint {
			if i > 0 {
				strings.write_byte(&b, ' ')
			}
			strings.write_string(&b, format_number(buffer[:], c))
		}
		strings.write_string(&b, " 1.000000]\"\n")
	}
	if m.translucency != "" {
		strings.write_string(&b, "\tTextureTranslucency \"")
		strings.write_string(&b, m.translucency)
		strings.write_string(&b, "\"\n")
	}
	strings.write_string(&b, "\tTextureNormal \"materials/default/default_normal.tga\"\n")
	strings.write_string(&b, "\tTextureRoughness \"materials/default/default_rough.tga\"\n}\n")
	return strings.to_string(b)
}

// ---- splicing ----------------------------------------------------------------

@(private)
Edit :: struct {
	start, end: int,
	text:       string,
}

@(private)
Added :: struct {
	entries:   []Anim_Entry,
	root_bone: string,
}

// text with each edit's span replaced; edits do not overlap.
@(private)
apply :: proc(text: string, edits: []Edit, allocator := context.allocator) -> string {
	ordered := edits
	for i in 1 ..< len(ordered) {
		for k := i; k > 0 && ordered[k].start < ordered[k - 1].start; k -= 1 {
			ordered[k], ordered[k - 1] = ordered[k - 1], ordered[k]
		}
	}
	size := len(text)
	for e in ordered {
		size += len(e.text) - (e.end - e.start)
	}
	b := strings.builder_make(0, size, allocator)
	at := 0
	for e in ordered {
		strings.write_string(&b, text[at:e.start])
		strings.write_string(&b, e.text)
		at = e.end
	}
	strings.write_string(&b, text[at:])
	return strings.to_string(b)
}

// New items at the end of the array whose '[' is at open and ']' at close:
// after its last item and that item's comma, on lines of their own, indented as
// the array's items are.
@(private)
insertion :: proc(text: string, open, close: int, items: [][2]int, newline: string, write: proc(w: ^Writer, data: rawptr), data: rawptr) -> Edit {
	indent := line_indent(text, open)
	item_indent := strings.concatenate({indent, "\t"}, context.temp_allocator)
	w := Writer {
		b       = strings.builder_make(context.temp_allocator),
		newline = newline,
		indent  = item_indent,
	}
	if len(items) == 0 {
		// "[  ]" or an empty block: the items and the closing bracket on lines of their own.
		strings.write_string(&w.b, newline)
		write(&w, data)
		strings.write_string(&w.b, indent)
		return {open + 1, close, strings.to_string(w.b)}
	}
	at := items[len(items) - 1][1]
	k := at
	for k < close && (text[k] == ' ' || text[k] == '\t') {
		k += 1
	}
	if k < close && text[k] == ',' {
		at = k + 1
	} else {
		strings.write_byte(&w.b, ',')
	}
	strings.write_string(&w.b, newline)
	write(&w, data)
	// The text after the last item kept its line break before the bracket;
	// the one written last is dropped so lines do not double.
	written := strings.to_string(w.b)
	written = strings.trim_suffix(written, newline)
	return {at, at, written}
}

// The span of the AnimFile named name inside an AnimationList (through its
// folders), in text.
@(private)
find_anim_file :: proc(text: string, list: kv3.Value, name: string) -> (span: [2]int, ok: bool) {
	_, member, has := member_of(list, "children")
	if !has {
		return
	}
	start, _, located := kv3.member_span(text, member)
	if !located {
		return
	}
	spans, _, spans_ok := kv3.item_spans(text, start, context.temp_allocator)
	items := kv3.get_array(list, "children")
	if !spans_ok || len(spans) != len(items) {
		return
	}
	for item, i in items {
		switch kv3.get_string(item, "_class") {
		case "AnimFile":
			if strings.equal_fold(kv3.get_string(item, "name"), name) {
				return spans[i], true
			}
		case "Folder":
			if inner, found := find_anim_file(text, item, name); found {
				return inner, true
			}
		}
	}
	return
}

@(private)
member_of :: proc(v: kv3.Value, key: string) -> (value: kv3.Value, member: kv3.Member, ok: bool) {
	o, is_object := v.(kv3.Object)
	if !is_object {
		return
	}
	for m in o {
		if m.key == key {
			return m.value, m, true
		}
	}
	return
}

// The spaces and tabs a line starts with, for the line holding at.
@(private)
line_indent :: proc(text: string, at: int) -> string {
	start := at
	for start > 0 && text[start - 1] != '\n' {
		start -= 1
	}
	end := start
	for end < len(text) && (text[end] == '\t' || text[end] == ' ') {
		end += 1
	}
	return text[start:end]
}

// ---- KV3 text -----------------------------------------------------------------

@(private)
Writer :: struct {
	b:       strings.Builder,
	newline: string,
	indent:  string,
	depth:   int,
	// The first line is already indented (it replaces a node in place).
	inline:  bool,
}

@(private)
start_line :: proc(w: ^Writer) {
	if w.inline {
		w.inline = false
		return
	}
	strings.write_string(&w.b, w.indent)
	for _ in 0 ..< w.depth {
		strings.write_byte(&w.b, '\t')
	}
}

@(private)
key_line :: proc(w: ^Writer, key: string) {
	start_line(w)
	strings.write_string(&w.b, key)
	strings.write_string(&w.b, " = ")
}

@(private)
str_member :: proc(w: ^Writer, key, value: string) {
	key_line(w, key)
	strings.write_byte(&w.b, '"')
	for i in 0 ..< len(value) {
		c := value[i]
		if c == '"' || c == '\\' {
			strings.write_byte(&w.b, '\\')
		}
		strings.write_byte(&w.b, c)
	}
	strings.write_byte(&w.b, '"')
	strings.write_string(&w.b, w.newline)
}

@(private)
raw_member :: proc(w: ^Writer, key, value: string) {
	key_line(w, key)
	strings.write_string(&w.b, value)
	strings.write_string(&w.b, w.newline)
}

@(private)
boolean :: proc(w: ^Writer, key: string, value: bool) {
	raw_member(w, key, value ? "true" : "false")
}

@(private)
number :: proc(w: ^Writer, key: string, value: f32) {
	buffer: [64]byte
	raw_member(w, key, format_number(buffer[:], value))
}

// Whole numbers bare, others in their shortest form that reads back the same.
@(private)
format_number :: proc(buffer: []byte, value: f32) -> string {
	if value == f32(i64(value)) && abs(value) < 1e9 {
		return strconv.write_int(buffer, i64(value), 10)
	}
	return strconv.write_float(buffer, f64(value), 'f', -1, 32, {})
}

@(private)
open_object :: proc(w: ^Writer, key: string) {
	if key != "" {
		key_line(w, key)
		strings.write_string(&w.b, w.newline)
	}
	start_line(w)
	strings.write_byte(&w.b, '{')
	strings.write_string(&w.b, w.newline)
	w.depth += 1
}

// Closes an object; in an array its comma follows.
@(private)
close_object :: proc(w: ^Writer, in_array: bool) {
	w.depth -= 1
	start_line(w)
	strings.write_string(&w.b, in_array ? "}," : "}")
	strings.write_string(&w.b, w.newline)
}

@(private)
open_array :: proc(w: ^Writer, key: string) {
	key_line(w, key)
	strings.write_string(&w.b, w.newline)
	start_line(w)
	strings.write_byte(&w.b, '[')
	strings.write_string(&w.b, w.newline)
	w.depth += 1
}

@(private)
close_array :: proc(w: ^Writer) {
	w.depth -= 1
	start_line(w)
	strings.write_byte(&w.b, ']')
	strings.write_string(&w.b, w.newline)
}

// An AnimFile node with ModelDoc's full field set, as humanoid-retargeter
// writes it; last_comma false leaves the comma after it to the text around.
@(private)
anim_file :: proc(w: ^Writer, a: Anim_Entry, root_bone: string, last_comma := true) {
	open_object(w, "")
	str_member(w, "_class", "AnimFile")
	str_member(w, "name", a.name)
	str_member(w, "activity_name", "")
	number(w, "activity_weight", 1)
	str_member(w, "weight_list_name", "")
	number(w, "fade_in_time", 0.2)
	number(w, "fade_out_time", 0.2)
	boolean(w, "looping", a.looping)
	boolean(w, "delta", false)
	boolean(w, "worldSpace", false)
	boolean(w, "hidden", false)
	boolean(w, "anim_markup_ordered", false)
	boolean(w, "disable_compression", false)
	boolean(w, "disable_interpolation", false)
	boolean(w, "enable_scale", false)
	str_member(w, "source_filename", a.source)
	number(w, "start_frame", -1)
	number(w, "end_frame", -1)
	number(w, "framerate", -1)
	number(w, "take", 0)
	boolean(w, "reverse", false)
	if last_comma {
		close_object(w, true)
		return
	}
	w.depth -= 1
	start_line(w)
	strings.write_byte(&w.b, '}')
}
