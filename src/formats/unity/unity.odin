// Unity's text assets as a material converter reads them: a .meta file's
// guid and texture import settings, a shader's name and Unity's own shaders
// by reference. A material (.mat) is read from its YAML tree
// (material_tree.odin), every layout Unity has written.
package unity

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
	// textureType 8.
	sprite:                bool,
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
			t.normal_map, t.sprite = value == "1", value == "8"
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

// The colour space ProjectSettings.asset (text) sets: m_ActiveColorSpace 1
// is linear, 0 gamma; found is false without the key (a binary file).
read_color_space :: proc(text: string) -> (linear: bool, found: bool) {
	at := strings.index(text, "m_ActiveColorSpace:")
	if at < 0 {
		return false, false
	}
	rest := strings.trim_left_space(text[at + len("m_ActiveColorSpace:"):])
	return strings.has_prefix(rest, "1"), true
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
		case 103:
			return "Skybox/Cubemap"
		case 104:
			return "Skybox/6 Sided"
		case 106:
			return "Skybox/Procedural"
		case 108:
			return "Skybox/Panoramic"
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
