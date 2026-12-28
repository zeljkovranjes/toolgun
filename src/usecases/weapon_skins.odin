package usecases

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"

import weapon "../domain/weapon"
import "../formats/model"
import "../formats/texture"
import "../formats/vmdl"

// A weapon's other looks: its materials with a skin's images and colour, as
// they are previewed and as the bake writes them, a material group each.

Weapon_Skin :: struct {
	// The weapon's materials as the skin has them, those it changes, and the
	// images they link that are no file of the user's.
	materials: []model.Source_Material,
	changed:   []bool,
	made:      []model.Embedded_Texture,
	// Why it changes nothing; "" when it does.
	error:     string,
}

@(private)
weapon_skins_load :: proc(s: Services, session: ^Weapon_Session) {
	session.skins = make([]Weapon_Skin, len(session.setup.skins))
	for skin, i in session.setup.skins {
		session.skins[i] = weapon_skin_read(s, session, skin, i)
	}
}

// How many triangles of the weapon each material of the file covers, and the
// meshes that use it.
@(private = "file")
materials_used :: proc(session: ^Weapon_Session) -> (triangles: []int, meshes: [][dynamic]string) {
	triangles = make([]int, len(session.materials.materials), context.temp_allocator)
	meshes = make([][dynamic]string, len(triangles), context.temp_allocator)
	mesh := &session.asset.mesh
	for t in session.analysis.weapon_triangles {
		k := mesh.triangle_material != nil ? int(mesh.triangle_material[t]) : 0
		source := k >= 0 && k < len(session.source_of) ? session.source_of[k] : -1
		if source < 0 || source >= len(triangles) {
			continue
		}
		triangles[source] += 1
		if t < len(mesh.triangle_part) {
			if part := int(mesh.triangle_part[t]); part >= 0 && part < len(mesh.part_names) {
				known := false
				for name in meshes[source] {
					known ||= name == mesh.part_names[part]
				}
				if !known {
					if meshes[source] == nil {
						meshes[source] = make([dynamic]string, context.temp_allocator)
					}
					append(&meshes[source], mesh.part_names[part])
				}
			}
		}
	}
	return
}

@(private = "file")
color_link :: proc(m: ^model.Source_Material) -> ^string {
	if sg, ok := &m.specular_glossiness.?; ok && m.color_texture == "" {
		return &sg.diffuse_texture
	}
	return &m.color_texture
}

