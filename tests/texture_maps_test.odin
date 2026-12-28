// New models keep every map their file's materials have, whichever tool
// writes them.
package tests

import "core:fmt"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/formats/gltf"
import "../src/formats/model"
import "../src/formats/texture"
import "../src/usecases"

@(private = "file")
flat_png :: proc(color: [4]u8, size := 8) -> string {
	pixels := make([]u8, size * size * 4)
	for i in 0 ..< size * size {
		for c, k in color {
			pixels[i * 4 + k] = c
		}
	}
	return string(texture.encode_png(model.Image{width = size, height = size, pixels = pixels}))
}

// A plate or a ball, drawn once with each of the materials given. Its
// images are m0.png, m1.png, ... beside it, or embedded.
@(private = "file")
plate :: proc(materials: string, count, images: int, embedded: []string = nil, ball := false) -> string {
	positions := make([dynamic][3]f32)
	uvs := make([dynamic][2]f32)
	indices := make([dynamic]u16)
	if ball {
		ROWS, COLUMNS :: 16, 24
		for row in 0 ..= ROWS {
			for column in 0 ..= COLUMNS {
				u, v := f32(column) / COLUMNS, f32(row) / ROWS
				turn, rise := f32(column % COLUMNS) / COLUMNS * math.TAU, v * math.PI
				ring := row == 0 || row == ROWS ? 0 : math.sin(rise)
				append(&positions, [3]f32{ring * math.cos(turn), math.cos(rise), ring * math.sin(turn)} * 0.5)
				append(&uvs, [2]f32{u, v})
				if row < ROWS && column < COLUMNS {
					a := u16(row * (COLUMNS + 1) + column)
					b := a + COLUMNS + 1
					if row > 0 {
						append(&indices, a, a + 1, b)
					}
					if row < ROWS - 1 {
						append(&indices, a + 1, b + 1, b)
					}
				}
			}
		}
	} else {
		append(&positions, [3]f32{0, 0, 0}, [3]f32{1, 0, 0}, [3]f32{1, 1, 0}, [3]f32{0, 1, 0.2})
		append(&uvs, [2]f32{0, 0}, [2]f32{1, 0}, [2]f32{1, 1}, [2]f32{0, 1})
		append(&indices, 0, 1, 2, 0, 2, 3)
	}
	data := make([dynamic]byte)
	append(&data, ..mem.slice_to_bytes(positions[:]))
	append(&data, ..mem.slice_to_bytes(uvs[:]))
	append(&data, ..mem.slice_to_bytes(indices[:]))
	views := strings.builder_make()
	n := len(positions)
	fmt.sbprintf(&views, `{{"buffer":0,"byteLength":%d}},{{"buffer":0,"byteOffset":%d,"byteLength":%d}},{{"buffer":0,"byteOffset":%d,"byteLength":%d}}`, n * 12, n * 12, n * 8, n * 20, len(indices) * 2)
	pictures, textures := strings.builder_make(), strings.builder_make()
	for i in 0 ..< images {
		comma := i > 0 ? "," : ""
		fmt.sbprintf(&textures, `%s{{"source":%d}}`, comma, i)
		if i < len(embedded) {
			for len(data) % 4 != 0 {
				append(&data, 0)
			}
			fmt.sbprintf(&views, `,{{"buffer":0,"byteOffset":%d,"byteLength":%d}}`, len(data), len(embedded[i]))
			append(&data, embedded[i])
			fmt.sbprintf(&pictures, `%s{{"bufferView":%d,"mimeType":"image/png"}}`, comma, 3 + i)
		} else {
			fmt.sbprintf(&pictures, `%s{{"uri":"m%d.png"}}`, comma, i)
		}
	}
	for len(data) % 4 != 0 {
		append(&data, 0)
	}
	primitives := strings.builder_make()
	for i in 0 ..< count {
		fmt.sbprintf(&primitives, `%s{{"attributes":{{"POSITION":0,"TEXCOORD_0":1}},"indices":2,"material":%d}}`, i > 0 ? "," : "", i)
	}
	doc := fmt.aprintf(
		`{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0]}}],"nodes":[{{"mesh":0,"name":"plate"}}],"images":[%s],"textures":[%s],"materials":[%s],"meshes":[{{"primitives":[%s]}}],"buffers":[{{"byteLength":%d}}],"bufferViews":[%s],"accessors":[{{"bufferView":0,"componentType":5126,"count":%d,"type":"VEC3","min":[-1,-1,-1],"max":[1,1,1]}},{{"bufferView":1,"componentType":5126,"count":%d,"type":"VEC2"}},{{"bufferView":2,"componentType":5123,"count":%d,"type":"SCALAR"}}]}}`,
		strings.to_string(pictures), strings.to_string(textures), materials, strings.to_string(primitives), len(data), strings.to_string(views), n, n, len(indices),
	)
	return string(gltf.write_glb(transmute([]byte)doc, data[:], context.allocator))
}

