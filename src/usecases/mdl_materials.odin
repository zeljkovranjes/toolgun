package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import "../formats/model"
import "../formats/texture"
import "../formats/vmdl"
import "../keyvalues"

@(private = "file")
MDL_Maps :: struct {
	files:    File_System,
	root:     string,
	listings: map[string][]Entry,
	images:   map[string]int,
	embedded: [dynamic]model.Embedded_Texture,
	notes:    [dynamic]string,
	scratch:  virtual.Arena,
}

// Source paths are relative to materials/, not to the VMT. Resolve each
// component through the listing even on an exact match: neither a folder
// nor the file itself may be a link out of this addon.
@(private = "file")
mdl_asset :: proc(m: ^MDL_Maps, root, path: string, ext := "") -> string {
	name := slashes(path)
	if root == "" || len(name) > 4096 || strings.has_prefix(name, "/") || strings.contains_any(name, ":%\x00\r\n") {
		return ""
	}
	if len(name) >= 10 && strings.equal_fold(name[:10], "materials/") {
		name = name[10:]
	}
	if ext != "" {
		if name == "" || strings.has_suffix(name, "/") {
			return ""
		}
		if !strings.equal_fold(filepath.ext(name), ext) {
			name = strings.concatenate({name, ext}, context.temp_allocator)
		}
	}
	at := root
	for part in strings.split_iterator(&name, "/") {
		if part == "" || part == "." {
			continue
		}
		if strings.has_suffix(part, ".") || strings.has_suffix(part, " ") {
			return ""
		}
		entries, known := m.listings[at]
		if !known {
			entries, _ = m.files.list_directory(at, context.temp_allocator)
			m.listings[at] = entries
		}
		kind := ext != "" && name == "" ? Entry_Kind.File : Entry_Kind.Directory
		match := ""
		for e in entries {
			if !e.link && e.kind == kind && strings.equal_fold(e.name, part) {
				match = e.name
				if part == e.name {
					break
				}
			}
		}
		if match == "" {
			return ""
		}
		at = join({at, match}, context.temp_allocator)
	}
	return at
}

@(private = "file")
mdl_map :: proc(m: ^MDL_Maps, reference: string) -> int {
	if reference == "" {
		return -1
	}
	path := mdl_asset(m, m.root, reference, ".vtf")
	if path == "" {
		append(&m.notes, fmt.aprintf("Cannot find VTF '%s' in the addon's materials folder.", reference))
		return -1
	}
	if i, found := m.images[path]; found {
		return i
	}
	// Keep just the PNG, shared by rig export and the preview. Release the
	// compressed input, pixels and PNG encoder's work space between images.
	context.temp_allocator = virtual.arena_allocator(&m.scratch)
	defer virtual.arena_free_all(&m.scratch)
	data, size, read := m.files.read_from(path, 0, 384 << 20, context.temp_allocator)
	img: model.Image
	ok := false
	if read && size == i64(len(data)) {
		img, ok = texture.decode_vtf(data, context.temp_allocator)
	}
	if !ok {
		append(&m.notes, fmt.aprintf("Cannot decode VTF '%s'.", reference))
		m.images[path] = -1
		return -1
	}
	rel := slashes(path[len(m.root) + 1:])
	name := strings.concatenate({rel[:len(rel) - 4], ".png"})
	index := len(m.embedded)
	append(&m.embedded, model.Embedded_Texture{name = name, data = texture.encode_png(img, fast = true)})
	m.images[path] = index
	return index
}

@(private = "file")
mdl_shader :: proc(m: ^MDL_Maps, dirs: []string, name: string) -> (keyvalues.Node, bool) {
	for dir in dirs {
		path := mdl_asset(m, dir, name, ".vmt")
		if path == "" {
			continue
		}
		data, size, ok := m.files.read_from(path, 0, 256 << 10, context.temp_allocator)
		// VMT backslashes separate folders; the Steam KeyValues reader
		// would treat them as escapes. Bound its recursive block parser.
		text := strings.trim_prefix(string(data), "\uFEFF")
		if ok && size == i64(len(data)) && strings.count(text, "{") <= 128 {
			root, parsed := keyvalues.parse(slashes(text), context.temp_allocator)
			if parsed && len(root.children) == 1 {
				return root.children[0], true
			}
		}
		append(&m.notes, fmt.aprintf("Cannot read VMT '%s'.", path))
		return {}, false
	}
	append(&m.notes, fmt.aprintf("Cannot find VMT for material '%s' in the addon.", name))
	return {}, false
}

@(private = "file")
mdl_value :: proc(shader: keyvalues.Node, key: string) -> string {
	node, _ := keyvalues.find(shader, key)
	return strings.trim_space(node.value)
}

