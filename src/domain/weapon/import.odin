package weapon

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strconv"
import "core:strings"

import "../../formats/model"

// A file's axes and units carried into s&box model space (inches, +Z up):
// its up axis becomes +Z, its coordinate (right) axis +X and its front axis
// -Y, as ModelDoc imports a Y-up file (SpaceConversion). v_sbox = m * v_file * scale.
Space :: struct {
	m:     matrix[3, 3]f32,
	scale: f32,
}

CM_TO_INCH :: f32(1.0 / 2.54)

// The space for a file's axis record; a malformed one (two axes alike) is
// taken as FBX's default, Y up, Z front, X right.
space_of :: proc(up, up_sign, front, front_sign, coord, coord_sign: int, scale: f32) -> Space {
	u, f, c := up, front, coord
	if u == f || u == c || f == c || u < 0 || u > 2 || f < 0 || f > 2 || c < 0 || c > 2 {
		u, f, c = 1, 2, 0
	}
	s := Space{scale = scale}
	// Row r of the row-vector basis is file axis r; column k the s&box axis.
	s.m[0, c] = coord_sign >= 0 ? 1 : -1
	s.m[1, f] = front_sign >= 0 ? -1 : 1
	s.m[2, u] = up_sign >= 0 ? 1 : -1
	return s
}

// glTF: Y up, facing +Z; its metres reach centimetres through the
// skeleton's unit, as every reader's scene states it.
space_gltf :: proc() -> Space {
	return space_of(1, 1, 2, 1, 0, 1, CM_TO_INCH)
}

space_point :: proc "contextless" (s: Space, v: Vec3) -> Vec3 {
	return s.m * v * s.scale
}

space_direction :: proc "contextless" (s: Space, v: Vec3) -> Vec3 {
	return s.m * v
}

// A rotation re-expressed in s&box axes: m R m^T, a proper rotation even
// when the file's axes are mirrored.
space_rotation :: proc "contextless" (s: Space, q: Quat) -> Quat {
	r := linalg.matrix3_from_quaternion_f32(quaternion(w = q.w, x = q.x, y = q.y, z = q.z))
	out := s.m * r * linalg.transpose(s.m)
	c := linalg.quaternion_from_matrix3_f32(out)
	return q_normalize(quat(imag(c), jmag(c), kmag(c), real(c)))
}

space_xform :: proc "contextless" (s: Space, x: XForm) -> XForm {
	return {space_point(s, x.pos), space_rotation(s, x.rot)}
}

// A file name made into an asset name (WeaponLoader.SafeName): lower case,
// letters and digits, generic stems ("scene.gltf") named after their folder.
safe_name :: proc(path: string, allocator := context.allocator) -> string {
	GENERIC :: [?]string{"scene", "model", "untitled", "export", "mesh", "object", "default", "main", "weapon", "gun", "asset", "file", "source"}
	file := file_name_of(path)
	stem := file
	if dot := strings.last_index_byte(file, '.'); dot > 0 {
		stem = file[:dot]
	}
	raw := strings.to_lower(stem, context.temp_allocator)
	for g in GENERIC {
		if raw == g {
			folder := file_name_of(strings.trim_right(path[:len(path) - len(file)], "/\\"))
			if folder != "" {
				raw = strings.to_lower(folder, context.temp_allocator)
			}
			break
		}
	}
	b := strings.builder_make(context.temp_allocator)
	for c in raw {
		strings.write_rune(&b, unicode_letter_or_digit_rune(c) ? c : '_')
	}
	name := strings.trim(strings.to_string(b), "_")
	for strings.contains(name, "__") {
		name, _ = strings.replace_all(name, "__", "_", context.temp_allocator)
	}
	if name == "" {
		name = "weapon"
	}
	if name[0] >= '0' && name[0] <= '9' {
		name = strings.concatenate({"w_", name}, context.temp_allocator)
	}
	if len(name) > 48 {
		name = name[:48]
	}
	return strings.clone(name, allocator)
}

@(private = "file")
unicode_letter_or_digit_rune :: proc(c: rune) -> bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c > 127
}

