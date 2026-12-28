package tests

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/formats/model"
import "../src/formats/texture"
import "../src/usecases"

@(private = "file")
mdl_vtf :: proc(format, side: byte, payload: []byte) -> []byte {
	data := make([]byte, 80 + len(payload))
	copy(data[:4], "VTF\x00")
	data[4], data[8], data[12] = 7, 2, 80
	data[16], data[18], data[24] = side, side, 1
	data[52], data[56], data[57], data[63] = format, 1, 13, 1
	copy(data[80:], payload)
	return data
}

@(test)
mdl_vmt_maps_and_alpha_survive_import :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	path := join(root, "Models", "player", "group", "actor.mdl")
	dir := join(root, "Materials", "Models", "Heads")
	put_file(t, join(dir, "Glass.VMT"), `"VertexlitGeneric" {
		// $basetexture ignored
		"$BaseTexture" "models\heads\glasses.vtf"
		"$bumpmap" "Models/shared/normal"
		$nocull 1 $alphatest "1" $alphatestreference 0.25
	}`)
	put_file(t, join(dir, "Forehead.vmt"), `VertexLitGeneric {
		$basetexture models/heads/faceline $bumpmap models/shared/NORMAL
		$translucent 1 $alpha 0.5 "$color2" "[1 0.5 0]"
	}`)
	put_file(t, join(dir, "FaceLine.vmt"), `VertexLitGeneric { $basetexture models/heads/FaceLine }`)
	// VTF 7.2: one DXT1 thumbnail block before the DXT5 image.
	glass := mdl_vtf(15, 4, make([]byte, 24))
	glass[61], glass[62] = 4, 4
	glass[88], glass[97] = 97, 0xf8
	put_file(t, join(dir, "Glasses.VTF"), string(glass))
	put_file(t, join(dir, "FaceLine.vtf"), string(mdl_vtf(12, 1, {32, 64, 255, 255})))
	put_file(t, join(root, "Materials", "Models", "shared", "normal.vtf"), string(mdl_vtf(0, 1, {128, 128, 255, 255})))
	scene := model.Scene{materials = {{name = "Glass"}, {name = "Forehead"}, {name = "FaceLine"}}}
	src, embedded, notes := usecases.mdl_materials(adapters.os_services(), path, {"missing", `models\heads\`}, &scene)
	testing.expectf(t, len(notes) == 0, "Material lookup failed: %v", notes)
	if !testing.expect_value(t, len(embedded), 3) || !testing.expect_value(t, len(scene.textures), 2) {
		return
	}
	g, f := scene.materials[0], scene.materials[1]
	testing.expect(t, g.double_sided && g.alpha == .Mask && g.alpha_cutoff == 0.25)
	testing.expect(t, src[0].double_sided && src[0].alpha_test && src[0].alpha_cutoff == 0.25)
	testing.expect(t, strings.has_suffix(src[0].color_texture, "/Glasses.png"))
	testing.expect(t, strings.has_suffix(src[0].normal_texture, "/normal.png") && src[0].normal_texture == src[1].normal_texture)
	testing.expect(t, f.alpha == .Blend && src[1].translucent && src[1].opacity_factor == 0.5)
	// Half as bright as it is seen is less than a quarter of the light.
	testing.expectf(t, f.base_color.r == 1 && abs(f.base_color.g - 0.21404) < 0.001 && f.base_color.b == 0 && f.base_color.a == 0.5, "%v", f.base_color)
	testing.expect(t, f.texture == scene.materials[2].texture && g.texture != f.texture)
	testing.expect(t, strings.has_suffix(src[1].color_texture, "/FaceLine.png") && src[1].color_texture == src[2].color_texture)
	for mat, i in scene.materials[:2] {
		if !testing.expect(t, mat.texture >= 0 && mat.texture < len(scene.textures)) {
			continue
		}
		image := scene.textures[mat.texture]
		testing.expect_value(t, image.path, src[i].color_texture)
		decoded, ok := texture.decode(image.data, image.path)
		if testing.expect(t, ok) {
			p := decoded.pixels
			want := [2][4]u8{{255, 0, 0, 97}, {255, 64, 32, 255}}
			testing.expect_value(t, [4]u8{p[0], p[1], p[2], p[3]}, want[i])
		}
	}
}

@(test)
mdl_materials_stay_in_addon :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	path := join(root, "models", "actor.mdl")
	dir := join(root, "materials")
	put_file(t, join(root, "other", "secret.vtf"), string(mdl_vtf(0, 1, {10, 20, 30, 255})))
	put_file(t, join(dir, "escape.vmt"), `VertexLitGeneric { "$basetexture" "..\other\secret" $bumpmap linked/secret }`)
	put_file(t, join(root, "outside.vmt"), `VertexLitGeneric { $nocull 1 }`)
	when ODIN_OS != .Windows {
		testing.expect_value(t, os.symlink(join(root, "other"), join(dir, "linked")), nil)
	}
	scene := model.Scene{materials = {{name = "escape"}, {name = "../outside"}, {name = "outside"}}}
	src, embedded, notes := usecases.mdl_materials(adapters.os_services(), path, {"..", ""}, &scene)
	testing.expect(t, len(notes) > 0 && len(embedded) == 0 && len(scene.textures) == 0)
	testing.expect(t, src[0].color_texture == "" && src[0].normal_texture == "" && scene.materials[0].texture == -1)
	testing.expect(t, !src[1].double_sided && !src[2].double_sided)
}

@(test)
mdl_vtf_resource_mips_and_bounds :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// Two frames at each mip, at an explicit resource offset past padding.
	data := mdl_vtf(13, 4, make([]byte, 16 + 32))
	data[8], data[12], data[24], data[56] = 5, 88, 2, 2
	data[68], data[80], data[84] = 1, 0x30, 96
	data[112], data[113] = 0xe0, 0x07
	img, ok := texture.decode_vtf(data)
	if testing.expect(t, ok) {
		testing.expect_value(t, img.pixels[1], u8(255))
	}
	for size in ([?]int{0, 63, 80, 87, 96, 127}) {
		_, valid := texture.decode_vtf(data[:size])
		testing.expectf(t, !valid, "Accepted %d bytes of a truncated VTF", size)
	}
	data[84] = 40
	_, inside := texture.decode_vtf(data)
	testing.expect(t, !inside)
	data[84], data[56] = 96, 255
	_, excessive := texture.decode_vtf(data)
	testing.expect(t, !excessive)
	dxt3 := mdl_vtf(14, 4, make([]byte, 16))
	dxt3[80], dxt3[88] = 0x35, 0x1f
	blue, decoded := texture.decode_vtf(dxt3)
	if testing.expect(t, decoded) {
		testing.expect(t, blue.pixels[2] == 255 && blue.pixels[3] == 85 && blue.pixels[7] == 51)
	}
}
