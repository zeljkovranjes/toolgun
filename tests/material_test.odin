package tests

import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import mat "../src/domain/material"
import "../src/formats/texture"
import "../src/formats/unity"
import "../src/usecases"

// What a texture's file name says, on names from real packs: Poly Haven,
// Unreal, Substance, glTF exports, the CC0 weapon packs.
@(test)
material_roles_from_file_names :: proc(t: ^testing.T) {
	Case :: struct {
		file:       string,
		role:       mat.Role,
		set:        string,
		convention: mat.Normal_Convention,
	}
	cases := [?]Case {
		{"Default_metalRoughness.jpg", .Metal_Rough, "Default", .Unknown},
		{"rock_04_nor_gl_2k.png", .Normal, "rock_04", .OpenGL},
		{"rock_04_nor_dx_2k.png", .Normal, "rock_04", .DirectX},
		{"rock_04_arm_2k.jpg", .Orm, "rock_04", .Unknown},
		{"T_Rock_N.tga", .Normal, "T_Rock", .Unknown},
		{"T_Wall_ORM.png", .Orm, "T_Wall", .Unknown},
		{"Crate_BaseColor.png", .Color, "Crate", .Unknown},
		{"FragGrenade_Normal_DirectX.png", .Normal, "FragGrenade", .DirectX},
		{"Rock_2K_NormalGL.png", .Normal, "Rock", .OpenGL},
		{"SledgeHammer_Mixed_AO.png", .Occlusion, "SledgeHammer", .Unknown},
		{"Wall_MetallicSmoothness.png", .Metal_Smooth, "Wall", .Unknown},
		{"Wall_Glossiness.png", .Glossiness, "Wall", .Unknown},
		{"Lantern_MaskMap.png", .Mask_Map, "Lantern", .Unknown},
	}
	for c in cases {
		named := mat.role_from_name(c.file)
		testing.expectf(t, named.role == c.role, "%s: role %v, want %v", c.file, named.role, c.role)
		testing.expectf(t, named.set == c.set, "%s: set %q, want %q", c.file, named.set, c.set)
		testing.expectf(t, named.convention == c.convention, "%s: convention %v, want %v", c.file, named.convention, c.convention)
	}
}

// Packed maps put each channel where s&box wants it: glTF's metal-rough
// (G roughness, B metal), ORM, Unity's metallic-smoothness (A inverted).
@(test)
material_packed_maps_split_by_channel :: proc(t: ^testing.T) {
	pixel := mat.Image{width = 1, height = 1, pixels = {20, 80, 200, 64}}
	grey :: proc(slot: mat.Slot, m: mat.Map, img: mat.Image) -> u8 {
		j := mat.Job{slot = slot, inputs = {m.file, "", ""}, maps = {m, {}, {}}, factor = {1, 1, 1, 1}, strength = 1}
		out := mat.make_texture(&j, {img, {}, {}}, context.temp_allocator)
		return out.pixels[0]
	}
	mat.init_tables()

	m := mat.MATERIAL_DEFAULT
	mat.assign(&m, .Metal_Rough, "x_metalRoughness.png")
	testing.expect_value(t, grey(.Roughness, m.roughness, pixel), 80)
	testing.expect_value(t, grey(.Metalness, m.metalness, pixel), 200)
	testing.expect(t, !mat.has(m.occlusion))

	m = mat.MATERIAL_DEFAULT
	mat.assign(&m, .Orm, "x_orm.png")
	testing.expect_value(t, grey(.Occlusion, m.occlusion, pixel), 20)
	testing.expect_value(t, grey(.Roughness, m.roughness, pixel), 80)
	testing.expect_value(t, grey(.Metalness, m.metalness, pixel), 200)

	m = mat.MATERIAL_DEFAULT
	mat.assign(&m, .Metal_Smooth, "x_metallicsmoothness.png")
	testing.expect_value(t, grey(.Metalness, m.metalness, pixel), 20)
	// Smoothness 64/255 is roughness 1 - 0.251.
	testing.expect_value(t, grey(.Roughness, m.roughness, pixel), 255 - 64)

	// A decal's RMA: roughness, metalness and occlusion (at its strength) in R, G, B.
	rough := mat.Image{width = 1, height = 1, pixels = {51, 51, 51, 255}}
	ao := mat.Image{width = 1, height = 1, pixels = {128, 128, 128, 255}}
	rma := mat.make_rma(rough, mat.map_of("r.png", .R), 1, {}, {}, 1, ao, mat.map_of("ao.png", .R), 0.5, context.temp_allocator)
	testing.expect_value(t, rma.pixels[0], 51)
	testing.expect_value(t, rma.pixels[1], 255)
	// 1 + 0.5 * (128/255 - 1) = 0.751.
	testing.expect(t, abs(int(rma.pixels[2]) - 191) <= 1)
}

