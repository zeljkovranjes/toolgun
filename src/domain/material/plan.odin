package material

import "core:fmt"
import "core:path/filepath"
import "core:strings"

// One texture to write: which files it is made from and how.
Job :: struct {
	slot:            Slot,
	// The file written (absolute) and its asset path.
	file:            string,
	asset:           string,
	inputs:          [3]string,
	maps:            [3]Map,
	// Colour factor (terrain bakes it; the other targets tint), or the grey
	// factor in [0].
	factor:          [4]f32,
	// Normal scale, or occlusion strength.
	strength:        f32,
	// Colour keeps the opacity map in alpha (decals).
	keep_alpha:      bool,
	bake_tint:       bool,
	// Terrain colour and normal: patches and slopes wider than an eighth of
	// the tile evened out, and the normal map's tilt.
	flatten:         bool,
	normal_mode:     Normal_Mode,
	convention:      Normal_Convention,
	bump:            bool,
	// Colour or metalness baked from specular-glossiness (inputs 0 and 1).
	spec_gloss:      bool,
	specular_factor: [3]f32,
	// Unity's gamma-space emission colour: the emission map (inputs 0, white
	// without one) is baked against the colour map (inputs 1) times factor,
	// over gamma_scale (gamma_emission).
	gamma_emission:  [3]f32,
	gamma_scale:     f32,
	size:            int,
	format:          Image_Format,
	// Written byte for byte from inputs[0]: nothing to change.
	copy:            bool,
	result:          Job_Result,
}

Job_Result :: struct {
	done:       bool,
	copied:     bool,
	width:      int,
	height:     int,
	// For normal maps: what was measured (Unknown when not), and whether
	// green was flipped.
	detected:   Normal_Convention,
	confidence: f32,
	flipped:    bool,
	error:      string,
	// The error is a source image that cannot be read, not a failed write.
	unreadable: bool,
	seconds:    f64,
}

// A material ready to write: the target and blend chosen, the file, and the
// job writing each slot's texture (-1 for none).
Plan :: struct {
	material: Material,
	resolved: Resolved,
	file:     string,
	asset:    string,
	jobs:     [Slot]int,
}

// Everything a batch writes, textures shared between materials made once.
Batch :: struct {
	plans: [dynamic]Plan,
	jobs:  [dynamic]Job,
	// Job keys to indices, and file names taken, per folder.
	keys:  map[string]int,
	taken: map[string]bool,
}

batch_make :: proc(allocator := context.allocator) -> Batch {
	return {plans = make([dynamic]Plan, allocator), jobs = make([dynamic]Job, allocator), keys = make(map[string]int, 64, allocator), taken = make(map[string]bool, 64, allocator)}
}

// The target a material becomes: the override, else the batch's, else what
// the material asks for (a decal, glass, unlit), else complex.
target_of :: proc(m: Material, options: Options, o: Override) -> Target {
	t := options.target
	if v, ok := o.target.?; ok {
		t = v
	}
	if t == .Auto {
		t = m.hint
	}
	if t == .Auto {
		t = m.transmission > 0 ? .Glass : .Complex
	}
	return t
}

blend_of :: proc(m: Material, options: Options, o: Override) -> Blend {
	if v, ok := o.blend.?; ok {
		return v
	}
	if options.no_alpha {
		return .Opaque
	}
	return m.blend
}

// A name safe for an s&box asset: lower case, letters, digits and '_'.
safe_name :: proc(name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	last_underscore := true
	for r in strings.to_lower(name, context.temp_allocator) {
		ok := r >= 'a' && r <= 'z' || r >= '0' && r <= '9'
		if ok {
			strings.write_rune(&b, r)
			last_underscore = false
		} else if !last_underscore {
			strings.write_byte(&b, '_')
			last_underscore = true
		}
	}
	s := strings.trim_right(strings.to_string(b), "_")
	return s != "" ? s : "material"
}

