package tests

import "core:encoding/endian"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/formats/dmx"
import "../src/formats/fbx"
import "../src/formats/gma"
import "../src/formats/gltf"
import "../src/usecases"

@(private = "file")
gmod_convert_test_vtf :: proc(rgba: [4]u8) -> []byte {
	data := make([]byte, 84)
	copy(data[:4], "VTF\x00")
	data[4], data[8], data[12] = 7, 2, 80
	data[16], data[18], data[24] = 1, 1, 1
	data[52], data[56], data[57], data[63] = 0, 1, 13, 1
	data[80], data[81], data[82], data[83] = rgba[0], rgba[1], rgba[2], rgba[3]
	return data
}

// Synthetic MDL v48 + VVD + DX90.VTX fixture with:
// - 2 bones (single or dual root), bone 1 rotated by 90 deg around Z
// - 2 body parts (body: 1 triangle; hats: 2 choices = mesh / blank)
// - 2 materials and 2 skin families (skin 0: [1, 0], skin 1: [0, 1])
@(private = "file")
gmod_convert_test_mdl :: proc(multi_root := false) -> (data, vvd, vtx: []byte) {
	words :: proc(dst: []byte, at: int, values: ..u32) {
		for value, i in values {
			endian.put_u32(dst[at + 4 * i:], .Little, value)
		}
	}
	put_f32 :: proc(dst: []byte, at: int, values: ..f32) {
		for value, i in values {
			endian.put_u32(dst[at + 4 * i:], .Little, transmute(u32)value)
		}
	}

	data = make([]byte, 1800)
	copy(data, "IDST")
	words(data, 4, 48, 777)
	words(data, 76, 1800)
	words(data, 156, 2, 240)

	// Bone 0: "ValveBiped.Bip01_Pelvis", parent -1, pos (0, 0, 10)
	words(data, 240, 1540 - 240, 0xffffffff)
	put_f32(data, 240 + 32, 0, 0, 10)
	put_f32(data, 240 + 44, 0, 0, 0, 1)

	// Bone 1: "arm_left", parent 0 (or -1), pos (2, 0, 4), 90 deg around Z
	words(data, 456, 1564 - 456, multi_root ? 0xffffffff : 0)
	put_f32(data, 456 + 32, 2, 0, 4)
	s := math.sin(f32(math.PI / 4))
	c := math.cos(f32(math.PI / 4))
	put_f32(data, 456 + 44, 0, 0, s, c)

	copy(data[1540:], "ValveBiped.Bip01_Pelvis\x00arm_left\x00")

	// Materials & skins
	words(data, 204, 2, 672, 1, 800, 2, 2, 808)
	words(data, 672, 1580 - 672)
	words(data, 736, 1586 - 736)
	words(data, 800, 1592)
	endian.put_u16(data[808:], .Little, 1)
	endian.put_u16(data[810:], .Little, 0)
	endian.put_u16(data[812:], .Little, 0)
	endian.put_u16(data[814:], .Little, 1)
	copy(data[1580:], "shirt\x00boots\x00models\\hero\\\x00")

	// 2 body parts at 816
	words(data, 232, 2, 816)
	words(data, 816, 1610 - 816, 1, 0, 848 - 816)
	words(data, 832, 1615 - 832, 2, 0, 996 - 832)
	copy(data[1610:], "body\x00hats\x00")

	// Model 0 ("body.smd") at 848: nummeshes=1, meshindex=1300-848
	copy(data[848:], "body.smd")
	words(data, 848 + 72, 1, 1300 - 848, 3, 0)
	// Model 1 ("hat_cap.smd") at 996: nummeshes=1, meshindex=1416-996
	copy(data[996:], "hat_cap.smd")
	words(data, 996 + 72, 1, 1416 - 996, 3, 3*48)
	// Model 2 ("blank") at 1144: nummeshes=0, numvertices=0
	copy(data[1144:], "blank")

	// Mesh 0 at 1300: material=0, modelindex=848-1300, numvertices=3, vertexoffset=0
	words(data, 1300, 0, transmute(u32)i32(848 - 1300), 3, 0)
	// Mesh offsets are local to each model.
	words(data, 1416, 1, transmute(u32)i32(996 - 1416), 3, 0)

	// VVD: 6 vertices (48 bytes each) at offset 88
	vvd = make([]byte, 88 + 6 * 48)
	copy(vvd, "IDSV")
	words(vvd, 4, 4, 777, 1, 6)
	words(vvd, 56, 88)
	pts := [6][3]f32{
		{0, 0, 0},
		{2, 0, 0},
		{0, 2, 10},
		{0, 0, 12},
		{1, 0, 12},
		{0, 1, 14},
	}
	uvs := [6][2]f32{
		{0.0, 0.25},
		{0.5, 0.25},
		{0.0, 0.75},
		{0.25, 0.0},
		{0.75, 0.0},
		{0.25, 0.5},
	}
	for i in 0 ..< 6 {
		at := 88 + 48 * i
		if i < 3 {
			put_f32(vvd, at, 0.75, 0.25, 0)
			vvd[at + 12], vvd[at + 13], vvd[at + 14], vvd[at + 15] = 0, 1, 0, 2
		} else {
			put_f32(vvd, at, 1, 0, 0)
			vvd[at + 12], vvd[at + 15] = 1, 1
		}
		put_f32(vvd, at + 16, pts[i].x, pts[i].y, pts[i].z)
		put_f32(vvd, at + 28, 0, 1, 0)
		put_f32(vvd, at + 40, uvs[i].x, uvs[i].y)
	}

	vtx = make([]byte, 288)
	words(vtx, 0, 7, 24, 0, 3, 777, 1, 0, 2, 36)
	words(vtx, 36, 1, 16)
	words(vtx, 44, 2, 16)
	words(vtx, 52, 1, 24)
	words(vtx, 60, 1, 28)
	words(vtx, 76, 1, 24)
	words(vtx, 88, 1, 21)
	words(vtx, 100, 1, 18)
	words(vtx, 109, 1, 34)
	words(vtx, 118, 3, 104, 3, 131, 1, 50)
	words(vtx, 143, 3, 112, 3, 139, 1, 52)
	words(vtx, 168, 3, 0, 3, 0)
	vtx[168 + 18] = 1
	words(vtx, 195, 3, 0, 3, 0)
	vtx[195 + 18] = 1
	for id, i in ([]byte{0, 1, 2}) {
		vtx[222 + 9 * i + 4] = id
		endian.put_u16(vtx[249 + 2 * i:], .Little, u16(i))
		vtx[255 + 9 * i + 4] = id
		endian.put_u16(vtx[282 + 2 * i:], .Little, u16(i))
	}
	return
}