// A height field's slopes as an OpenGL normal map (green up the image).
@(private = "file")
synthetic_normal_map :: proc(size: int, directx: bool) -> mat.Image {
	img := mat.Image{width = size, height = size, pixels = make([]u8, size * size * 4, context.temp_allocator)}
	height :: proc(x, y: f64) -> f64 {
		return math.sin(x * 0.37) * math.cos(y * 0.21) + 0.5 * math.sin((x + 2 * y) * 0.11)
	}
	for y in 0 ..< size {
		for x in 0 ..< size {
			dx := (height(f64(x) + 0.5, f64(y)) - height(f64(x) - 0.5, f64(y)))
			drow := (height(f64(x), f64(y) + 0.5) - height(f64(x), f64(y) - 0.5))
			// Up the image is down the rows.
			n := [3]f64{-dx, drow, 1}
			if directx {
				n.y = -n.y
			}
			n /= math.sqrt(n.x * n.x + n.y * n.y + n.z * n.z)
			p := img.pixels[(y * size + x) * 4:][:4]
			p[0], p[1], p[2], p[3] = u8(math.round((n.x * 0.5 + 0.5) * 255)), u8(math.round((n.y * 0.5 + 0.5) * 255)), u8(math.round((n.z * 0.5 + 0.5) * 255)), 255
		}
	}
	return img
}

@(test)
material_normal_convention_measured :: proc(t: ^testing.T) {
	gl, gl_confidence := mat.detect_normal_convention(synthetic_normal_map(128, false))
	testing.expect_value(t, gl, mat.Normal_Convention.OpenGL)
	testing.expectf(t, gl_confidence > 0.8, "OpenGL confidence %v", gl_confidence)
	dx, dx_confidence := mat.detect_normal_convention(synthetic_normal_map(128, true))
	testing.expect_value(t, dx, mat.Normal_Convention.DirectX)
	testing.expectf(t, dx_confidence > 0.8, "DirectX confidence %v", dx_confidence)
	// A flat map says nothing.
	flat := mat.Image{width = 16, height = 16, pixels = make([]u8, 16 * 16 * 4, context.temp_allocator)}
	for i := 0; i < len(flat.pixels); i += 4 {
		flat.pixels[i], flat.pixels[i + 1], flat.pixels[i + 2], flat.pixels[i + 3] = 128, 128, 255, 255
	}
	_, flat_confidence := mat.detect_normal_convention(flat)
	testing.expect_value(t, flat_confidence, 0)
}

// Real maps whose convention is known: Poly Haven's GL and DX pairs (one
// 8-bit, one 16-bit PNG) and the Khronos NormalTangentTest's map (glTF, so
// OpenGL).
@(test)
material_normal_convention_on_known_maps :: proc(t: ^testing.T) {
	Case :: struct {
		file: string,
		want: mat.Normal_Convention,
		// Sure enough to overrule a source that says the other. Brick's
		// straight mortar lines measure 0.50 either way: right, but not sure.
		sure: bool,
	}
	cases := [?]Case {
		{"rock_04_nor_gl_1k.png", .OpenGL, true},
		{"rock_04_nor_dx_1k.png", .DirectX, true},
		{"brick_wall_07_nor_gl_1k.png", .OpenGL, false},
		{"brick_wall_07_nor_dx_1k.png", .DirectX, false},
		{"normal_tangent_test_normal.png", .OpenGL, true},
	}
	for c in cases {
		path := strings.concatenate({"/tmp/toolgun-fixtures/material/", c.file}, context.temp_allocator)
		data, err := os.read_entire_file(path, context.temp_allocator)
		if !testing.expectf(t, err == nil, "fixture %s: %v", path, err) {
			continue
		}
		img, ok := texture.decode(data, path, max(int), context.temp_allocator)
		if !testing.expectf(t, ok, "cannot decode %s", path) {
			continue
		}
		got, confidence := mat.detect_normal_convention(img)
		testing.expectf(t, got == c.want, "%s: measured %v (%.2f), want %v", c.file, got, confidence, c.want)
		if c.sure {
			testing.expectf(t, confidence >= mat.NORMAL_OVERRULE, "%s: confidence %.2f", c.file, confidence)
		} else {
			testing.expectf(t, confidence >= mat.NORMAL_TRUST, "%s: confidence %.2f", c.file, confidence)
		}
	}
}