@(private = "file")
weapon_skin_read :: proc(s: Services, session: ^Weapon_Session, skin: weapon.Skin, index: int) -> (out: Weapon_Skin) {
	source := session.materials.materials
	out.materials = make([]model.Source_Material, len(source))
	copy(out.materials, source)
	out.changed = make([]bool, len(source))
	triangles, meshes := materials_used(session)
	fits := make([]bool, len(source), context.temp_allocator)
	largest := -1
	for m, i in source {
		fits[i] = triangles[i] > 0 && (skin.material == "" || strings.equal_fold(m.name, skin.material))
		if fits[i] && (largest < 0 || triangles[i] > triangles[largest]) {
			largest = i
		}
	}
	if largest < 0 {
		out.error = skin.material != "" ? fmt.aprintf("the weapon has no material '%s'", skin.material) : "the weapon has no materials"
		return
	}
	sets: [dynamic]weapon.Texture_Set
	switch {
	case skin.source == "":
		for fit, i in fits {
			out.changed[i] = fit
		}
	case s.files.kind(skin.source) == .Directory:
		images := make([dynamic]string, context.temp_allocator)
		files := make([dynamic]string, context.temp_allocator)
		list_files(s, skin.source, true, &files)
		for file in files {
			if weapon.is_image_file(file) {
				append(&images, file)
			}
		}
		sets = weapon.texture_sets_from_images(images[:], context.temp_allocator)
		needs := make([]weapon.Texture_Set_Need, len(source), context.temp_allocator)
		for &m, i in out.materials {
			if !fits[i] {
				continue
			}
			keys := make([dynamic]string, context.temp_allocator)
			append(&keys, m.name)
			if link := color_link(&m)^; link != "" {
				stem := weapon.image_stem(filepath.base(link))
				if _, set, ok := weapon.texture_map_of(stem); ok {
					stem = set
				}
				append(&keys, stem)
			}
			needs[i] = {keys[:], meshes[i][:], triangles[i]}
		}
		for match, i in weapon.match_texture_sets(needs, sets[:], weapon.safe_name(session.path), context.temp_allocator) {
			if fits[i] && match.set >= 0 {
				skin_take(&out.materials[i], sets[match.set].maps)
				out.changed[i] = true
			}
		}
		// Images named after nothing on the weapon: the one set there is.
		if !any_of(out.changed) && len(sets) == 1 && sets[0].maps[.Color] != "" {
			skin_take(&out.materials[largest], sets[0].maps)
			out.changed[largest] = true
		}
		if !any_of(out.changed) {
			out.error = len(images) == 0 ? "its folder has no images" : "no image in its folder is named after a material of the weapon"
			return
		}
	case s.files.kind(skin.source) == .File:
		if !weapon.is_image_file(skin.source) {
			out.error = "it is not an image or a folder of them"
			return
		}
		maps: [weapon.Texture_Map]string
		maps[.Color] = skin.source
		if _, _, named := weapon.texture_map_of(weapon.image_stem(skin.source)); named {
			// Its normal, roughness and the rest lie beside it.
			beside := make([dynamic]string, context.temp_allocator)
			images := make([dynamic]string, context.temp_allocator)
			list_files(s, filepath.dir(skin.source), false, &beside)
			for file in beside {
				if weapon.is_image_file(file) {
					append(&images, file)
				}
			}
			for set in weapon.texture_sets_from_images(images[:], context.temp_allocator) {
				if set.maps[.Color] != "" && s.files.same(set.maps[.Color], skin.source) {
					maps = set.maps
				}
			}
		}
		// The largest material, and those painted from the same image.
		own := color_link(&out.materials[largest])^
		for fit, i in fits {
			if fit && (i == largest || own != "" && color_link(&out.materials[i])^ == own) {
				out.changed[i] = true
			}
		}
		for changed, i in out.changed {
			if changed {
				skin_take(&out.materials[i], maps)
			}
		}
	case:
		out.error = fmt.aprintf("%s is not there", skin.source)
		return
	}
	if skin.tint == weapon.SKIN_WHITE {
		return
	}
	// The colour goes into the image: the preview and the game show the same.
	made := make([dynamic]model.Embedded_Texture)
	tinted := make(map[string]string, 4, context.temp_allocator)
	for changed, i in out.changed {
		if !changed {
			continue
		}
		m := &out.materials[i]
		link := color_link(m)
		if link^ == "" {
			// Worked on as the pixels of an image are, which are not linear.
			color := m.color_factor.? or_else [3]f32{1, 1, 1}
			for &v in color {
				v = vmdl.linear_to_srgb(clamp(v, 0, 1))
			}
			lift := skin_lift(max(color.r, color.g, color.b))
			for v, k in color {
				color[k] = vmdl.srgb_to_linear(min(v * lift, 1) * skin.tint[k])
			}
			m.color_factor = color
			continue
		}
		if done, has := tinted[link^]; has {
			link^ = done
			continue
		}
		data, ok := weapon_texture_bytes(s, session, link^)
		image: model.Image
		if ok {
			image, ok = texture.decode(data, link^, max(int), context.temp_allocator)
		}
		if !ok {
			out.error = fmt.aprintf("%s could not be read", filepath.base(link^))
			return
		}
		pixels := make([]u8, len(image.pixels), context.temp_allocator)
		copy(pixels, image.pixels)
		lift := skin_lift(skin_brightness(session, i, image))
		steps: [3][256]u8
		for &step, k in steps {
			for &v, value in step {
				v = u8(min(f32(value) * lift, 255) * skin.tint[k] + 0.5)
			}
		}
		for at := 0; at + 3 < len(pixels); at += 4 {
			for k in 0 ..< 3 {
				pixels[at + k] = steps[k][pixels[at + k]]
			}
		}
		image.pixels = pixels
		name := fmt.aprintf("skin%d_%d_color.png", index, i)
		append(&made, model.Embedded_Texture{name = name, data = texture.encode_png(image)})
		tinted[link^] = name
		link^ = name
	}
	out.made = made[:]
	return
}