@(private = "file")
IMAGES := [5][4]u8{{200, 40, 30, 255}, {128, 128, 255, 255}, {0, 64, 192, 255}, {90, 90, 90, 255}, {10, 250, 20, 255}}

@(private = "file")
FULL :: `{"name":"Hull","pbrMetallicRoughness":{"baseColorTexture":{"index":0},"metallicRoughnessTexture":{"index":2}},"normalTexture":{"index":1},"occlusionTexture":{"index":3},"emissiveTexture":{"index":4},"emissiveFactor":[1,1,1],"extensions":{"KHR_materials_emissive_strength":{"emissiveStrength":4}}}`

// The first pixel of a texture a material names, with the material's folder.
@(private = "file")
pixel_of :: proc(t: ^testing.T, assets, vmat, field: string) -> [4]u8 {
	start := strings.index(vmat, fmt.tprintf("\t%s \"", field))
	if !testing.expectf(t, start >= 0, "no %s in %s", field, vmat) {
		return {}
	}
	rest := vmat[start + len(field) + 3:]
	path := join(assets, rest[:strings.index_byte(rest, '"')])
	data, _ := os.read_entire_file(path, context.allocator)
	img, ok := texture.decode(data, path, max(int), context.allocator)
	if !testing.expectf(t, ok, "%s names %s, which is not there", field, path) {
		return {}
	}
	return {img.pixels[0], img.pixels[1], img.pixels[2], img.pixels[3]}
}

@(private = "file")
expect_all_maps :: proc(t: ^testing.T, assets, vmat: string) {
	if !testing.expectf(t, os.exists(vmat), "%s is not written", vmat) {
		return
	}
	text := read_text(vmat)
	testing.expect_value(t, pixel_of(t, assets, text, "TextureColor").rgb, IMAGES[0].rgb)
	testing.expect_value(t, pixel_of(t, assets, text, "TextureNormal").rgb, IMAGES[1].rgb)
	// glTF has roughness in green and metalness in blue.
	testing.expect_value(t, pixel_of(t, assets, text, "TextureRoughness").r, IMAGES[2].g)
	testing.expect_value(t, pixel_of(t, assets, text, "TextureMetalness").r, IMAGES[2].b)
	testing.expect_value(t, pixel_of(t, assets, text, "TextureAmbientOcclusion").r, IMAGES[3].r)
	testing.expect_value(t, pixel_of(t, assets, text, "TextureSelfIllumMask").rgb, IMAGES[4].rgb)
	for line in ([]string{"F_METALNESS_TEXTURE 1", "F_SELF_ILLUM 1", "g_flSelfIllumBrightness \"2\""}) {
		testing.expectf(t, strings.contains(text, line), "no %s in %s", line, text)
	}
}

@(private = "file")
project :: proc(t: ^testing.T) -> (dir, assets: string) {
	dir = temp_folder(t)
	put_file(t, join(dir, "game.sbproj"), `{"Title": "Game", "Type": "game", "Org": "local", "Ident": "game"}`)
	for image, i in IMAGES {
		put_file(t, join(dir, "in", fmt.tprintf("m%d.png", i)), flat_png(image))
	}
	return dir, join(dir, "Assets")
}