@(private = "file")
mdl_number :: proc(shader: keyvalues.Node, key: string, fallback: f32 = 0) -> f32 {
	text := mdl_value(shader, key)
	if text == "" {
		return fallback
	}
	if strings.equal_fold(text, "true") {
		return 1
	}
	v, ok := strconv.parse_f32(text)
	return ok && v - v == 0 ? clamp(v, 0, 1) : fallback
}

// The MDL's material table is shared by all body parts and skins. A VMT
// names its own maps, which need not share the material's name.
mdl_materials :: proc(s: Services, path: string, folders: []string, scene: ^model.Scene) -> (materials: []model.Source_Material, embedded: []model.Embedded_Texture, notes: []string) {
	m := MDL_Maps {
		files = s.files,
		listings = make(map[string][]Entry, context.temp_allocator),
		images = make(map[string]int, context.temp_allocator),
	}
	materials = make([]model.Source_Material, len(scene.materials))
	for &mat, i in scene.materials {
		mat = {name = mat.name, base_color = {1, 1, 1, 1}, texture = -1, alpha_cutoff = 0.5}
		materials[i] = model.SOURCE_MATERIAL_DEFAULT
		materials[i].name = mat.name
		materials[i].metallic_factor = 0
	}
	if len(materials) == 0 {
		return
	}
	addon := filepath.dir(path)
	for dir := addon; dir != filepath.dir(dir); dir = filepath.dir(dir) {
		if strings.equal_fold(filepath.base(dir), "models") {
			addon = filepath.dir(dir)
			break
		}
	}
	m.root = mdl_asset(&m, addon, "materials")
	if m.root == "" {
		append(&m.notes, fmt.aprintf("Cannot open the materials folder for '%s'.", path))
		return materials, nil, m.notes[:]
	}
	if virtual.arena_init_growing(&m.scratch) != nil {
		append(&m.notes, "Out of memory importing Source textures.")
		return materials, nil, m.notes[:]
	}
	defer virtual.arena_destroy(&m.scratch)
	dirs := make([dynamic]string, context.temp_allocator)
	for folder in folders {
		if dir := mdl_asset(&m, m.root, folder); dir != "" {
			append(&dirs, dir)
		}
	}
	if len(folders) == 0 {
		append(&dirs, m.root)
	}
	previews := make(map[int]int, context.temp_allocator)
	textures := make([dynamic]model.Texture_Source)
	for &mat, i in scene.materials {
		shader, found := mdl_shader(&m, dirs[:], mat.name)
		if !found {
			continue
		}
		source := &materials[i]
		// Explicit dielectric inputs keep the rig exporter from guessing
		// alpha tests (e.g. on opaque hair) or replacing the VMT's maps.
		source.authored_pbr = true
		source.emissive_factor = {}
		source.unlit = strings.equal_fold(shader.key, "UnlitGeneric")
		source.double_sided = mdl_number(shader, "$nocull") != 0
		source.opacity_factor = mdl_number(shader, "$alpha", 1)
		source.alpha_test = mdl_number(shader, "$alphatest") != 0
		source.translucent = !source.alpha_test && (mdl_number(shader, "$translucent") != 0 || source.opacity_factor < 1)
		source.alpha_cutoff = mdl_number(shader, "$alphatestreference", 0.5)
		mat.double_sided = source.double_sided
		mat.alpha = source.alpha_test ? .Mask : source.translucent ? .Blend : .Opaque
		mat.alpha_cutoff = source.alpha_cutoff
		mat.base_color.a = source.opacity_factor
		for key in ([?]string{"$color", "$color2"}) {
			text := mdl_value(shader, key)
			if text == "" {
				continue
			}
			fields := strings.fields(strings.trim(text, "[]{}"), context.temp_allocator)
			if len(fields) == 3 {
				for field, k in fields {
					if x, ok := strconv.parse_f32(field); ok && x - x == 0 {
						// Source writes colours as they are seen, not linear.
						mat.base_color[k] *= vmdl.srgb_to_linear(clamp(text[0] == '{' ? x / 255 : x, 0, 1))
					}
				}
				source.color_factor = mat.base_color.rgb
			}
		}
		color := mdl_value(shader, "$basetexture")
		if color == "" {color = mdl_value(shader, "$iris")}
		if index := mdl_map(&m, color); index >= 0 {
			image := m.embedded[index]
			source.color_texture = image.name
			if index not_in previews {
				previews[index] = len(textures)
				append(&textures, model.Texture_Source{path = image.name, data = image.data})
			}
			mat.texture = previews[index]
		}
		if index := mdl_map(&m, mdl_value(shader, "$bumpmap")); index >= 0 {
			source.normal_texture = m.embedded[index].name
		}
		if index := mdl_map(&m, mdl_value(shader, "$ambientoccltexture")); index >= 0 {
			source.occlusion_texture = m.embedded[index].name
		}
	}
	scene.textures = textures[:]
	return materials, m.embedded[:], m.notes[:]
}