@(test)
material_flip_decisions :: proc(t: ^testing.T) {
	// glTF says OpenGL; a sure DirectX measurement (Khronos ToyCar's map
	// measures 0.90) overrules it, a weak one does not.
	testing.expect(t, mat.flip_decision(.Auto, .OpenGL, .DirectX, 0.9))
	testing.expect(t, !mat.flip_decision(.Auto, .OpenGL, .DirectX, 0.52))
	testing.expect(t, !mat.flip_decision(.Auto, .OpenGL, .OpenGL, 0.9))
	// Unreal says DirectX: flipped for s&box unless the pixels say OpenGL.
	testing.expect(t, mat.flip_decision(.Auto, .DirectX, .DirectX, 0.3))
	testing.expect(t, !mat.flip_decision(.Auto, .DirectX, .OpenGL, 0.8))
	// Nothing said: the measurement decides once it says enough.
	testing.expect(t, mat.flip_decision(.Auto, .Unknown, .DirectX, 0.2))
	testing.expect(t, !mat.flip_decision(.Auto, .Unknown, .DirectX, 0.05))
	// Asked for: what the user said, whatever the pixels.
	testing.expect(t, mat.flip_decision(.DirectX, .OpenGL, .OpenGL, 1))
	testing.expect(t, !mat.flip_decision(.OpenGL, .DirectX, .DirectX, 1))
	testing.expect(t, mat.flip_decision(.Flip, .Unknown, .Unknown, 0))
	testing.expect(t, !mat.flip_decision(.Keep, .DirectX, .DirectX, 1))
}

// A converted DirectX map reads as OpenGL afterwards, as s&box wants.
@(test)
material_flipped_map_measures_opengl :: proc(t: ^testing.T) {
	mat.init_tables()
	src := synthetic_normal_map(96, true)
	j := mat.Job{slot = .Normal, inputs = {"n_dx.png", "", ""}, maps = {mat.map_of("n_dx.png"), {}, {}}, factor = 1, strength = 1, normal_mode = .Auto, convention = .Unknown}
	out := mat.make_texture(&j, {src, {}, {}}, context.temp_allocator)
	testing.expect(t, j.result.flipped)
	testing.expect_value(t, j.result.detected, mat.Normal_Convention.DirectX)
	got, _ := mat.detect_normal_convention(out)
	testing.expect_value(t, got, mat.Normal_Convention.OpenGL)
}