// The name a texture is written under: its source's set name when it comes
// from one file, else the material's.
@(private)
texture_base :: proc(m: Material, j: Job) -> string {
	if j.inputs[1] == "" && j.inputs[0] != "" && !strings.has_prefix(j.inputs[0], "embedded:") {
		named := role_from_name(j.inputs[0])
		if named.set != "" {
			return named.set
		}
	}
	return m.name
}

@(private)
job_key :: proc(j: Job) -> string {
	return fmt.tprintf("%v|%v|%v|%v|%v|%v|%v|%v|%v|%v|%v|%v|%v|%v|%v|%v|%v", j.slot, j.inputs, j.maps, j.factor, j.strength, j.keep_alpha, j.bake_tint, j.flatten, j.normal_mode, j.convention, j.bump, j.spec_gloss, j.specular_factor, j.gamma_emission, j.gamma_scale, j.size, j.format)
}

// Adds a material: its target, blend and texture jobs (shared with earlier
// materials where they make the same texture), its file in folder (absolute)
// and asset folder. info gives a source file's size and extension (0 when
// unknown) so an unchanged texture is copied as it is.
add_material :: proc(batch: ^Batch, m: Material, options: Options, o: Override, folder, asset_folder: string, info: proc(data: rawptr, file: string) -> (width, height: int), info_data: rawptr) {
	p := Plan {
		material = m,
	}
	for &j in p.jobs {
		j = -1
	}
	p.resolved.target = target_of(m, options, o)
	p.resolved.blend = blend_of(m, options, o)
	if p.resolved.target == .Glass && p.resolved.blend == .Mask {
		p.resolved.blend = .Opaque
	}
	size := options.size
	if v, ok := o.size.?; ok {
		size = v
	}
	normal_mode := options.normal
	if v, ok := o.normal.?; ok {
		normal_mode = v
	}
	extension := ".vmat"
	#partial switch p.resolved.target {
	case .Terrain:
		extension = ".tmat"
	case .Decal:
		extension = ".decal"
	}
	base := safe_name(m.name, context.temp_allocator)
	name := unique(batch, folder, base, extension)
	p.file = join(folder, strings.concatenate({name, extension}, context.temp_allocator))
	p.asset = asset_join(asset_folder, strings.concatenate({name, extension}, context.temp_allocator))

	t := p.resolved.target
	b := p.resolved.blend
	add :: proc(batch: ^Batch, p: ^Plan, j: Job, folder, asset_folder: string, options: Options, info: proc(data: rawptr, file: string) -> (width, height: int), info_data: rawptr) {
		j := j
		j.size = j.size
		j.format = options.format
		// Unchanged: one file, read whole, nothing baked, at a size it already fits.
		plain := j.inputs[1] == "" && !j.spec_gloss && !j.bump && !j.keep_alpha && !j.flatten && j.gamma_scale == 0 && j.maps[0].low == 0 && j.maps[0].high == 1 && !j.maps[0].invert && j.factor == {1, 1, 1, 1} && j.strength == 1 && !options.reencode
		switch j.slot {
		case .Color, .Emissive:
			plain &&= j.maps[0].channel == .RGB && !j.bake_tint
		case .Normal:
			plain &&= j.maps[0].channel == .RGB && (j.normal_mode == .Keep || j.normal_mode == .Auto && j.convention == SBOX_NORMAL || j.normal_mode == .OpenGL && SBOX_NORMAL == .OpenGL || j.normal_mode == .DirectX && SBOX_NORMAL == .DirectX)
		case .Roughness, .Metalness, .Occlusion, .Height, .Translucency, .Rma:
			// Grey maps are written grey: a channel of a colour image is
			// never copied whole.
			plain = false
		}
		ext := strings.to_lower(filepath.ext(j.inputs[0]), context.temp_allocator)
		if plain && (ext == ".png" || ext == ".tga" || ext == ".jpg" || ext == ".jpeg") && !strings.has_prefix(j.inputs[0], "embedded:") {
			w, h := info(info_data, j.inputs[0])
			// s&box swaps red and blue in a JPEG with a side under 32 pixels.
			small := (ext == ".jpg" || ext == ".jpeg") && min(w, h) < 32
			if w > 0 && !small && (j.size <= 0 || max(w, h) <= j.size) {
				j.copy = true
			}
		}
		key := job_key(j)
		if at, seen := batch.keys[key]; seen {
			p.jobs[j.slot] = at
			p.resolved.slots[j.slot] = batch.jobs[at].asset
			return
		}
		out_ext := options.format == .Tga ? ".tga" : ".png"
		if j.copy {
			out_ext = ext == ".jpeg" ? ".jpg" : ext
		}
		texture_folder := join(folder, "textures")
		stem := unique(batch, texture_folder, strings.concatenate({safe_name(texture_base(p.material, j), context.temp_allocator), "_", SLOT_SUFFIXES[j.slot]}, context.temp_allocator), out_ext)
		file_name := strings.concatenate({stem, out_ext}, context.temp_allocator)
		j.file = join(texture_folder, file_name)
		j.asset = asset_join(asset_join(asset_folder, "textures"), file_name)
		batch.keys[strings.clone(key)] = len(batch.jobs)
		p.jobs[j.slot] = len(batch.jobs)
		p.resolved.slots[j.slot] = j.asset
		append(&batch.jobs, j)
	}
	grey_job :: proc(slot: Slot, m: Map, factor: f32, size: int) -> Job {
		return {slot = slot, inputs = {m.file, "", ""}, maps = {m, {}, {}}, factor = {factor, 1, 1, 1}, strength = 1, size = size}
	}
	// Colour.
	if m.spec_gloss && (has(m.color) || has(m.specular)) {
		add(batch, &p, {slot = .Color, inputs = {m.color.file, m.specular.file, ""}, maps = {m.color, m.specular, {}}, factor = m.color_factor, strength = 1, spec_gloss = true, specular_factor = m.specular_factor, size = size, keep_alpha = t == .Decal}, folder, asset_folder, options, info, info_data)
		if t != .Terrain {
			add(batch, &p, {slot = .Metalness, inputs = {m.color.file, m.specular.file, ""}, maps = {m.color, m.specular, {}}, factor = m.color_factor, strength = 1, spec_gloss = true, specular_factor = m.specular_factor, size = size}, folder, asset_folder, options, info, info_data)
		}
	} else if has(m.color) {
		j := Job {
			slot     = .Color,
			inputs   = {m.color.file, "", ""},
			maps     = {m.color, {}, {}},
			factor   = {1, 1, 1, 1},
			strength = 1,
			size     = size,
		}
		if t == .Terrain {
			j.factor = {m.color_factor.r, m.color_factor.g, m.color_factor.b, 1}
			j.bake_tint = m.color_factor.rgb != {1, 1, 1}
			j.flatten = !m.world_aligned
		}
		if t == .Decal && b != .Opaque {
			j.keep_alpha = true
			j.factor.a = m.color_factor.a
			if has(m.opacity) {
				j.inputs[1] = m.opacity.file
				j.maps[1] = m.opacity
			}
		}
		add(batch, &p, j, folder, asset_folder, options, info, info_data)
	} else if t == .Decal && b != .Opaque && has(m.opacity) {
		// A plain colour with an opacity map: a white colour map carrying the
		// opacity, the colour its tint.
		add(batch, &p, {slot = .Color, inputs = {"", m.opacity.file, ""}, maps = {{}, m.opacity, {}}, factor = {1, 1, 1, m.color_factor.a}, strength = 1, size = size, keep_alpha = true}, folder, asset_folder, options, info, info_data)
	}
	// Opacity, as s&box's separate translucency map.
	if b != .Opaque && t != .Decal && t != .Terrain && has(m.opacity) {
		add(batch, &p, grey_job(.Translucency, m.opacity, m.color_factor.a, size), folder, asset_folder, options, info, info_data)
	}
	if has(m.normal) {
		add(batch, &p, {slot = .Normal, inputs = {m.normal.file, "", ""}, maps = {m.normal, {}, {}}, factor = 1, strength = m.normal_scale, normal_mode = normal_mode, convention = m.normal_convention, bump = m.normal_is_bump, flatten = t == .Terrain, size = size}, folder, asset_folder, options, info, info_data)
	}
	if t == .Decal {
		if has(m.roughness) || has(m.metalness) && m.metalness_factor > 0 || has(m.occlusion) {
			add(batch, &p, {slot = .Rma, inputs = {m.roughness.file, m.metalness.file, m.occlusion.file}, maps = {m.roughness, m.metalness, m.occlusion}, factor = {m.roughness_factor, m.metalness_factor, 1, 1}, strength = m.occlusion_strength, size = size}, folder, asset_folder, options, info, info_data)
		}
	} else {
		if has(m.roughness) {
			add(batch, &p, grey_job(.Roughness, m.roughness, m.roughness_factor, size), folder, asset_folder, options, info, info_data)
		}
		if has(m.metalness) && m.metalness_factor > 0 && !m.spec_gloss && t != .Terrain {
			add(batch, &p, grey_job(.Metalness, m.metalness, m.metalness_factor, size), folder, asset_folder, options, info, info_data)
		}
		if has(m.occlusion) && t != .Unlit {
			j := grey_job(.Occlusion, m.occlusion, 1, size)
			j.strength = m.occlusion_strength
			add(batch, &p, j, folder, asset_folder, options, info, info_data)
		}
	}
	if has(m.height) && (t == .Terrain || t == .Decal) {
		add(batch, &p, grey_job(.Height, m.height, 1, size), folder, asset_folder, options, info, info_data)
	}
	if (t == .Complex || t == .Decal) && m.emissive_strength > 0 {
		if m.emissive_gamma && (has(m.emissive) || has(m.color)) {
			add(batch, &p, {slot = .Emissive, inputs = {m.emissive.file, m.color.file, ""}, maps = {m.emissive, m.color, {}}, factor = m.color_factor, strength = 1, gamma_emission = m.emissive_color * m.emissive_strength, gamma_scale = gamma_emission_scale(m), size = size}, folder, asset_folder, options, info, info_data)
		} else if has(m.emissive) {
			add(batch, &p, {slot = .Emissive, inputs = {m.emissive.file, "", ""}, maps = {m.emissive, {}, {}}, factor = 1, strength = 1, size = size}, folder, asset_folder, options, info, info_data)
		}
	}
	append(&batch.plans, p)
}