SAMPLE_FPS :: f32(30)
MAX_TRIANGLES :: 600_000

// One file read by a format reader, ready to become a weapon.
Scene_Input :: struct {
	name:      string,
	kind:      Source_Kind,
	path:      string,
	scene:     model.Scene,
	clips:     []model.Clip,
	space:     Space,
	// The file's materials, one per scene material (resolved by the caller).
	materials: []Material_Info,
	// Cameras kept as bones, in their bone's frame and the file's axes.
	cameras:   []Scene_Camera,
}

Scene_Camera :: struct {
	name: string,
	look: Vec3,
	up:   Vec3,
	fov:  f32,
}

// Which meshes are a coarser copy of another for a distance, by name
// (bolt_lod1 beside bolt_lod0, or beside a plain bolt): drawn with it they
// lie in the same place. The finest of each stays, whatever its number.
coarser_copies :: proc(names: []string, allocator := context.allocator) -> []bool {
	level_of :: proc(name: string) -> (base: string, level: int) {
		lower := strings.to_lower(name, context.temp_allocator)
		end := len(lower)
		for end > 0 && lower[end - 1] >= '0' && lower[end - 1] <= '9' {
			end -= 1
		}
		digits := lower[end:]
		stem := strings.trim_right(lower[:end], "_-. ")
		if digits == "" || !strings.has_suffix(stem, "lod") {
			return lower, -1
		}
		cut := strings.trim_right(stem[:len(stem) - 3], "_-. ")
		// "Explod3" is no level of "Exp"; "LOD1" alone is one of the whole.
		if cut != "" && len(cut) == len(stem) - 3 && lower[len(cut) - 1] >= 'a' && lower[len(cut) - 1] <= 'z' && name[len(cut)] != 'L' {
			return lower, -1
		}
		level, _ = strconv.parse_int(digits, 10)
		return cut, level
	}
	// The lowest level of each, and which also come without a number. An
	// unnamed mesh is nothing's finest, and level 0 is no copy.
	finest := make(map[string]int, len(names), context.temp_allocator)
	plain := make(map[string]bool, len(names), context.temp_allocator)
	for name in names {
		base, level := level_of(name)
		if level < 0 {
			plain[base] = base != ""
		} else if known, has := finest[base]; !has || level < known {
			finest[base] = level
		}
	}
	out := make([]bool, len(names), allocator)
	for name, i in names {
		base, level := level_of(name)
		out[i] = level > 0 && (plain[base] || level > finest[base])
	}
	return out
}