// The .vmat a glTF-style material becomes: s&box's complex shader, each
// texture written under the material's folder, metalness switched on.
@(test)
material_vmat_text :: proc(t: ^testing.T) {
	m := mat.MATERIAL_DEFAULT
	m.name = "Crate"
	m.origin = "glTF"
	m.color = mat.map_of("/pack/Crate_BaseColor.png")
	m.normal = mat.map_of("/pack/Crate_Normal.png")
	m.normal_convention = .OpenGL
	mat.assign(&m, .Orm, "/pack/Crate_ORM.png")
	context.allocator = context.temp_allocator
	batch := mat.batch_make(context.temp_allocator)
	no_size :: proc(data: rawptr, file: string) -> (width, height: int) {
		return 0, 0
	}
	mat.add_material(&batch, m, {}, {}, "/proj/Assets/materials/pack", "materials/pack", no_size, nil)
	testing.expect_value(t, len(batch.plans), 1)
	p := batch.plans[0]
	testing.expect_value(t, p.asset, "materials/pack/crate.vmat")
	text := mat.material_text(p, context.temp_allocator)
	expect_line :: proc(t: ^testing.T, text, line: string, loc := #caller_location) {
		testing.expectf(t, strings.contains(text, line), "no %q in\n%s", line, text, loc = loc)
	}
	expect_line(t, text, "shader \"shaders/complex.shader\"")
	expect_line(t, text, "F_METALNESS_TEXTURE 1")
	expect_line(t, text, "TextureColor \"materials/pack/textures/crate_color.png\"")
	expect_line(t, text, "TextureNormal \"materials/pack/textures/crate_normal.png\"")
	expect_line(t, text, "TextureRoughness \"materials/pack/textures/crate_rough.png\"")
	expect_line(t, text, "TextureMetalness \"materials/pack/textures/crate_metal.png\"")
	expect_line(t, text, "TextureAmbientOcclusion \"materials/pack/textures/crate_ao.png\"")
	testing.expect(t, !strings.contains(text, "F_TRANSLUCENT"))

	// The same material as terrain and as a decal.
	mat.add_material(&batch, m, {target = .Terrain}, {}, "/proj/Assets/materials/pack", "materials/pack", no_size, nil)
	mat.add_material(&batch, m, {target = .Decal}, {}, "/proj/Assets/materials/pack", "materials/pack", no_size, nil)
	testing.expect_value(t, batch.plans[1].asset, "materials/pack/crate.tmat")
	testing.expect_value(t, batch.plans[2].asset, "materials/pack/crate.decal")
	decal := mat.material_text(batch.plans[2], context.temp_allocator)
	expect_line(t, decal, "crate_rma.png")

	// A translucent decal of a plain colour with an opacity map (Unreal's
	// M_D_UELogo: black, the logo's mask its opacity): a colour map carrying
	// the opacity, the colour as the tint.
	logo := mat.MATERIAL_DEFAULT
	logo.name = "logo"
	logo.blend = .Translucent
	logo.color_factor = {0, 0, 0, 1}
	logo.opacity = mat.map_of("logo_mask.png", .R)
	mat.add_material(&batch, logo, {target = .Decal}, {}, "/proj/Assets/materials/pack", "materials/pack", no_size, nil)
	logo_text := mat.material_text(batch.plans[3], context.temp_allocator)
	expect_line(t, logo_text, "logo_color.png")
	expect_line(t, logo_text, "\"Tint\": \"0,0,0,1\"")
}

// The preview ball lights a bump from its light: a DirectX map shown
// unflipped lights the other side, so the flip changes what is shown.
@(test)
material_preview_ball_follows_flip :: proc(t: ^testing.T) {
	m := mat.MATERIAL_DEFAULT
	m.normal = mat.map_of("n.png")
	maps := mat.Preview_Maps{normal = synthetic_normal_map(64, false)}
	a := mat.preview_ball(m, maps, false, 48, {-0.5, 0.6, 0.6}, context.temp_allocator)
	b := mat.preview_ball(m, maps, true, 48, {-0.5, 0.6, 0.6}, context.temp_allocator)
	testing.expect_value(t, a.width, 48)
	// Outside the ball is see-through, its centre opaque.
	testing.expect_value(t, a.pixels[3], 0)
	testing.expect_value(t, a.pixels[(24 * 48 + 24) * 4 + 3], 255)
	differ := 0
	for i := 0; i < len(a.pixels); i += 4 {
		if a.pixels[i] != b.pixels[i] {
			differ += 1
		}
	}
	testing.expectf(t, differ > 48 * 48 / 4, "flip changed %d pixels", differ)
}