@(test)
gmod_convert_preserves_source_bones_variants_and_textures :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()

	put_file(t, join(root, "test.sbproj"), `{"Title":"Test"}`)
	dest := join(root, "Assets", "imports")
	_ = os.make_directory_all(dest)

	mdl_bytes, vvd_bytes, vtx_bytes := gmod_convert_test_mdl(false)
	vmt_bytes := transmute([]byte)string(`"VertexLitGeneric" {
		"$basetexture" "models/hero/boots_color"
		"$bumpmap" "models/hero/boots_missing_normal"
		"$alphatest" "1"
	}`)
	vtf_bytes := gmod_convert_test_vtf({200, 120, 40, 255})

	gma_path := join(root, "hero_addon.gma")
	archive := build_synthetic_gma(3, nil, []gma.Entry{
		{path = "models/hero/hero.mdl", data = mdl_bytes},
		{path = "models/hero/hero.vvd", data = vvd_bytes},
		{path = "models/hero/hero.dx90.vtx", data = vtx_bytes},
		{path = "materials/models/hero/boots.vmt", data = vmt_bytes},
		{path = "materials/models/hero/boots_color.vtf", data = vtf_bytes},
	}, true)
	testing.expect_value(t, os.write_entire_file(gma_path, archive), nil)

	res, err := usecases.gmod_extract(s, gma_path, dest, {.Fbx, .Glb, .Vmdl}, "")
	if !testing.expect_value(t, err, "") {
		return
	}
	testing.expect_value(t, res.models, 1)
	if !testing.expectf(t, res.converted == 1, "Conversion failed: %s", res.warnings) {return}
	testing.expect(t, strings.contains(res.warnings, "shirt"))
	testing.expect(t, strings.contains(res.warnings, "boots_missing_normal"))

	conv_dir := join(dest, "hero_addon_extracted", "converted", "hero")
	fbx_path := join(conv_dir, "hero.fbx")
	glb_path := join(conv_dir, "hero.glb")
	vmdl_path := join(conv_dir, "hero.vmdl")
	dmx_path := join(conv_dir, "hero.dmx")
	tex_dir := join(conv_dir, "hero_materials", "textures")
	testing.expect(t, os.exists(fbx_path))
	testing.expect(t, os.exists(glb_path))
	testing.expect(t, os.exists(vmdl_path))
	testing.expect(t, os.exists(dmx_path))
	testing.expect(t, os.exists(join(conv_dir, "hero_materials", "material_1_boots.vmat")))
	testing.expect(t, os.exists(tex_dir))

	// Check GLB preserves original bone names, hierarchy, weights, both bodygroup meshes, and embedded textures.
	glb_bytes, glb_err := os.read_entire_file(glb_path, context.allocator)
	testing.expect_value(t, glb_err, nil)
	glb_char, char_err := gltf.read_character(glb_bytes, "hero", glb_path, {}, strip_rig = false, bind_pose = true)
	if !testing.expect_value(t, char_err, "") {
		return
	}
	testing.expect_value(t, len(glb_char.existing_bones), 2)
	testing.expect_value(t, glb_char.existing_bones[0].name, "ValveBiped.Bip01_Pelvis")
	testing.expect_value(t, glb_char.existing_bones[1].name, "arm_left")
	testing.expect_value(t, glb_char.existing_bones[1].parent, 0)
	testing.expect_value(t, len(glb_char.meshes), 2)
	testing.expect(t, len(glb_char.embedded_textures) >= 1)
	testing.expect(t, abs(glb_char.existing_skin[0][0].weights[0] - 0.75) < 0.01)
	testing.expect(t, abs(glb_char.existing_skin[0][0].weights[1] - 0.25) < 0.01)

	// Check FBX preserves bone names, non-identity bind rotation, mesh grouping, and texture link.
	fbx_bytes, fbx_err := os.read_entire_file(fbx_path, context.allocator)
	testing.expect_value(t, fbx_err, nil)
	fbx_scene, fbx_read_err := fbx.read(fbx_bytes)
	if !testing.expect_value(t, fbx_read_err, "") {
		return
	}
	// The reader includes the FBX armature object above the two joints.
	bones := fbx_scene.skeleton.bones
	if !testing.expect_value(t, len(bones), 3) {return}
	testing.expect_value(t, bones[1].name, "ValveBiped.Bip01_Pelvis")
	testing.expect_value(t, bones[2].name, "arm_left")
	testing.expect_value(t, bones[2].parent, 1)
	testing.expect(t, abs(abs(bones[2].rest.rotation.w) - math.sqrt(f32(0.5))) < 0.001)
	testing.expect_value(t, len(fbx_scene.meshes), 2)

	fbx_char, fbx_char_err := fbx.read_character(fbx_bytes, "hero", fbx_path)
	if !testing.expect_value(t, fbx_char_err, "") {
		return
	}
	linked_tex := false
	for m in fbx_char.materials {
		if m.name == "boots" && strings.contains(m.color_texture, "hero_materials/textures/") {
			linked_tex = true
		}
	}
	testing.expect(t, linked_tex)

	// Check VMDL preserves bodygroups, material skin groups, and original bone names.
	vmdl_bytes, vmdl_err := os.read_entire_file(vmdl_path, context.allocator)
	testing.expect_value(t, vmdl_err, nil)
	vmdl_text := string(vmdl_bytes)
	testing.expect(t, strings.contains(vmdl_text, "ValveBiped.Bip01_Pelvis"))
	testing.expect(t, strings.contains(vmdl_text, "arm_left"))
	testing.expect(t, strings.contains(vmdl_text, "BodyGroupList"))
	testing.expect(t, strings.contains(vmdl_text, "hats"))
	testing.expect(t, strings.contains(vmdl_text, "MaterialGroupList"))
	testing.expect(t, strings.contains(vmdl_text, "skin_1"))

	// Check DMX parses with matching bones and meshes.
	dmx_bytes, dmx_err := os.read_entire_file(dmx_path, context.allocator)
	testing.expect_value(t, dmx_err, nil)
	scene, dmx_read_err := dmx.read(dmx_bytes)
	testing.expect_value(t, dmx_read_err, "")
	testing.expect_value(t, len(scene.skeleton.bones), 2)
	testing.expect_value(t, scene.skeleton.bones[0].name, "ValveBiped.Bip01_Pelvis")
	testing.expect_value(t, scene.skeleton.bones[1].name, "arm_left")
	testing.expect_value(t, len(scene.meshes), 2)
}

