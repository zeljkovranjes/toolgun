package usecases

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import weapon "../domain/weapon"
import "../jsondoc"

// Materials whose colour texture cannot be found (generic names, links to
// another machine's folders) take the texture set beside the file that
// their names, their links' names, their meshes' names or the file's name
// point to (toolgun's extension of the library; see texture_sets.odin).
// The set's images are linked by absolute path, which the material export
// copies like any found texture.
weapon_match_texture_sets :: proc(s: Services, session: ^Weapon_Session) {
	materials := session.materials.materials
	if len(materials) == 0 || session.path == "" {
		return
	}
	folder := filepath.dir(session.path)
	parent := filepath.dir(folder)
	fbm := strings.concatenate({filepath.stem(session.path), ".fbm"}, context.temp_allocator)
	images := make([dynamic]string, context.temp_allocator)
	sidecars := make([dynamic]string, context.temp_allocator)
	seen := make(map[string]bool, 8, context.temp_allocator)
	for candidate, k in ([5]string{folder, join({folder, fbm}, context.temp_allocator), join({parent, fbm}, context.temp_allocator), join({folder, "textures"}, context.temp_allocator), join({parent, "textures"}, context.temp_allocator)}) {
		key := strings.to_lower(candidate, context.temp_allocator)
		if key in seen || s.files.kind(candidate) != .Directory {
			continue
		}
		seen[key] = true
		found := make([dynamic]string, context.temp_allocator)
		list_files_of(s, candidate, k != 0, &found)
		for f in found {
			if weapon.is_image_file(f) {
				append(&images, f)
			} else {
				switch strings.to_lower(filepath.ext(f), context.temp_allocator) {
				case ".vmat", ".mat", ".json", ".meta":
					append(&sidecars, f)
				}
			}
		}
	}
	if len(images) == 0 {
		return
	}
	found_link :: proc(s: Services, session: ^Weapon_Session, folder: string, images: []string, link: string) -> bool {
		if strings.trim_space(link) == "" {
			return false
		}
		decoded := strings.trim_space(link)
		for i in 0 ..< len(decoded) {
			if decoded[i] == '\\' {
				decoded = strings.concatenate({decoded[:i], "/", decoded[i + 1:]}, context.temp_allocator)
			}
		}
		for e in session.materials.embedded_textures {
			if strings.equal_fold(e.name, link) || strings.equal_fold(e.name, decoded) {
				return true
			}
		}
		direct := filepath.is_abs(decoded) ? decoded : join({folder, decoded}, context.temp_allocator)
		if s.files.kind(direct) == .File {
			return true
		}
		base := filepath.base(decoded)
		for i in images {
			if strings.equal_fold(filepath.base(i), base) {
				return true
			}
		}
		return false
	}
	// What each material needs: its keys and how many triangles use it.
	triangles := make([]int, len(materials), context.temp_allocator)
	meshes := make([][dynamic]string, len(materials), context.temp_allocator)
	mesh := session.asset.mesh
	for m, t in mesh.triangle_material {
		if int(m) < 0 || int(m) >= len(session.source_of) {
			continue
		}
		src := session.source_of[m]
		if src < 0 || src >= len(materials) {
			continue
		}
		triangles[src] += 1
		if t < len(mesh.triangle_part) {
			part := int(mesh.triangle_part[t])
			if part >= 0 && part < len(mesh.part_names) && !slice.contains(meshes[src][:], mesh.part_names[part]) {
				if meshes[src] == nil {
					meshes[src] = make([dynamic]string, context.temp_allocator)
				}
				append(&meshes[src], mesh.part_names[part])
			}
		}
	}
	needs := make([]weapon.Texture_Set_Need, len(materials), context.temp_allocator)
	dead := make([]bool, len(materials), context.temp_allocator)
	any_dead := false
	for m, i in materials {
		color := m.color_texture
		if sg, ok := m.specular_glossiness.?; ok && color == "" {
			color = sg.diffuse_texture
		}
		if found_link(s, session, folder, images[:], color) {
			continue
		}
		dead[i] = true
		any_dead = true
		keys := make([dynamic]string, context.temp_allocator)
		append(&keys, m.name)
		for link in ([]string{m.color_texture, m.normal_texture, m.roughness_texture, m.metalness_texture, m.metallic_roughness_texture}) {
			if link == "" {
				continue
			}
			stem := weapon.image_stem(filepath.base(strings.trim_space(link)))
			if b := strings.last_index_any(stem, "\\/"); b >= 0 {
				stem = stem[b + 1:]
			}
			if _, set, ok := weapon.texture_map_of(stem); ok {
				stem = set
			}
			append(&keys, stem)
		}
		needs[i] = {keys[:], meshes[i][:], triangles[i]}
	}
	if !any_dead {
		return
	}
	// The sets: material files beside the textures first, then images
	// grouped by name.
	sets := make([dynamic]weapon.Texture_Set, context.temp_allocator)
	guids := make(map[string]string, 16, context.temp_allocator)
	for f in sidecars {
		if strings.to_lower(filepath.ext(f), context.temp_allocator) != ".meta" {
			continue
		}
		image := f[:len(f) - len(".meta")]
		if !weapon.is_image_file(image) {
			continue
		}
		if text, ok := s.files.read_file(f, context.temp_allocator); ok {
			if g := strings.index(string(text), "guid:"); g >= 0 {
				guid := strings.trim_space(string(text)[g + 5:])
				if e := strings.index_any(guid, "\r\n "); e >= 0 {
					guid = guid[:e]
				}
				guids[guid] = image
			}
		}
	}
	for f in sidecars {
		data, ok := s.files.read_file(f, context.temp_allocator)
		if !ok {
			continue
		}
		stem := filepath.stem(filepath.base(f))
		set: weapon.Texture_Set
		listed := false
		switch strings.to_lower(filepath.ext(f), context.temp_allocator) {
		case ".vmat":
			set, listed = weapon.texture_set_from_vmat(stem, string(data), images[:], context.temp_allocator)
		case ".mat":
			set, listed = weapon.texture_set_from_unity_mat(stem, string(data), guids, context.temp_allocator)
		case ".json":
			value, _, parsed := jsondoc.parse(string(data), context.temp_allocator)
			if !parsed {
				continue
			}
			pairs := make([dynamic][2]string, context.temp_allocator)
			collect :: proc(v: jsondoc.Value, key: string, out: ^[dynamic][2]string) {
				#partial switch x in v {
				case string:
					append(out, [2]string{key, x})
				case jsondoc.Object:
					for m in x {
						collect(m.value, m.key, out)
					}
				case jsondoc.Array:
					for e in x {
						collect(e, key, out)
					}
				}
			}
			collect(value, "", &pairs)
			set, listed = weapon.texture_set_from_json_strings(stem, pairs[:], images[:], context.temp_allocator)
		}
		if listed {
			append(&sets, set)
		}
	}
	append(&sets, ..weapon.texture_sets_from_images(images[:], context.temp_allocator)[:])
	matched := weapon.match_texture_sets(needs, sets[:], weapon.safe_name(session.path), context.temp_allocator)
	for match, i in matched {
		set := match.set
		if !dead[i] || set < 0 {
			continue
		}
		m := &session.materials.materials[i]
		maps := sets[set].maps
		m.color_texture = strings.clone(maps[.Color])
		m.normal_texture = strings.clone(maps[.Normal])
		m.roughness_texture = strings.clone(maps[.Rough])
		m.metalness_texture = strings.clone(maps[.Metal])
		m.occlusion_texture = strings.clone(maps[.Occlusion])
		m.emissive_texture = strings.clone(maps[.Emissive])
		m.opacity_texture = strings.clone(maps[.Opacity])
		m.metallic_roughness_texture = ""
		m.specular_glossiness = nil
		if packed := maps[.Packed]; packed != "" {
			// glTF's order: occlusion in R, roughness in G, metalness in B.
			m.metallic_roughness_texture = strings.clone(packed)
			if m.occlusion_texture == "" {
				m.occlusion_texture = strings.clone(packed)
			}
		}
		if m.emissive_texture != "" && m.emissive_factor == {} {
			m.emissive_factor = {1, 1, 1}
		}
		m.authored_pbr = false
		append(&session.asset.notes, fmt.aprintf("Material '%s' links no texture found here; it takes the texture set '%s' (%s), %s.", m.name, sets[set].name, filepath.base(maps[.Color]), match.reason))
	}
}

// Every file under folder (recursively when deep), sorted.
@(private = "file")
list_files_of :: proc(s: Services, folder: string, deep: bool, out: ^[dynamic]string) {
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return
	}
	names := make([]string, len(entries), context.temp_allocator)
	for e, i in entries {
		names[i] = e.name
	}
	slice.sort(names)
	for name in names {
		path := join({folder, name}, context.temp_allocator)
		#partial switch s.files.kind(path) {
		case .File:
			append(out, path)
		case .Directory:
			if deep {
				list_files_of(s, path, true, out)
			}
		}
	}
}