// A folder of texture sets given as a source beside a model is converted,
// though it also lies in the folders searched for the model's own textures;
// whichever comes first on the command line.
@(test)
material_scan_keeps_given_folders_beside_a_model :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	put_file(t, join(root, "car.obj"), "mtllib car.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl paint\nf 1 2 3\n")
	put_file(t, join(root, "car.mtl"), "newmtl paint\nKd 0.8 0.1 0.1\n")
	put_file(t, join(root, "packs", "rock", "rock_diff.png"), "")
	put_file(t, join(root, "packs", "rock", "rock_nor_gl.png"), "")
	s := adapters.os_services()
	model, sets := join(root, "car.obj"), join(root, "packs")
	for paths in ([][]string{{model, sets}, {sets, model}}) {
		session, err := usecases.material_scan(s, paths)
		testing.expect_value(t, err, "")
		names := make([dynamic]string)
		for m in session.materials {
			append(&names, m.name)
		}
		testing.expectf(t, slice.contains(names[:], "rock") && slice.contains(names[:], "paint"), "%v gave %v", paths, names)
	}
}

@(test)
material_scan_deduplicates_sources_and_merges_overrides :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := temp_folder(t)
	defer os.remove_all(dir)
	put_file(t, join(dir, "game.sbproj"), "{}")
	source := join(dir, "pack")
	obj := join(source, "chair.obj")
	put_file(t, obj, "mtllib chair.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl paint\nf 1 2 3\n")
	put_file(t, join(source, "chair.mtl"), "newmtl paint\nKd 0.8 0.1 0.1\n")
	s := adapters.os_services()
	session, err := usecases.material_scan(s, {obj, source})
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(session.models), 1)
	batch, _, _, _, plan_error := usecases.material_plan(s, &session, {
		to = dir,
		overrides = {{name = "paint", target = mat.Target.Unlit}, {name = "paint", blend = mat.Blend.Mask}},
	})
	testing.expect_value(t, plan_error, "")
	if testing.expect_value(t, len(batch.plans), 1) {
		testing.expect_value(t, batch.plans[0].resolved.target, mat.Target.Unlit)
		testing.expect_value(t, batch.plans[0].resolved.blend, mat.Blend.Mask)
	}
}

@(test)
material_bad_map_preserves_dependent_outputs :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	put_file(t, join(dir, "game.sbproj"), "{}")
	obj := join(dir, "chair.obj")
	put_file(t, obj, "mtllib chair.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl paint\nf 1 2 3\n")
	put_file(t, join(dir, "chair.mtl"), "newmtl paint\nmap_Kd paint.png\n")
	put_file(t, join(dir, "paint.png"), "not an image")
	s := adapters.os_services()
	session, err := usecases.material_scan(s, {obj})
	testing.expect_value(t, err, "")
	request := usecases.Material_Request{to = dir, models = true, threads = 1}
	batch, folder, _, _, plan_error := usecases.material_plan(s, &session, request)
	testing.expect_value(t, plan_error, "")
	if !testing.expect_value(t, len(batch.plans), 1) {
		return
	}
	vmat := batch.plans[0].file
	vmdl := join(folder, "models", "chair.vmdl")
	put_file(t, vmat, "previous material")
	put_file(t, vmdl, "previous model")
	result, convert_error := usecases.material_convert(s, &session, request)
	testing.expect_value(t, convert_error, "")
	testing.expect(t, len(result.errors) > 0, "cannot decode the colour texture")
	testing.expect_value(t, read_text(vmat), "previous material")
	testing.expect_value(t, read_text(vmdl), "previous model")
	testing.expect_value(t, len(result.models), 0)
	testing.expect_value(t, len(result.files), 0)
}

@(test)
material_destination_rejects_files_missing_projects_and_engine_assets :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	project := join(root, "game.sbproj")
	file := join(root, "Assets", "floor.vmat")
	put_file(t, project, "{}")
	put_file(t, file, "existing material")
	session: usecases.Material_Session
	s := adapters.os_services()
	for target in ([]string{join(root, "missing.sbproj"), file}) {
		_, _, _, err := usecases.material_destination(s, &session, target)
		testing.expect(t, err != "", "invalid destination must be rejected in preview")
	}
	_, _, _, valid_error := usecases.material_destination(s, &session, project)
	testing.expect_value(t, valid_error, "")
	put_file(t, join(root, "sbox-dev.exe"), "")
	_, _, _, engine_error := usecases.material_destination(s, &session, project)
	testing.expect(t, engine_error != "", "a project in the install cannot be an output")
}