// How bright the brighter quarter of a material's paint is, where the weapon
// shows it: an image is mostly unused.
@(private = "file")
skin_brightness :: proc(session: ^Weapon_Session, material: int, image: model.Image) -> f32 {
	mesh := &session.asset.mesh
	if mesh.corner_uvs == nil || image.width <= 0 || image.height <= 0 {
		return 1
	}
	seen: [256]int
	count := 0
	for t in session.analysis.weapon_triangles {
		k := mesh.triangle_material != nil ? int(mesh.triangle_material[t]) : 0
		if k < 0 || k >= len(session.source_of) || session.source_of[k] != material {
			continue
		}
		uv := (mesh.corner_uvs[t * 3] + mesh.corner_uvs[t * 3 + 1] + mesh.corner_uvs[t * 3 + 2]) / 3
		uv -= {math.floor(uv.x), math.floor(uv.y)}
		x, y := min(int(uv.x * f32(image.width)), image.width - 1), min(int(uv.y * f32(image.height)), image.height - 1)
		at := (y * image.width + x) * 4
		seen[max(image.pixels[at], image.pixels[at + 1], image.pixels[at + 2])] += 1
		count += 1
	}
	if count == 0 {
		return 1
	}
	level, left := 255, count / 4
	for level > 0 && left > seen[level] {
		left -= seen[level]
		level -= 1
	}
	return f32(level) / 255
}

// How much brighter paint is made before a colour goes over it: nothing
// shows on black.
@(private = "file")
skin_lift :: proc(bright: f32) -> f32 {
	return clamp(0.6 / max(bright, 0.01), 1, 6)
}

@(private = "file")
any_of :: proc(list: []bool) -> bool {
	for one in list {
		if one {
			return true
		}
	}
	return false
}

// A material with a set's images; what the set lacks it keeps, as they are
// painted for the same mesh.
@(private = "file")
skin_take :: proc(m: ^model.Source_Material, maps: [weapon.Texture_Map]string) {
	take :: proc(field: ^string, path: string) {
		if path != "" {
			field^ = strings.clone(path)
		}
	}
	take(&m.color_texture, maps[.Color])
	m.specular_glossiness = nil
	m.color_factor = nil
	take(&m.normal_texture, maps[.Normal])
	if maps[.Rough] != "" || maps[.Metal] != "" {
		m.metallic_roughness_texture, m.authored_pbr = "", false
	}
	take(&m.roughness_texture, maps[.Rough])
	take(&m.metalness_texture, maps[.Metal])
	take(&m.occlusion_texture, maps[.Occlusion])
	take(&m.emissive_texture, maps[.Emissive])
	take(&m.opacity_texture, maps[.Opacity])
	take(&m.metallic_roughness_texture, maps[.Packed])
}

// The bytes of an image a skin's material links.
@(private = "file")
skin_texture :: proc(s: Services, session: ^Weapon_Session, skin: ^Weapon_Skin, link: string) -> ([]byte, bool) {
	for e in skin.made {
		if e.name == link {
			return e.data, true
		}
	}
	return weapon_texture_bytes(s, session, link)
}