// Beside the model or embedded in it, and named so that two materials share
// their images.
@(test)
a_new_model_keeps_every_map :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, assets := project(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	two := strings.concatenate({FULL, ",", strings.concatenate({`{"name":"Copy"`, FULL[len(`{"name":"Hull"`):]})})
	inside := make([]string, len(IMAGES))
	for image, i in IMAGES {
		inside[i] = flat_png(image)
	}
	put_file(t, join(dir, "in", "beside.glb"), plate(two, 2, len(IMAGES)))
	put_file(t, join(dir, "in", "inside.glb"), plate(two, 2, len(IMAGES), inside))
	for name in ([]string{"beside", "inside"}) {
		result, error := usecases.retarget_export(s, join(dir, "in", fmt.tprintf("%s.glb", name)), join(assets, "Props", fmt.tprintf("%s.vmdl", name)), {static_meshes = true})
		if !testing.expect_value(t, error, "") {
			continue
		}
		materials := join(assets, "Props", name, "materials")
		expect_all_maps(t, assets, join(materials, "hull.vmat"))
		expect_all_maps(t, assets, join(materials, "copy.vmat"))
		// Every file said is there, and each shared map only once.
		maps := 0
		for f in result.files {
			testing.expectf(t, os.exists(f.path), "%s was said and is not there", f.path)
			maps += filepath.base(filepath.dir(f.path)) == "textures" ? 1 : 0
		}
		testing.expect_value(t, maps, 5)
	}
}

// LODs and Breakable Props write the new model through the same step.
@(test)
lods_and_breakables_keep_every_map :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, assets := project(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	file := join(dir, "in", "ball.glb")
	put_file(t, file, plate(FULL, 1, len(IMAGES), ball = true))
	{
		session, error := usecases.lod_open(s, file, "")
		testing.expect_value(t, error, "")
		result := usecases.lod_build(session, {max_error = usecases.LOD_MAX_ERROR})
		testing.expect(t, len(result.levels) > 0)
		_, error = usecases.lod_write(s, session, result, {to = join(assets, "lods.vmdl")}, "")
		testing.expect_value(t, error, "")
		expect_all_maps(t, assets, join(assets, "lods", "materials", "hull.vmat"))
	}
	{
		session, error := usecases.breakable_open(s, file, "")
		testing.expect_value(t, error, "")
		settings := usecases.breakable_preset(.Crate, session.settings)
		result := usecases.breakable_build(session, settings)
		_, error = usecases.breakable_write(s, session, settings, result, {to = join(assets, "breaks.vmdl")}, "")
		testing.expect_value(t, error, "")
		expect_all_maps(t, assets, join(assets, "breaks", "materials", "hull.vmat"))
	}
}

// Numbers without a map, a map a file names and lacks, and a material that
// has its colour only: what is written says no more than the file does.
@(test)
maps_that_are_not_there_are_not_made_up :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, assets := project(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	file := join(dir, "in", "plate.glb")
	put_file(t, file, plate(`{"name":"plain","pbrMetallicRoughness":{"baseColorTexture":{"index":0},"metallicFactor":0}},{"name":"bumpy","pbrMetallicRoughness":{"baseColorTexture":{"index":0},"metallicFactor":0.25,"roughnessFactor":0.5},"normalTexture":{"index":1}},{"name":"gone","pbrMetallicRoughness":{"baseColorTexture":{"index":0},"metallicFactor":0},"normalTexture":{"index":5}}`, 3, 6))
	result, error := usecases.retarget_export(s, file, join(assets, "plate.vmdl"), {static_meshes = true})
	if !testing.expect_value(t, error, "") {
		return
	}
	materials := join(assets, "plate", "materials")
	plain := read_text(join(materials, "plain.vmat"))
	testing.expect(t, strings.contains(plain, `TextureNormal "materials/default/default_normal.tga"`) && !strings.contains(plain, "textures/"))
	bumpy := read_text(join(materials, "bumpy.vmat"))
	testing.expect_value(t, pixel_of(t, assets, bumpy, "TextureNormal").rgb, IMAGES[1].rgb)
	testing.expect(t, strings.contains(bumpy, `TextureRoughness "[0.5 0.5 0.5 0]"`) && strings.contains(bumpy, `g_flMetalness "0.25"`) && !strings.contains(bumpy, "F_METALNESS_TEXTURE") && !strings.contains(bumpy, "F_SELF_ILLUM"))
	testing.expect(t, slice.contains(result.notes, "texture m5.png was not found"))
	gone := read_text(join(materials, "gone.vmat"))
	testing.expect(t, strings.contains(gone, `TextureNormal "materials/default/default_normal.tga"`))
}