@(test)
material_preview_keeps_thin_textures_visible :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := temp_folder(t)
	defer os.remove_all(dir)
	file := join(dir, "gradient.png")
	put_file(t, file, string(texture.encode_png(texture.white(256, 1))))
	session: usecases.Material_Session
	img, ok := usecases.material_preview_image(adapters.os_services(), &session, file, 32)
	testing.expect(t, ok && img.width == 32 && img.height == 1, "a 1D colour ramp remains visible")
	testing.expect_value(t, len(img.pixels), 128)
}

// A terrain colour map loses the light and dark patches that line up into a
// grid when it repeats (two across the tile here) and keeps its fine detail.
@(test)
material_flatten_evens_out_patches :: proc(t: ^testing.T) {
	mat.init_tables()
	size := 128
	img := mat.Image{width = size, height = size, pixels = make([]u8, size * size * 4, context.temp_allocator)}
	for y in 0 ..< size {
		for x in 0 ..< size {
			patch := 120 + 30 * math.cos(2 * math.PI * f64(x) / 64)
			v := u8(patch + ((x + y) % 2 == 0 ? 15 : -15))
			p := img.pixels[(y * size + x) * 4:][:4]
			p[0], p[1], p[2], p[3] = v, v, v, 255
		}
	}
	// How far apart the brightest and darkest columns are, a column pair at
	// a time so the checker evens out.
	spread :: proc(img: mat.Image) -> f32 {
		lo, hi := f32(255), f32(0)
		for x := 0; x < img.width; x += 2 {
			sum: f32
			for y in 0 ..< img.height {
				sum += f32(img.pixels[(y * img.width + x) * 4]) + f32(img.pixels[(y * img.width + x + 1) * 4])
			}
			sum /= f32(2 * img.height)
			lo, hi = min(lo, sum), max(hi, sum)
		}
		return hi - lo
	}
	before := spread(img)
	mat.flatten_patches(img)
	after := spread(img)
	testing.expectf(t, after < before * 0.4, "patches %v apart, were %v", after, before)
	// The checker's contrast survives.
	p := img.pixels[(10 * size + 10) * 4:]
	testing.expectf(t, abs(int(p[0]) - int(p[4])) > 20, "detail %v vs %v", p[0], p[4])
}

// A terrain normal map that leans one way (the whole tile tilted, which a
// tiling height can't be) loses the lean and keeps its bumps: s&box turns a
// No Tiling repeat's normals with it, and a lean then lights each repeat
// differently.
@(test)
material_flatten_takes_out_tilt :: proc(t: ^testing.T) {
	size := 128
	img := mat.Image{width = size, height = size, pixels = make([]u8, size * size * 4, context.temp_allocator)}
	for y in 0 ..< size {
		for x in 0 ..< size {
			// A slope of 0.3 along x everywhere, ridges of +-0.4 on it.
			s := 0.3 + (x % 2 == 0 ? 0.4 : -0.4)
			l := math.sqrt(s * s + 1)
			p := img.pixels[(y * size + x) * 4:][:4]
			p[0], p[1], p[2], p[3] = u8(s / l * 127.5 + 128), 128, u8(1 / l * 127.5 + 128), 255
		}
	}
	mat.flatten_slopes(img)
	mean: f64
	for i in 0 ..< size * size {
		mean += f64(img.pixels[i * 4]) / 127.5 - 1
	}
	mean /= f64(size * size)
	testing.expectf(t, abs(mean) < 0.02, "still leans %v", mean)
	p := img.pixels[(10 * size + 10) * 4:]
	testing.expectf(t, abs(int(p[0]) - int(p[4])) > 60, "ridges %v vs %v", p[0], p[4])
}