@(test)
gmod_convert_wraps_multi_root_skeleton_via_extract :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()

	dest := join(root, "outside")
	_ = os.make_directory_all(dest)

	mdl_bytes, vvd_bytes, vtx_bytes := gmod_convert_test_mdl(true)
	gma_path := join(root, "prop_addon.gma")
	archive := build_synthetic_gma(3, nil, []gma.Entry{
		{path = "models/prop/prop.mdl", data = mdl_bytes},
		{path = "models/prop/prop.vvd", data = vvd_bytes},
		{path = "models/prop/prop.dx90.vtx", data = vtx_bytes},
	}, true)
	testing.expect_value(t, os.write_entire_file(gma_path, archive), nil)

	res, err := usecases.gmod_extract(s, gma_path, dest, {.Fbx, .Glb}, "")
	if !testing.expect_value(t, err, "") {
		return
	}
	testing.expect_value(t, res.models, 1)
	if !testing.expectf(t, res.converted == 1, "Conversion failed: %s", res.warnings) {return}

	glb_path := join(dest, "prop_addon_extracted", "converted", "prop", "prop.glb")
	glb_bytes, glb_err := os.read_entire_file(glb_path, context.allocator)
	testing.expect_value(t, glb_err, nil)
	glb_char, char_err := gltf.read_character(glb_bytes, "prop", glb_path, {}, strip_rig = false, bind_pose = true)
	if !testing.expect_value(t, char_err, "") {
		return
	}
	testing.expect_value(t, len(glb_char.existing_bones), 3)
	testing.expect_value(t, glb_char.existing_bones[0].name, "armature_root")
	testing.expect_value(t, glb_char.existing_bones[1].name, "ValveBiped.Bip01_Pelvis")
	testing.expect_value(t, glb_char.existing_bones[1].parent, 0)
	testing.expect_value(t, glb_char.existing_bones[2].name, "arm_left")
	testing.expect_value(t, glb_char.existing_bones[2].parent, 0)
}