// The colour image of each scene material under a skin, as weapon_images has
// the weapon's own; one that is only a colour is a pixel of it.
weapon_skin_images :: proc(s: Services, session: ^Weapon_Session, skin: ^Weapon_Skin, own: []model.Image, allocator := context.allocator) -> []model.Image {
	images := make([]model.Image, len(own), allocator)
	copy(images, own)
	for source, k in session.source_of {
		if source < 0 || source >= len(skin.changed) || !skin.changed[source] || k >= len(images) {
			continue
		}
		m := &skin.materials[source]
		link := color_link(m)^
		if link == "" {
			color := m.color_factor.? or_else [3]f32{1, 1, 1}
			pixels := make([]u8, 4, allocator)
			for v, i in color {
				pixels[i] = u8(vmdl.linear_to_srgb(clamp(v, 0, 1)) * 255 + 0.5)
			}
			pixels[3] = 255
			images[k] = {width = 1, height = 1, pixels = pixels}
			continue
		}
		if data, ok := skin_texture(s, session, skin, link); ok {
			if image, decoded := texture.decode(data, link, allocator = allocator); decoded {
				images[k] = image
			}
		}
	}
	return images
}

// Writes each skin's materials into the weapon's folder. Returns the model's
// material groups; a skin that changes nothing is left out with a note.
@(private)
weapon_skins_bake :: proc(b: ^Bake) -> []vmdl.Weapon_Model_Skin {
	groups := make([dynamic]vmdl.Weapon_Model_Skin)
	for info, i in b.session.setup.skins {
		skin := &b.session.skins[i]
		if skin.error != "" {
			append(&b.result.notes, fmt.aprintf("The skin %s is left out: %s.", info.name, skin.error))
			continue
		}
		// Only what it changes, every image at hand under a name of its own.
		materials := make([dynamic]model.Source_Material, context.temp_allocator)
		which := make([dynamic]int, context.temp_allocator)
		images := make([dynamic]model.Embedded_Texture, context.temp_allocator)
		names := make(map[string]string, 8, context.temp_allocator)
		for changed, k in skin.changed {
			if !changed {
				continue
			}
			m := skin.materials[k]
			links := make([dynamic]^string, context.temp_allocator)
			append(&links, &m.color_texture, &m.normal_texture, &m.roughness_texture, &m.metalness_texture, &m.metallic_roughness_texture, &m.occlusion_texture, &m.emissive_texture, &m.opacity_texture)
			if sg, ok := &m.specular_glossiness.?; ok {
				append(&links, &sg.diffuse_texture, &sg.specular_glossiness_texture)
			}
			for link in links {
				if link^ == "" {
					continue
				}
				if name, has := names[link^]; has {
					link^ = name
					continue
				}
				data, ok := skin_texture(b.s, b.session, skin, link^)
				name := ""
				if ok {
					name = fmt.tprintf("s%d_%s", len(images), filepath.base(link^))
					append(&images, model.Embedded_Texture{name = name, data = data})
				}
				names[link^] = name
				link^ = name
			}
			append(&materials, m)
			append(&which, k)
		}
		folder := join({b.assets, b.folder, "materials", "skins", weapon.engine_sequence(info.name)})
		character := b.session.materials
		character.source_path, character.materials, character.embedded_textures = "", materials[:], images[:]
		written, error := export_materials(b.s, &character, folder, b.assets)
		if error != "" {
			append(&b.result.notes, fmt.aprintf("The skin %s is left out: %s", info.name, error))
			continue
		}
		remaps := make([dynamic]vmdl.Material_Remap)
		for k, vmat in written.vmats {
			if from, has := b.vmats[which[k]]; has && from != vmat {
				append(&remaps, vmdl.Material_Remap{from, vmat})
			}
		}
		for o in written.outputs {
			arm_put(&b.files, o.path, o.data)
		}
		append(&groups, vmdl.Weapon_Model_Skin{info.name, remaps[:]})
	}
	return groups[:]
}