// A Unity material's textures, numbers and colours in each layout Unity has
// written: `data:` keys repeated under m_TexEnvs (5.0 to 5.2, Standard
// Assets' EthanWhite), `- first: {name:}` / `second:` (5.3 to 2017) and
// `- _MainTex:` (2017 on).
@(test)
material_unity_mat_layouts :: proc(t: ^testing.T) {
	head :: "%YAML 1.1\n%TAG !u! tag:unity3d.com,2011:\n--- !u!21 &2100000\nMaterial:\n  m_Name: Ethan\n  m_Shader: {fileID: 45, guid: 0000000000000000f000000000000000, type: 0}\n  m_SavedProperties:\n"
	layouts := [3]string {
		head + "    m_TexEnvs:\n      data:\n        first:\n          name: _MainTex\n        second:\n          m_Texture: {fileID: 2800000, guid: aaaa, type: 3}\n          m_Scale: {x: 2, y: 2}\n          m_Offset: {x: 0, y: 0}\n      data:\n        first:\n          name: _BumpMap\n        second:\n          m_Texture: {fileID: 2800000, guid: bbbb, type: 3}\n          m_Scale: {x: 1, y: 1}\n          m_Offset: {x: 0, y: 0}\n      data:\n        first:\n          name: _EmissionMap\n        second:\n          m_Texture: {fileID: 0}\n          m_Scale: {x: 1, y: 1}\n          m_Offset: {x: 0, y: 0}\n    m_Floats:\n      data:\n        first:\n          name: _Glossiness\n        second: .150000006\n    m_Colors:\n      data:\n        first:\n          name: _Color\n        second: {r: 1, g: .5, b: .25, a: 1}\n",
		head + "    m_TexEnvs:\n    - first:\n        name: _MainTex\n      second:\n        m_Texture: {fileID: 2800000, guid: aaaa, type: 3}\n        m_Scale: {x: 2, y: 2}\n        m_Offset: {x: 0, y: 0}\n    - first:\n        name: _BumpMap\n      second:\n        m_Texture: {fileID: 2800000, guid: bbbb, type: 3}\n        m_Scale: {x: 1, y: 1}\n        m_Offset: {x: 0, y: 0}\n    - first:\n        name: _EmissionMap\n      second:\n        m_Texture: {fileID: 0}\n        m_Scale: {x: 1, y: 1}\n        m_Offset: {x: 0, y: 0}\n    m_Floats:\n    - first:\n        name: _Glossiness\n      second: 0.15\n    m_Colors:\n    - first:\n        name: _Color\n      second: {r: 1, g: 0.5, b: 0.25, a: 1}\n",
		head + "    m_TexEnvs:\n    - _MainTex:\n        m_Texture: {fileID: 2800000, guid: aaaa, type: 3}\n        m_Scale: {x: 2, y: 2}\n        m_Offset: {x: 0, y: 0}\n    - _BumpMap:\n        m_Texture: {fileID: 2800000, guid: bbbb, type: 3}\n        m_Scale: {x: 1, y: 1}\n        m_Offset: {x: 0, y: 0}\n    - _EmissionMap:\n        m_Texture: {fileID: 0}\n        m_Scale: {x: 1, y: 1}\n        m_Offset: {x: 0, y: 0}\n    m_Floats:\n    - _Glossiness: 0.15\n    m_Colors:\n    - _Color: {r: 1, g: 0.5, b: 0.25, a: 1}\n",
	}
	for text, i in layouts {
		m, error := unity.read_material(text, context.temp_allocator)
		testing.expectf(t, error == "", "layout %v: %v", i, error)
		testing.expectf(t, m.name == "Ethan" && m.shader_file_id == 45, "layout %v: %q, shader %v", i, m.name, m.shader_file_id)
		testing.expectf(t, len(m.textures) == 3, "layout %v: %v textures", i, len(m.textures))
		if len(m.textures) == 3 {
			testing.expectf(t, m.textures[0].name == "_MainTex" && m.textures[0].guid == "aaaa" && m.textures[0].scale == {2, 2}, "layout %v: %v", i, m.textures[0])
			testing.expectf(t, m.textures[1].name == "_BumpMap" && m.textures[1].guid == "bbbb", "layout %v: %v", i, m.textures[1])
			testing.expectf(t, m.textures[2].guid == "", "layout %v: %v", i, m.textures[2])
		}
		testing.expectf(t, abs(m.floats["_Glossiness"] - 0.15) < 1e-4, "layout %v: gloss %v", i, m.floats["_Glossiness"])
		testing.expectf(t, m.colors["_Color"] == {1, 0.5, 0.25, 1}, "layout %v: colour %v", i, m.colors["_Color"])
	}
}