// A weapon in s&box model space from a reader's scene: the skeleton and
// clips carried into inches and +Z up (clips resampled at 30 fps), every
// vertex where its strongest bone places it at rest, per-corner normals and
// UVs, triangles named by their mesh and marked with their material.
asset_from_scene :: proc(input: Scene_Input, allocator := context.allocator) -> (asset: Weapon_Asset, error: string) {
	context.allocator = allocator
	sp := input.space
	file := input.scene.skeleton
	unit := file.unit_meters > 0 ? file.unit_meters * 100 : 1
	defs := make([dynamic]Bone_Def, 0, max(1, len(file.bones)), context.temp_allocator)
	parents := make([]int, len(file.bones), context.temp_allocator)
	for rest, i in scene_rest_locals(file, sp, unit, context.temp_allocator) {
		b := file.bones[i]
		parents[i] = b.parent
		append(&defs, Bone_Def{b.name, b.parent >= 0 ? file.bones[b.parent].name : "", rest})
	}
	static := len(defs) == 0
	if static {
		append(&defs, Bone_Def{"root", "", XFORM_IDENTITY})
	}
	asset.skeleton, error = skeleton_create(defs[:])
	if error != "" {
		return
	}
	asset.name = strings.clone(input.name)
	asset.kind = input.kind
	asset.source_path = strings.clone(input.path)
	asset.notes = make([dynamic]string)
	asset.camera_views = make(map[string]Source_Camera)
	if static {
		append(&asset.notes, "No skeleton in the file; the weapon is imported as a static prop.")
	}
	// The file's bone order onto the sorted skeleton.
	map_bone := make([]int, len(file.bones), context.temp_allocator)
	for b, i in file.bones {
		map_bone[i] = index_of(asset.skeleton, b.name)
	}
	for c in input.cameras {
		if index_of(asset.skeleton, c.name) >= 0 {
			asset.camera_views[strings.clone(c.name)] = {normalize(space_direction(sp, c.look)), normalize(space_direction(sp, c.up)), c.fov}
		}
	}
	asset.clips = make([]Clip, len(input.clips))
	for c, k in input.clips {
		asset.clips[k] = clip_resampled(c, map_bone, len(asset.skeleton.bones), unit, sp, parents)
	}
	// Geometry.
	positions := make([dynamic]Vec3)
	vertex_bone := make([dynamic]i32)
	joints := make([dynamic][4]i32)
	weights := make([dynamic][4]f32)
	indices := make([dynamic]i32)
	triangle_part := make([dynamic]i32)
	part_names := make([dynamic]string)
	normals := make([dynamic]Vec3)
	uvs := make([dynamic]Vec2)
	triangle_material := make([dynamic]i32)
	materials := make([dynamic]Material_Info)
	append(&materials, ..input.materials)
	default_material := -1
	any_normals, missing_normals, any_uvs, skinned := false, false, false, false
	names := make([]string, len(input.scene.meshes), context.temp_allocator)
	for m, i in input.scene.meshes {
		names[i] = m.name
	}
	coarser := coarser_copies(names, context.temp_allocator)
	dropped := 0
	for m, i in input.scene.meshes {
		if coarser[i] {
			dropped += 1
			continue
		}
		base := i32(len(positions))
		source := len(m.bind_positions) == len(m.positions) ? m.bind_positions : m.positions
		for p, v in source {
			append(&positions, space_point(sp, p * unit))
			bone := i32(0)
			j: [4]i32
			w: [4]f32 = {1, 0, 0, 0}
			if len(m.joints) > v && !static {
				for k in 0 ..< 4 {
					jk := int(m.joints[v][k])
					j[k] = jk < len(map_bone) && map_bone[jk] >= 0 ? i32(map_bone[jk]) : 0
				}
				w = m.weights[v]
				bone = j[0]
				if w[1] > 0 {
					skinned = true
				}
			}
			append(&vertex_bone, bone)
			append(&joints, j)
			append(&weights, w)
		}
		part := i32(len(part_names))
		append(&part_names, strings.clone(m.name))
		if len(m.normals) == len(m.positions) {
			any_normals = true
		} else {
			missing_normals = true
		}
		if len(m.uvs) == len(m.positions) {
			any_uvs = true
		}
		for p in m.parts {
			material := p.material
			if material < 0 || material >= len(input.materials) {
				if default_material < 0 {
					default_material = len(materials)
					append(&materials, MATERIAL_DEFAULT)
				}
				material = default_material
			}
			for t := p.first; t + 2 < p.first + p.count; t += 3 {
				for k in 0 ..< 3 {
					v := m.indices[t + k]
					append(&indices, base + i32(v))
					append(&normals, len(m.normals) == len(m.positions) ? normalize_or_nan(space_direction(sp, m.normals[v])) : Vec3{math.nan_f32(), 0, 0})
					append(&uvs, len(m.uvs) == len(m.positions) ? m.uvs[v] : Vec2{})
				}
				append(&triangle_part, part)
				append(&triangle_material, i32(material))
			}
		}
		if len(indices) / 3 > MAX_TRIANGLES {
			return {}, "The model has more than 600,000 triangles; decimate it before importing."
		}
	}
	if len(indices) == 0 {
		return {}, "The file contains no mesh geometry."
	}
	if dropped > 0 {
		append(&asset.notes, fmt.aprintf("%d coarser level%s of detail left out; the finest is used.", dropped, dropped == 1 ? "" : "s"))
	}
	if len(materials) == 0 {
		append(&materials, MATERIAL_DEFAULT)
	}
	mesh := Tri_Mesh {
		positions         = positions[:],
		indices           = indices[:],
		vertex_bone       = vertex_bone[:],
		triangle_part     = triangle_part[:],
		part_names        = part_names[:],
		corner_uvs        = any_uvs ? uvs[:] : nil,
		triangle_material = triangle_material[:],
		materials         = materials[:],
		joints            = joints[:],
		weights           = weights[:],
	}
	_ = skinned
	mesh.bounds = mesh_bounds(mesh.positions)
	if any_normals {
		mesh.corner_normals = normals[:]
		if missing_normals || has_nan(normals[:]) {
			smooth := ensure_normals(Tri_Mesh{positions = mesh.positions, indices = mesh.indices}, allocator = context.temp_allocator)
			for &n, c in mesh.corner_normals {
				if math.is_nan(n.x) {
					n = smooth[c]
				}
			}
		}
	}
	asset.mesh = mesh
	return asset, ""
}

