// Unity's text assets as a material converter reads them: a material
// (.mat, YAML) with its shader, keywords, textures, numbers and colours, a
// .meta file's guid and texture import settings, and a shader's name. The
// layouts follow Unity's serializer as AssetRipper and UnityPy read it: the
// m_SavedProperties lists in the current form (`- _MainTex:`) and the older
// one (`- first: {name: _MainTex}` / `second:`).
package unity

import "core:strconv"
import "core:strings"

// A texture property: the texture asset by guid (empty for none), and the
// tiling and offset the material gives it.
Texture_Slot :: struct {
	name:    string,
	guid:    string,
	file_id: i64,
	scale:   [2]f32,
	offset:  [2]f32,
}

Material :: struct {
	name:           string,
	shader_guid:    string,
	shader_file_id: i64,
	keywords:       []string,
	textures:       []Texture_Slot,
	floats:         map[string]f32,
	colors:         map[string][4]f32,
	// stringTagMap: RenderType and the like.
	tags:           map[string]string,
	render_queue:   int,
}

// Reads the first Material document of a .mat. error says why it is not one:
// a binary-serialized asset or another kind of file.
read_material :: proc(text: string, allocator := context.allocator) -> (m: Material, error: string) {
	context.allocator = allocator
	if !strings.has_prefix(text, "%YAML") && !strings.contains(text[:min(len(text), 256)], "Material:") {
		return {}, "not a text-serialized Unity material (set Asset Serialization to Force Text)"
	}
	m.floats = make(map[string]f32)
	m.colors = make(map[string][4]f32)
	m.tags = make(map[string]string)
	m.render_queue = -1
	textures := make([dynamic]Texture_Slot)
	keywords := make([dynamic]string)

	Section :: enum {
		None,
		Textures,
		Floats,
		Colors,
		Keywords,
		Tags,
	}
	section := Section.None
	section_indent := 0
	in_material := false
	// The entry being read in a list section: its name, and for the old
	// layout whether "second:" has started.
	entry_name := ""
	old_layout := false
	slot: ^Texture_Slot

	lines := text
	for line in strings.split_lines_iterator(&lines) {
		if strings.has_prefix(line, "---") {
			if in_material {
				break
			}
			continue
		}
		trimmed := strings.trim_space(line)
		if !in_material {
			if trimmed == "Material:" {
				in_material = true
			}
			continue
		}
		if trimmed == "" {
			continue
		}
		indent := len(line) - len(strings.trim_left_space(line))
		item := strings.has_prefix(trimmed, "- ") || trimmed == "-"
		if section != .None && indent <= section_indent && !(item && indent == section_indent) {
			section = .None
			slot = nil
		}
		if section == .None {
			key, value := split_key(trimmed)
			switch key {
			case "m_Name":
				if indent <= 2 {
					m.name = strings.clone(unquote(value))
				}
			case "m_Shader":
				fields := inline_map(value)
				m.shader_guid = strings.clone(fields["guid"])
				m.shader_file_id, _ = strconv.parse_i64(fields["fileID"])
			case "m_ShaderKeywords":
				for k in strings.fields(unquote(value), context.temp_allocator) {
					append_unique(&keywords, k)
				}
			case "m_ValidKeywords", "m_InvalidKeywords":
				if value == "" {
					section, section_indent = .Keywords, indent
				}
			case "m_CustomRenderQueue":
				m.render_queue, _ = strconv.parse_int(value)
			case "stringTagMap":
				if value == "" {
					section, section_indent = .Tags, indent
				}
			case "m_TexEnvs":
				if value == "" {
					section, section_indent = .Textures, indent
				}
			case "m_Floats", "m_Ints":
				if value == "" {
					section, section_indent = .Floats, indent
				}
			case "m_Colors":
				if value == "" {
					section, section_indent = .Colors, indent
				}
			}
			continue
		}
		switch section {
		case .None:
		case .Keywords:
			if item {
				append_unique(&keywords, unquote(strings.trim_space(trimmed[1:])))
			}
		case .Tags:
			key, value := split_key(trimmed)
			m.tags[strings.clone(key)] = strings.clone(unquote(value))
		case .Textures, .Floats, .Colors:
			body := trimmed
			if item {
				body = strings.trim_space(trimmed[1:])
				entry_name, old_layout, slot = "", false, nil
				key, value := split_key(body)
				if key == "first" {
					old_layout = true
					if value != "" {
						// first: {name: _MainTex}
						entry_name = inline_map(value)["name"]
					}
					continue
				}
				entry_name = key
				if section == .Textures {
					append(&textures, Texture_Slot{name = strings.clone(key), scale = {1, 1}})
					slot = &textures[len(textures) - 1]
					continue
				}
				store_value(&m, section == .Colors, key, value)
				continue
			}
			key, value := split_key(body)
			if old_layout {
				switch key {
				case "name":
					entry_name = unquote(value)
					if section == .Textures {
						append(&textures, Texture_Slot{name = strings.clone(entry_name), scale = {1, 1}})
						slot = &textures[len(textures) - 1]
					}
					continue
				case "second":
					if section != .Textures && value != "" {
						store_value(&m, section == .Colors, entry_name, value)
					}
					continue
				}
			}
			if section == .Textures && slot != nil {
				switch key {
				case "m_Texture":
					fields := inline_map(value)
					slot.file_id, _ = strconv.parse_i64(fields["fileID"])
					if slot.file_id != 0 {
						slot.guid = strings.clone(fields["guid"])
					}
				case "m_Scale":
					fields := inline_map(value)
					slot.scale = {parse_f32(fields["x"], 1), parse_f32(fields["y"], 1)}
				case "m_Offset":
					fields := inline_map(value)
					slot.offset = {parse_f32(fields["x"], 0), parse_f32(fields["y"], 0)}
				}
			}
		}
	}
	if !in_material {
		return {}, "the file holds no Unity Material"
	}
	m.textures = textures[:]
	m.keywords = keywords[:]
	return m, ""
}