// A map that is damaged or of a kind that cannot be read costs that map, not
// the model; one whose file is gone is said, and its numbers are not used.
@(test)
a_map_that_cannot_be_read_leaves_the_rest :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, assets := project(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	for i in ([]int{1, 2, 4}) {
		put_file(t, join(dir, "in", fmt.tprintf("m%d.png", i)), "not a picture")
	}
	file := join(dir, "in", "plate.glb")
	put_file(t, file, plate(strings.concatenate({FULL, `,{"name":"gone","pbrMetallicRoughness":{"baseColorTexture":{"index":0},"metallicRoughnessTexture":{"index":5}},"occlusionTexture":{"index":3}}`}), 2, 6))
	result, error := usecases.retarget_export(s, file, join(assets, "plate.vmdl"), {static_meshes = true})
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect(t, os.exists(join(assets, "plate.vmdl")))
	for f in result.files {
		testing.expectf(t, os.exists(f.path), "%s was said and is not there", f.path)
	}
	hull := read_text(join(assets, "plate", "materials", "hull.vmat"))
	testing.expect_value(t, pixel_of(t, assets, hull, "TextureColor").rgb, IMAGES[0].rgb)
	testing.expect_value(t, pixel_of(t, assets, hull, "TextureAmbientOcclusion").r, IMAGES[3].r)
	testing.expectf(t, strings.contains(hull, `TextureNormal "materials/default/default_normal.tga"`) && strings.contains(hull, `TextureRoughness "materials/default/default_rough.tga"`), "%s", hull)
	for line in ([]string{"F_SELF_ILLUM", "TextureMetalness", "g_flMetalness"}) {
		testing.expectf(t, !strings.contains(hull, line), "%s is in %s", line, hull)
	}
	gone := read_text(join(assets, "plate", "materials", "gone.vmat"))
	testing.expectf(t, !strings.contains(gone, "Metalness"), "%s", gone)
	notes := strings.join(result.notes, "\n")
	for said in ([]string{"normal map is left out", "roughness map is left out", "self illum map is left out", "texture m5.png was not found"}) {
		testing.expectf(t, strings.contains(notes, said), "%q is not said in: %s", said, notes)
	}
}

// A glow whose picture is gone is no glow over the whole model; one that never
// had a picture stays.
@(test)
a_missing_glow_picture_does_not_light_the_model :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, assets := project(t)
	defer os.remove_all(dir)
	_ = os.remove(join(dir, "in", "m4.png"))
	file := join(dir, "in", "plate.glb")
	put_file(t, file, plate(strings.concatenate({FULL, `,{"name":"lamp","pbrMetallicRoughness":{"baseColorTexture":{"index":0}},"emissiveFactor":[1,0.5,0]}`}), 2, len(IMAGES)))
	s := adapters.os_services()
	result, error := usecases.retarget_export(s, file, join(assets, "plate.vmdl"), {static_meshes = true})
	testing.expect_value(t, error, "")
	hull := read_text(join(assets, "plate", "materials", "hull.vmat"))
	testing.expectf(t, strings.contains(hull, "hull_normal") || strings.contains(hull, "m1_normal"), "%s", hull)
	testing.expectf(t, !strings.contains(hull, "F_SELF_ILLUM") && !strings.contains(hull, "SelfIllum"), "%s", hull)
	testing.expect(t, slice.contains(result.notes, "texture m4.png was not found"))
	lamp := read_text(join(assets, "plate", "materials", "lamp.vmat"))
	testing.expectf(t, strings.contains(lamp, "F_SELF_ILLUM 1") && strings.contains(lamp, `TextureSelfIllumMask "[1 1 1 0]"`), "%s", lamp)
	// The Material converter reads it by the same rule.
	session, scan_error := usecases.material_scan(s, {file})
	testing.expect_value(t, scan_error, "")
	for m in session.materials {
		testing.expect_value(t, m.emissive_color != {}, m.name == "lamp")
	}
}