// A reader's skeleton's rest locals carried into s&box model space, scale
// free: each ancestor's scale baked into the translations.
scene_rest_locals :: proc(file: model.Skeleton, sp: Space, unit: f32, allocator := context.allocator) -> []XForm {
	out := make([]XForm, len(file.bones), allocator)
	acc := make([]Vec3, len(file.bones), context.temp_allocator)
	for b, i in file.bones {
		parent_scale := b.parent >= 0 ? acc[b.parent] : Vec3{1, 1, 1}
		own := b.rest.scale == {} ? Vec3{1, 1, 1} : b.rest.scale
		acc[i] = parent_scale * own
		rest := XForm{b.rest.translation * parent_scale * unit, quat(imag(b.rest.rotation), jmag(b.rest.rotation), kmag(b.rest.rotation), real(b.rest.rotation))}
		rest.rot = q_normalize(rest.rot)
		out[i] = space_xform(sp, rest)
	}
	return out
}

@(private = "file")
normalize_or_nan :: proc "contextless" (v: Vec3) -> Vec3 {
	l := length(v)
	return l > 1e-12 ? v / l : Vec3{math.nan_f32(), 0, 0}
}

@(private = "file")
has_nan :: proc "contextless" (list: []Vec3) -> bool {
	for n in list {
		if math.is_nan(n.x) {
			return true
		}
	}
	return false
}

// A reader's clip on the converted skeleton, resampled at 30 fps as the
// library's importers sample (bones the clip lacks hold their rest). Bones
// carry no scale: an ancestor's scale (an armature exported at 100) is
// baked into its children's translations. parents are the file's bones'.
clip_resampled :: proc(c: model.Clip, map_bone: []int, bones: int, unit: f32, sp: Space, parents: []int = nil, allocator := context.allocator) -> Clip {
	context.allocator = allocator
	src_frames := max(c.frames, 1)
	fps := c.fps > 0 ? c.fps : SAMPLE_FPS
	seconds := f32(src_frames - 1) / fps
	n := max(1, int(math.round(seconds * SAMPLE_FPS)) + 1)
	out := Clip{name = strings.clone(c.name == "" ? "clip" : c.name), fps = SAMPLE_FPS, native_fps = fps, bones = bones, frames = make([]XForm, n * bones)}
	// Each source frame's accumulated scale per bone.
	scaled := len(c.scales) == len(c.translations) && len(parents) >= c.bone_count
	acc: []Vec3
	if scaled {
		acc = make([]Vec3, src_frames * c.bone_count, context.temp_allocator)
		any := false
		for f in 0 ..< c.frames {
			for b in 0 ..< c.bone_count {
				s := c.scales[f * c.bone_count + b]
				if s == {} {
					s = {1, 1, 1}
				}
				p := parents[b]
				acc[f * c.bone_count + b] = (p >= 0 && p < c.bone_count ? acc[f * c.bone_count + p] : Vec3{1, 1, 1}) * s
				any ||= abs(s.x - 1) > 1e-4 || abs(s.y - 1) > 1e-4 || abs(s.z - 1) > 1e-4
			}
		}
		scaled = any
	}
	local :: proc(c: model.Clip, f, b: int, unit: f32, acc: []Vec3, parents: []int) -> XForm {
		r := c.rotations[f * c.bone_count + b]
		t := c.translations[f * c.bone_count + b]
		if acc != nil && parents[b] >= 0 && parents[b] < c.bone_count {
			t *= acc[f * c.bone_count + parents[b]]
		}
		return {t * unit, q_normalize(quat(imag(r), jmag(r), kmag(r), real(r)))}
	}
	for f in 0 ..< n {
		t := n > 1 ? f32(f) / SAMPLE_FPS * fps : 0
		f0 := clamp(int(math.floor(t)), 0, src_frames - 1)
		f1 := min(f0 + 1, src_frames - 1)
		u := clamp(t - f32(f0), 0, 1)
		for b in 0 ..< c.bone_count {
			target := b < len(map_bone) ? map_bone[b] : -1
			if target < 0 {
				continue
			}
			a := local(c, f0, b, unit, scaled ? acc : nil, parents)
			x := a
			if f1 != f0 && u > 1e-5 {
				z := local(c, f1, b, unit, scaled ? acc : nil, parents)
				x = {lerp3(a.pos, z.pos, u), slerp(a.rot, z.rot, u)}
			}
			out.frames[f * bones + target] = space_xform(sp, x)
		}
	}
	align_quaternion_signs(&out)
	return out
}