@(private)
store_value :: proc(m: ^Material, color: bool, key, value: string) {
	if key == "" || value == "" {
		return
	}
	if color {
		fields := inline_map(value)
		m.colors[strings.clone(key)] = {parse_f32(fields["r"], 0), parse_f32(fields["g"], 0), parse_f32(fields["b"], 0), parse_f32(fields["a"], 1)}
	} else {
		m.floats[strings.clone(key)] = parse_f32(value, 0)
	}
}

@(private)
append_unique :: proc(list: ^[dynamic]string, word: string) {
	if word == "" {
		return
	}
	for w in list {
		if w == word {
			return
		}
	}
	append(list, strings.clone(word))
}

// "key: value" split at the first ": " (or a trailing ':').
@(private)
split_key :: proc(s: string) -> (key, value: string) {
	if i := strings.index(s, ": "); i >= 0 {
		return strings.trim_space(s[:i]), strings.trim_space(s[i + 2:])
	}
	if strings.has_suffix(s, ":") {
		return s[:len(s) - 1], ""
	}
	return s, ""
}

@(private)
unquote :: proc(s: string) -> string {
	if len(s) >= 2 && (s[0] == '"' && s[len(s) - 1] == '"' || s[0] == '\'' && s[len(s) - 1] == '\'') {
		return s[1:len(s) - 1]
	}
	return s
}

// {fileID: 2800000, guid: 6d5..., type: 3} as a map of its fields.
@(private)
inline_map :: proc(s: string) -> map[string]string {
	out := make(map[string]string, 4, context.temp_allocator)
	body := strings.trim_space(s)
	body = strings.trim_prefix(body, "{")
	body = strings.trim_suffix(body, "}")
	for part in strings.split(body, ",", context.temp_allocator) {
		key, value := split_key(strings.trim_space(part))
		if key != "" {
			out[key] = unquote(value)
		}
	}
	return out
}

@(private)
parse_f32 :: proc(s: string, fallback: f32) -> f32 {
	v, ok := strconv.parse_f32(strings.trim_space(s))
	return ok ? v : fallback
}

// A .meta file's guid, "" when it has none.
read_guid :: proc(text: string) -> string {
	lines := text
	for line in strings.split_lines_iterator(&lines) {
		if strings.has_prefix(line, "guid:") {
			return strings.trim_space(line[5:])
		}
	}
	return ""
}

// What a texture's import settings say about its pixels.
Texture_Meta :: struct {
	guid:                  string,
	// textureType 1: imported as a normal map.
	normal_map:            bool,
	// sRGBTexture: colour data; off for masks and other data.
	srgb:                  bool,
	// flipGreenChannel (2022.1 on): the file is DirectX-style and Unity flips it.
	flip_green:            bool,
	alpha_is_transparency: bool,
}

read_texture_meta :: proc(text: string) -> Texture_Meta {
	t := Texture_Meta {
		srgb = true,
	}
	lines := text
	for line in strings.split_lines_iterator(&lines) {
		key, value := split_key(strings.trim_space(line))
		switch key {
		case "guid":
			if t.guid == "" {
				t.guid = value
			}
		case "textureType":
			t.normal_map = value == "1"
		case "sRGBTexture":
			t.srgb = value != "0"
		case "flipGreenChannel":
			t.flip_green = value == "1"
		case "alphaIsTransparency":
			t.alpha_is_transparency = value == "1"
		}
	}
	return t
}

// The name a .shader file declares (`Shader "Universal Render Pipeline/Lit"`),
// or a Shader Graph's path; "" when neither is found.
shader_name :: proc(text: string) -> string {
	if at := strings.index(text, "Shader \""); at >= 0 {
		rest := text[at + 8:]
		if end := strings.index_byte(rest, '"'); end >= 0 {
			return rest[:end]
		}
	}
	return ""
}

// Unity's own shaders by the reference a material holds: built-in shaders by
// fileID (guid 0000000000000000f000000000000000), package shaders by guid.
BUILTIN_SHADER_GUID :: "0000000000000000f000000000000000"

builtin_shader_name :: proc(guid: string, file_id: i64) -> string {
	if guid == BUILTIN_SHADER_GUID {
		switch file_id {
		case 46:
			return "Standard"
		case 45:
			return "Standard (Specular setup)"
		case 7:
			return "Legacy Shaders/Diffuse"
		case 3:
			return "Legacy Shaders/Bumped Diffuse"
		case 10:
			return "Legacy Shaders/Transparent/Diffuse"
		case 10750:
			return "Unlit/Texture"
		case 10752:
			return "Unlit/Transparent Cutout"
		case 10755:
			return "Unlit/Color"
		}
		return "Built-in shader"
	}
	switch guid {
	case "933532a4fcc9baf4fa0491de14d08ed7":
		return "Universal Render Pipeline/Lit"
	case "8d2bb70cbf9db8d4da26e15b26e74248":
		return "Universal Render Pipeline/Simple Lit"
	case "650dd9526735d5b46b79224bc6e94025":
		return "Universal Render Pipeline/Unlit"
	case "69c1f799e772cb6438f56c23efccb782":
		return "Universal Render Pipeline/Terrain/Lit"
	case "6e4ae4064600d784cac1e41a9e6f2e59":
		return "HDRP/Lit"
	case "c4edd00ff2db5b24391a4fcb1762e459":
		return "HDRP/Unlit"
	case "1be1b6f3d82be6b45b5e6b6a1e4d7a6f":
		return "HDRP/Decal"
	}
	return ""
}