// Dead links take nothing from other models' pictures around them.
@(test)
dead_links_take_no_other_models_maps :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	put_file(t, join(dir, "game.sbproj"), `{"Title": "Game", "Type": "game", "Org": "local", "Ident": "game"}`)
	file := join(dir, "in", "gun.glb")
	put_file(t, file, plate(FULL, 1, len(IMAGES)))
	put_file(t, join(dir, "in", "brick_color.png"), flat_png(IMAGES[0]))
	put_file(t, join(dir, "in", "brick_normal.png"), flat_png(IMAGES[1]))
	_, error := usecases.retarget_export(adapters.os_services(), file, join(dir, "Assets", "gun.vmdl"), {static_meshes = true})
	testing.expect_value(t, error, "")
	text := read_text(join(dir, "Assets", "gun", "materials", "hull.vmat"))
	testing.expectf(t, text != "" && !strings.contains(text, "brick") && !strings.contains(text, "textures/"), "%s", text)
}

// Materials with no name, or the same one, keep their own maps, and so do
// embedded pictures that share a name.
@(test)
materials_without_names_keep_their_own_maps :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, assets := project(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	inside := make([]string, len(IMAGES))
	for image, i in IMAGES {
		inside[i] = flat_png(image)
	}
	for name, k in ([]string{"", `"name":"same",`}) {
		material :: proc(name: string, normal: int) -> string {
			return fmt.aprintf(`{{%s"pbrMetallicRoughness":{{"baseColorFactor":[0.5,0.2,0.1,1],"metallicFactor":0}},"occlusionTexture":{{"index":%d}}}}`, name, normal)
		}
		text := plate(strings.concatenate({material(name, 0), ",", material(name, 2), ",", material(name, 3)}), 3, len(IMAGES), inside)
		file := join(dir, "in", fmt.tprintf("n%d.glb", k))
		put_file(t, file, text)
		_, error := usecases.retarget_export(s, file, join(assets, fmt.tprintf("n%d.vmdl", k)), {static_meshes = true})
		testing.expect_value(t, error, "")
		folder := join(assets, fmt.tprintf("n%d", k), "materials")
		base := k == 0 ? "material" : "same"
		for image, i in ([]int{0, 2, 3}) {
			vmats, _ := filepath.glob(join(folder, fmt.tprintf("%s*.vmat", base)), context.allocator)
			if !testing.expect_value(t, len(vmats), 3) {
				return
			}
			slice.sort(vmats)
			testing.expect_value(t, pixel_of(t, assets, read_text(vmats[i]), "TextureAmbientOcclusion").r, IMAGES[image].r)
		}
	}
}

// The specular-glossiness of older files: its factors count once.
@(test)
specular_glossiness_is_tinted_once :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, assets := project(t)
	defer os.remove_all(dir)
	file := join(dir, "in", "old.glb")
	put_file(t, join(dir, "in", "m0.png"), flat_png({255, 255, 255, 255}))
	put_file(t, file, plate(`{"name":"old","extensions":{"KHR_materials_pbrSpecularGlossiness":{"diffuseFactor":[0.5,0.5,0.5,1],"diffuseTexture":{"index":0},"specularFactor":[0,0,0],"glossinessFactor":0.4}}}`, 1, 1))
	_, error := usecases.retarget_export(adapters.os_services(), file, join(assets, "old.vmdl"), {static_meshes = true})
	testing.expect_value(t, error, "")
	text := read_text(join(assets, "old", "materials", "old.vmat"))
	// 0.5 in linear over the 0.96 that does not shine: 191 of 255 in the
	// picture, and 137 if it counted twice.
	color := pixel_of(t, assets, text, "TextureColor")
	testing.expectf(t, color.r >= 189 && color.r <= 193, "%v", color)
	testing.expectf(t, !strings.contains(text, "g_vColorTint") && strings.contains(text, `TextureRoughness "[0.6`), "%s", text)
}