@(private = "file")
lerp3 :: proc "contextless" (a, b: Vec3, t: f32) -> Vec3 {
	return a + (b - a) * t
}

// Consecutive frames' rotations on the same hemisphere, so interpolation
// never spins the long way (QuaternionContinuity.AlignFrames).
align_quaternion_signs :: proc(c: ^Clip) {
	n := frame_count(c^)
	for f in 1 ..< n {
		for b in 0 ..< c.bones {
			prev := c.frames[(f - 1) * c.bones + b].rot
			cur := &c.frames[f * c.bones + b].rot
			if prev.x * cur.x + prev.y * cur.y + prev.z * cur.z + prev.w * cur.w < 0 {
				cur^ = quat(-cur.x, -cur.y, -cur.z, -cur.w)
			}
		}
	}
}

// ---- material fallbacks (MaterialFallbacks) ----

// No texture and a flat default grey or white: what exporters write when
// nothing was set.
material_is_blank :: proc "contextless" (m: Material_Info) -> bool {
	if texture_valid(m.base_color_texture) {
		return false
	}
	c := m.base_color
	grey := abs(c.x - c.y) < 0.02 && abs(c.y - c.z) < 0.02
	return grey && (abs(c.x - 0.8) < 0.05 || abs(c.x - 0.64) < 0.05 || c.x > 0.97 || abs(c.x - 0.5) < 0.02)
}

@(private = "file")
Palette_Entry :: struct {
	words:     []string,
	color:     Vec4,
	roughness: f32,
	metalness: f32,
}

@(private = "file")
PALETTE := []Palette_Entry {
	{{"wood", "wooden", "stock", "handguard", "furniture", "walnut"}, {0.42, 0.26, 0.14, 1}, 0.7, 0},
	{{"gold", "brass", "bullet", "bullets", "shell", "casing", "round", "rounds", "cartridge"}, {0.78, 0.6, 0.28, 1}, 0.35, 1},
	{{"copper"}, {0.72, 0.45, 0.3, 1}, 0.35, 1},
	{{"darkermetal", "darkmetal", "black", "blackmetal", "gunmetal", "blued", "muzzle", "barrel", "suppressor", "silencer"}, {0.1, 0.1, 0.11, 1}, 0.45, 0.8},
	{{"metal", "steel", "iron", "chrome", "silver", "slide", "receiver", "frame", "bolt"}, {0.32, 0.33, 0.35, 1}, 0.4, 0.9},
	{{"magazine", "mag", "clip", "drum"}, {0.16, 0.16, 0.17, 1}, 0.55, 0.4},
	{{"grip", "polymer", "plastic", "rubber", "handle"}, {0.08, 0.08, 0.09, 1}, 0.8, 0},
	{{"glass", "lens", "scopeglass"}, {0.05, 0.08, 0.12, 1}, 0.05, 0},
	{{"leather", "strap", "sling"}, {0.3, 0.18, 0.1, 1}, 0.8, 0},
	{{"blade", "edge"}, {0.62, 0.63, 0.66, 1}, 0.25, 1},
}