// A file name stem free in folder: stem, else stem_2, stem_3, ...
@(private)
unique :: proc(batch: ^Batch, folder, stem, extension: string) -> string {
	candidate := stem
	for n := 2;; n += 1 {
		key := strings.to_lower(join(folder, strings.concatenate({candidate, extension}, context.temp_allocator)), context.temp_allocator)
		if !(key in batch.taken) {
			batch.taken[strings.clone(key)] = true
			return strings.clone(candidate)
		}
		candidate = fmt.tprintf("%s_%d", stem, n)
	}
}

@(private)
join :: proc(a, b: string) -> string {
	if a == "" {
		return strings.clone(b)
	}
	return strings.concatenate({strings.trim_right(a, "/\\"), "/", b})
}

// An asset path: forward slashes, lower case, as s&box names assets.
asset_join :: proc(a, b: string) -> string {
	joined := a == "" ? b : strings.concatenate({strings.trim_right(a, "/"), "/", b}, context.temp_allocator)
	lower, _ := strings.replace_all(strings.to_lower(joined, context.temp_allocator), "\\", "/")
	return strings.clone(lower)
}

// The text of a plan's material file.
material_text :: proc(p: Plan, allocator := context.allocator) -> string {
	#partial switch p.resolved.target {
	case .Terrain:
		return tmat_text(p.material, p.resolved, allocator)
	case .Decal:
		return decal_text(p.material, p.resolved, DECAL_SIZE, DECAL_SIZE, allocator)
	}
	return vmat_text(p.material, p.resolved, allocator)
}
