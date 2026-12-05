package unity

import "core:strings"

// A Material document read from its YAML tree, every layout Unity has
// written: m_SavedProperties as lists of `- _MainTex:` (2017 on), of
// `- first: {name: _MainTex}` / `second:` (5.3 to 2017), and as repeated
// `data:` keys with first/second (5.0 to 5.2).
material_from_tree :: proc(body: ^Node, allocator := context.allocator) -> (m: Material) {
	context.allocator = allocator
	m.name = strings.clone(text_of(body, "m_Name"))
	shader := ref_of(body, "m_Shader")
	m.shader_guid = strings.clone(shader.guid)
	m.shader_file_id = shader.file_id
	m.render_queue = int_of(body, "m_CustomRenderQueue", -1)
	m.floats = make(map[string]f32)
	m.colors = make(map[string][4]f32)
	m.tags = make(map[string]string)
	keywords := make([dynamic]string)
	for k in strings.fields(text_of(body, "m_ShaderKeywords"), context.temp_allocator) {
		append(&keywords, strings.clone(k))
	}
	for key in ([]string{"m_ValidKeywords", "m_InvalidKeywords"}) {
		for k in items_of(body, key) {
			if k.kind == .Scalar && k.text != "" {
				append(&keywords, strings.clone(k.text))
			}
		}
	}
	m.keywords = keywords[:]
	if tags := get(body, "stringTagMap"); tags != nil && tags.kind == .Map {
		for k, i in tags.keys {
			if tags.items[i].kind == .Scalar {
				m.tags[strings.clone(k)] = strings.clone(tags.items[i].text)
			}
		}
	}
	props := get(body, "m_SavedProperties")
	// Each property as (name, value node), whatever the layout.
	Entry :: struct {
		name:  string,
		value: ^Node,
	}
	entries :: proc(list: ^Node) -> []Entry {
		out := make([dynamic]Entry, context.temp_allocator)
		if list == nil {
			return nil
		}
		add_pair :: proc(out: ^[dynamic]Entry, item: ^Node) {
			first := get(item, "first")
			second := get(item, "second")
			if first != nil {
				name := first.kind == .Map ? text_of(first, "name") : (first.kind == .Scalar ? first.text : "")
				append(out, Entry{name, second})
				return
			}
			// `- _MainTex: {...}` or `- _Glossiness: 0.5`
			if item.kind == .Map && len(item.keys) > 0 {
				append(out, Entry{item.keys[0], item.items[0]})
			}
		}
		switch list.kind {
		case .Seq:
			for item in list.items {
				add_pair(&out, item)
			}
		case .Map:
			// Repeated `data:` keys, each a pair.
			for key, i in list.keys {
				if key == "data" {
					add_pair(&out, list.items[i])
				} else {
					append(&out, Entry{key, list.items[i]})
				}
			}
		case .Null, .Scalar:
		}
		return out[:]
	}
	textures := make([dynamic]Texture_Slot)
	for e in entries(get(props, "m_TexEnvs")) {
		if e.name == "" {
			continue
		}
		slot := Texture_Slot {
			name  = strings.clone(e.name),
			scale = {1, 1},
		}
		t := ref_of(e.value, "m_Texture")
		slot.file_id = t.file_id
		if t.file_id != 0 {
			slot.guid = strings.clone(t.guid)
		}
		slot.scale = vec2_of(e.value, "m_Scale", {1, 1})
		slot.offset = vec2_of(e.value, "m_Offset")
		append(&textures, slot)
	}
	m.textures = textures[:]
	for list in ([]string{"m_Floats", "m_Ints"}) {
		for e in entries(get(props, list)) {
			if e.name != "" && e.value != nil && e.value.kind == .Scalar {
				m.floats[strings.clone(e.name)] = as_f32(e.value)
			}
		}
	}
	for e in entries(get(props, "m_Colors")) {
		if e.name != "" && e.value != nil && e.value.kind == .Map {
			m.colors[strings.clone(e.name)] = {f32_of(e.value, "r"), f32_of(e.value, "g"), f32_of(e.value, "b"), f32_of(e.value, "a", 1)}
		}
	}
	return
}

// The first Material of a .mat (or another file holding one). error says
// why there is none: a binary-serialized asset or another kind of file.
read_material :: proc(text: string, allocator := context.allocator) -> (m: Material, error: string) {
	file, read_error := read_yaml(text, context.temp_allocator)
	if read_error != "" {
		return {}, read_error
	}
	for d in file.docs {
		if d.class_id == CLASS_MATERIAL {
			return material_from_tree(d.body, allocator), ""
		}
	}
	return {}, "the file holds no Unity Material"
}