// A plausible colour for a named but uncoloured material.
material_by_name :: proc(m: Material_Info) -> Material_Info {
	tokens := split_tokens(m.name)
	joined := joined_tokens(tokens)
	out := m
	for e in PALETTE {
		for w in e.words {
			if has_token(tokens, w) || strings.contains(joined, w) {
				out.base_color, out.roughness, out.metalness = e.color, e.roughness, e.metalness
				return out
			}
		}
	}
	out.base_color, out.roughness, out.metalness = {0.22, 0.22, 0.23, 1}, 0.5, 0.5
	return out
}

// A Wavefront .mtl's materials by name; textures as written, relative to
// the .mtl's folder (the caller checks they exist).
mtl_parse :: proc(text, folder: string, allocator := context.allocator) -> map[string]Material_Info {
	context.allocator = allocator
	out := make(map[string]Material_Info)
	name := ""
	current: Material_Info
	flush :: proc(out: ^map[string]Material_Info, name: string, m: Material_Info) {
		if name != "" {
			out[strings.to_lower(name)] = m
		}
	}
	it := text
	for raw in strings.split_lines_iterator(&it) {
		line := strings.trim_space(raw)
		if line == "" || line[0] == '#' {
			continue
		}
		parts := strings.fields(line, context.temp_allocator)
		f :: proc(parts: []string, i: int) -> f32 {
			if i < len(parts) {
				v, ok := strconv.parse_f32(parts[i])
				if ok {
					return v
				}
			}
			return 0
		}
		switch strings.to_lower(parts[0], context.temp_allocator) {
		case "newmtl":
			flush(&out, name, current)
			name = strings.clone(strings.trim_space(line[6:]))
			current = MATERIAL_DEFAULT
			current.name = name
		case "kd":
			if name != "" {
				current.base_color = {f(parts, 1), f(parts, 2), f(parts, 3), current.base_color.w}
			}
		case "ns":
			if name != "" {
				current.roughness = clamp(math.sqrt(2 / (f(parts, 1) + 2)), 0.05, 1)
			}
		case "map_kd":
			if name != "" {
				current.base_color_texture = {file_path = join_path(folder, parts[len(parts) - 1])}
			}
		case "map_bump", "bump", "norm":
			if name != "" {
				current.normal_texture = {file_path = join_path(folder, parts[len(parts) - 1])}
			}
		}
	}
	flush(&out, name, current)
	return out
}

@(private = "file")
join_path :: proc(folder, file: string) -> string {
	if folder == "" {
		return strings.clone(file)
	}
	return strings.concatenate({strings.trim_right(folder, "/\\"), "/", file})
}

// Blank materials completed from a matching .mtl, then from their names
// (MaterialFallbacks.Apply). mtl nil when none was found. Returns a note
// when anything changed.
material_fallbacks :: proc(asset: ^Weapon_Asset, mtl: map[string]Material_Info, mtl_file: string) {
	changed := false
	for &m in asset.mesh.materials {
		if !material_is_blank(m) {
			continue
		}
		if mm, ok := mtl[strings.to_lower(m.name, context.temp_allocator)]; ok && !material_is_blank(mm) {
			m.base_color = mm.base_color
			if texture_valid(mm.base_color_texture) {
				m.base_color_texture = mm.base_color_texture
			}
			if texture_valid(mm.normal_texture) {
				m.normal_texture = mm.normal_texture
			}
			m.roughness = mm.roughness
			changed = true
			continue
		}
		guess := material_by_name(m)
		changed ||= guess.base_color != m.base_color || guess.roughness != m.roughness || guess.metalness != m.metalness
		m = guess
	}
	if changed {
		append(&asset.notes, mtl_file != "" && len(mtl) > 0 ? strings.concatenate({"Materials completed from ", file_name_of(mtl_file), "."}) : "The file has no material colours; colours were chosen from material names.")
	}
}
