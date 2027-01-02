package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import ui "../src/domain/unityimport"
import "../src/formats/texture"
import uf "../src/formats/unity"
import "../src/usecases"

@(test)
unity_import_scope_and_loose_assets :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	folder := join(dir, "project", "Assets", "Props")
	put_file(t, join(folder, "Oak.mat"), `%YAML 1.1
--- !u!21 &2100000
Material:
  m_Name: Oak
  m_SavedProperties:
    m_Floats:
    - _Glossiness: 0.25
`)
	put_file(t, join(folder, "Oak.mat.meta"), "guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n")
	put_file(t, join(folder, "Gone.fbx.meta"), "guid: bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n")
	put_file(t, join(dir, "project", "Assets", "PropsOld", "Pine.mat"), "bad material")
	put_file(t, join(dir, "project", "Assets", "PropsOld", "Pine.mat.meta"), "guid: cccccccccccccccccccccccccccccccc\n")
	src, open_error := usecases.unity_open(s, folder)
	testing.expect_value(t, open_error, "")
	if !testing.expect_value(t, len(src.catalog.assets), 1) {
		return
	}
	testing.expect_value(t, src.catalog.assets[0].path, "Assets/Props/Oak.mat")
	testing.expect(t, "cccccccccccccccccccccccccccccccc" in src.guids)

	project := join(dir, "out", "game.sbproj")
	put_file(t, project, "{}")
	plan, plan_error := usecases.unity_import(s, &src, {to = project, dry_run = true})
	testing.expect_value(t, plan_error, "")
	testing.expect_value(t, plan.materials, 1)
	testing.expect(t, s.files.kind(plan.folder) == .Missing)
	result, error := usecases.unity_import(s, &src, {to = project})
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(result.errors), 0)
	testing.expect(t, s.files.kind(join(dir, "out", "Assets", "unity", "props", "props", "oak.vmat")) == .File)
	testing.expect(t, strings.contains(read_text(result.report), "1 materials"))

	loose := join(dir, "loose")
	put_file(t, join(loose, "Empty.mat"), "bad material")
	put_file(t, join(loose, "Empty.mat.meta"), "guid: dddddddddddddddddddddddddddddddd\n")
	pack, err := usecases.unity_open(s, loose)
	testing.expect_value(t, err, "")
	if !testing.expect_value(t, len(pack.catalog.assets), 1) {
		return
	}
	testing.expect_value(t, pack.catalog.assets[0].path, "Empty.mat")
	failed, fail_error := usecases.unity_import(s, &pack, {to = project})
	testing.expect_value(t, fail_error, "")
	testing.expect(t, len(failed.errors) > 0 && strings.contains(read_text(failed.report), "Empty.mat"))
}

// A texture by itself is what its import settings say, else what its name does:
// a normal map taken for a colour made a blue wall.
@(test)
unity_loose_textures_are_what_they_are :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	pixels := make([]u8, 8 * 8 * 4)
	for i in 0 ..< len(pixels) / 4 {
		copy(pixels[4 * i:], []u8{u8(120 + i % 16), u8(120 + i / 8), 250, 255})
	}
	png := string(texture.encode_png({width = 8, height = 8, pixels = pixels}))
	cases := [?]struct {
		name, settings: string,
		slot:           string,
	} {
		{"wall_albedo", "", "TextureColor"},
		{"wall_normal", "", "TextureNormal"},
		{"stones", "  textureType: 1\n", "TextureNormal"},
		{"icon_normal", "  textureType: 8\n", "TextureColor"},
		{"door_metal", "  textureType: 0\n  sRGBTexture: 1\n", "TextureColor"},
		{"letter_n", "  textureType: 0\n  sRGBTexture: 1\n", "TextureColor"},
		{"wall_n", "  textureType: 0\n  sRGBTexture: 0\n", "TextureNormal"},
		{"wall_roughness", "  textureType: 0\n  sRGBTexture: 0\n", "TextureRoughness"},
	}
	for c, i in cases {
		put_file(t, join(dir, "town", "Assets", strings.concatenate({c.name, ".png"})), png)
		put_file(t, join(dir, "town", "Assets", strings.concatenate({c.name, ".png.meta"})), fmt.tprintf("fileFormatVersion: 2\nguid: %032x\nTextureImporter:\n%s", i + 1, c.settings))
	}
	project := join(dir, "out", "game.sbproj")
	put_file(t, project, "{}")
	src, open_error := usecases.unity_open(s, join(dir, "town"))
	testing.expect_value(t, open_error, "")
	// Ticked, as all in sight leaves loose textures out.
	ids := make([dynamic]string)
	for a in src.catalog.assets {
		append(&ids, a.id)
	}
	testing.expect_value(t, len(ids), len(cases))
	result, error := usecases.unity_import(s, &src, {to = project, assets = ids[:]})
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(result.errors), 0)
	for c in cases {
		text := read_text(join(result.folder, strings.concatenate({c.name, ".vmat"})))
		for slot in ([?]string{"TextureColor", "TextureNormal", "TextureRoughness"}) {
			at := strings.index(text, strings.concatenate({slot, " "}))
			line := at < 0 ? "" : strings.split_lines(text[at:])[0]
			testing.expectf(t, strings.contains(line, ".png") == (slot == c.slot), "%s: %s", c.name, line)
		}
	}
}

// Documents, headers, nested maps and sequences, flow references and quoted
// scalars, as Unity's editor writes them.
@(test)
unity_yaml_reads_documents :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	text := `%YAML 1.1
%TAG !u! tag:unity3d.com,2011:
--- !u!1 &100
GameObject:
  m_Name: 'Crate: big'
  m_Component:
  - component: {fileID: 200}
  - component: {fileID: 300}
  m_IsActive: 1
--- !u!4 &200 stripped
Transform:
  m_LocalPosition: {x: 1.5, y: -2, z: 3}
  m_Children: []
  m_Father: {fileID: 0}
--- !u!23 &300
MeshRenderer:
  m_PrefabParentObject: {fileID: 2300000, guid: 0123456789abcdef0123456789abcdef,
    type: 2}
  m_GameObject: {fileID: 100}
  m_Materials:
  - {fileID: 2100000, guid: 0123456789abcdef0123456789abcdef, type: 2}
  m_Note: "two words"
`
	file, error := uf.read_yaml(text)
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(file.docs), 3)
	go := file.docs[file.by_id[100]]
	testing.expect_value(t, go.class_id, 1)
	testing.expect_value(t, go.type_name, "GameObject")
	testing.expect_value(t, uf.text_of(go.body, "m_Name"), "Crate: big")
	testing.expect_value(t, len(uf.items_of(go.body, "m_Component")), 2)
	testing.expect_value(t, uf.ref_of(uf.items_of(go.body, "m_Component")[1], "component").file_id, 300)
	tr := file.docs[file.by_id[200]]
	testing.expect(t, tr.stripped)
	testing.expect_value(t, uf.vec3_of(tr.body, "m_LocalPosition"), [3]f32{1.5, -2, 3})
	mr := file.docs[file.by_id[300]]
	m := uf.as_ref(uf.items_of(mr.body, "m_Materials")[0])
	testing.expect_value(t, m.file_id, 2100000)
	testing.expect_value(t, m.guid, "0123456789abcdef0123456789abcdef")
	testing.expect_value(t, m.type, 2)
	testing.expect_value(t, uf.text_of(mr.body, "m_Note"), "two words")
	// A flow collection Unity wrapped onto the next line keeps the keys after it.
	testing.expect_value(t, uf.ref_of(mr.body, "m_PrefabParentObject").type, 2)
	testing.expect_value(t, uf.ref_of(mr.body, "m_GameObject").file_id, 100)

	_, not_unity := uf.read_yaml("just: text\n")
	testing.expect(t, not_unity != "")
}

// Unity's left-handed Y-up metres onto s&box's right-handed Z-up inches:
// the axes, and rotations conjugated so a rotated direction maps to the
// mapped direction rotated.
@(test)
unity_space_maps_onto_sbox :: proc(t: ^testing.T) {
	near :: proc(a, b: [3]f32) -> bool {
		return linalg.length(a - b) < 1e-3
	}
	// Forward, right, up.
	testing.expect(t, near(ui.to_sbox_direction({0, 0, 1}), {1, 0, 0}))
	testing.expect(t, near(ui.to_sbox_direction({1, 0, 0}), {0, -1, 0}))
	testing.expect(t, near(ui.to_sbox_direction({0, 1, 0}), {0, 0, 1}))
	testing.expect(t, near(ui.to_sbox_position({0, 1, 0}), {0, 0, ui.INCHES_PER_METRE}))
	testing.expect_value(t, ui.to_sbox_scale({1, 2, 3}), [3]f32{3, 1, 2})
	// Unity's yaw of +90 degrees turns forward to the right; in s&box
	// forward turns to -Y (right) too.
	yaw := ui.quat_to_unity_array(ui.unity_euler({0, 90, 0}))
	turned := linalg.quaternion_mul_vector3(ui.to_sbox_rotation(yaw), [3]f32{1, 0, 0})
	testing.expect(t, near(turned, {0, -1, 0}))
	angles := [?][3]f32{{10, 20, 30}, {-45, 170, 5}, {89, -60, 120}}
	dirs := [?][3]f32{{0, 0, 1}, {0.3, -0.5, 0.8}, {1, 2, -3}}
	for a in angles {
		q := ui.unity_euler(a)
		s := ui.to_sbox_rotation(ui.quat_to_unity_array(q))
		for d in dirs {
			expected := ui.to_sbox_direction(linalg.quaternion_mul_vector3(q, d))
			testing.expect(t, near(linalg.quaternion_mul_vector3(s, ui.to_sbox_direction(d)), expected))
		}
	}
	// Unity applies Z, then X, then Y.
	q := ui.unity_euler({90, 90, 0})
	testing.expect(t, near(linalg.quaternion_mul_vector3(q, [3]f32{0, 0, 1}), {0, -1, 0}))
	testing.expect(t, abs(math.to_degrees(linalg.angle_from_quaternion(ui.unity_euler({0, 0, 45})))) - 45 < 1e-3)
}

PREFAB_GUID :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

@(private = "file")
prefab_loader :: proc(data: rawptr, guid: string) -> ^uf.Yaml_File {
	return guid == PREFAB_GUID ? (^uf.Yaml_File)(data) : nil
}

// A scene's prefab instance: the source prefab's objects, its property
// modifications applied by path (a name, a vector component, a reference),
// a removed component gone, and a stripped placeholder naming the instance's
// object for a child added in the scene.
@(test)
unity_prefab_modifications_apply :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	prefab_text := `%YAML 1.1
--- !u!1 &1
GameObject:
  m_Name: Crate
  m_Component:
  - component: {fileID: 4}
  - component: {fileID: 65}
  - component: {fileID: 54}
--- !u!4 &4
Transform:
  m_GameObject: {fileID: 1}
  m_LocalPosition: {x: 1, y: 2, z: 3}
  m_LocalRotation: {x: 0, y: 0, z: 0, w: 1}
  m_LocalScale: {x: 1, y: 1, z: 1}
  m_Children: []
  m_Father: {fileID: 0}
--- !u!65 &65
BoxCollider:
  m_GameObject: {fileID: 1}
  m_Size: {x: 1, y: 1, z: 1}
  m_Material: {fileID: 0}
--- !u!54 &54
Rigidbody:
  m_GameObject: {fileID: 1}
  m_Mass: 1
`
	scene_text := `%YAML 1.1
--- !u!1001 &500
PrefabInstance:
  m_Modification:
    m_TransformParent: {fileID: 0}
    m_Modifications:
    - target: {fileID: 1, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}
      propertyPath: m_Name
      value: Renamed
      objectReference: {fileID: 0}
    - target: {fileID: 4, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}
      propertyPath: m_LocalPosition.x
      value: 5
      objectReference: {fileID: 0}
    - target: {fileID: 65, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}
      propertyPath: m_Material
      value:
      objectReference: {fileID: 13400000, guid: bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb, type: 2}
    m_RemovedComponents:
    - {fileID: 54, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}
  m_SourcePrefab: {fileID: 100100000, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}
--- !u!4 &600 stripped
Transform:
  m_CorrespondingSourceObject: {fileID: 4, guid: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, type: 3}
  m_PrefabInstance: {fileID: 500}
--- !u!1 &700
GameObject:
  m_Name: Lid
  m_Component:
  - component: {fileID: 701}
--- !u!4 &701
Transform:
  m_GameObject: {fileID: 700}
  m_LocalPosition: {x: 0, y: 1, z: 0}
  m_LocalRotation: {x: 0, y: 0, z: 0, w: 1}
  m_LocalScale: {x: 1, y: 1, z: 1}
  m_Children: []
  m_Father: {fileID: 600}
`
	prefab, prefab_error := uf.read_yaml(prefab_text)
	testing.expect_value(t, prefab_error, "")
	scene, scene_error := uf.read_yaml(scene_text)
	testing.expect_value(t, scene_error, "")
	g, roots := ui.resolve(&scene, {procedure = prefab_loader, data = &prefab})
	testing.expect_value(t, len(roots), 1)
	if len(roots) != 1 {
		return
	}
	crate := g.objects[roots[0]]
	testing.expect_value(t, crate.name, "Renamed")
	local := ui.local_of(crate)
	testing.expect_value(t, local.position, [3]f32{5, 2, 3})
	testing.expect(t, ui.component_of(crate, uf.CLASS_RIGIDBODY) == nil)
	box := ui.component_of(crate, uf.CLASS_BOX_COLLIDER)
	testing.expect(t, box != nil)
	if box != nil {
		testing.expect_value(t, uf.ref_of(box, "m_Material").guid, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
	}
	// The source prefab itself is untouched.
	testing.expect_value(t, uf.text_of(prefab.docs[prefab.by_id[1]].body, "m_Name"), "Crate")
	testing.expect_value(t, len(crate.children), 1)
	if len(crate.children) == 1 {
		testing.expect_value(t, g.objects[crate.children[0]].name, "Lid")
	}
}

// A .unitypackage's tar: a folder per guid with asset, asset.meta and
// pathname (old packages add a "00" line), GNU long names and pax paths.
@(test)
unity_package_reads_entries :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	tar := make([dynamic]u8)
	add :: proc(tar: ^[dynamic]u8, name: string, body: string, flag: u8 = '0') {
		header: [512]u8
		copy(header[:100], name)
		size := len(body)
		octal := [11]u8{}
		for i := 10; i >= 0; i -= 1 {
			octal[i] = u8('0' + size % 8)
			size /= 8
		}
		copy(header[124:135], octal[:])
		header[156] = flag
		append(tar, ..header[:])
		append(tar, ..transmute([]u8)body)
		for len(tar) % 512 != 0 {
			append(tar, 0)
		}
	}
	guid := "0123456789abcdef0123456789abcdef"
	add(&tar, strings.concatenate({guid, "/asset"}), "mesh bytes")
	add(&tar, strings.concatenate({guid, "/asset.meta"}), "guid: 0123")
	add(&tar, strings.concatenate({guid, "/pathname"}), "Assets/Models/Crate.fbx\n00")
	long := strings.concatenate({"fedcba9876543210fedcba9876543210/", strings.repeat("x", 120), "/../pathname"})
	_ = long
	other := "fedcba9876543210fedcba9876543210"
	add(&tar, "././@LongLink", strings.concatenate({other, "/pathname"}), 'L')
	add(&tar, "ignored", "Assets/A folder/With a long name.prefab")
	add(&tar, strings.concatenate({other, "/asset"}), "prefab text")
	append(&tar, ..make([]u8, 1024))
	entries, error := uf.read_package_tar(tar[:])
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(entries), 2)
	if len(entries) != 2 {
		return
	}
	testing.expect_value(t, entries[0].guid, guid)
	testing.expect_value(t, entries[0].path, "Assets/Models/Crate.fbx")
	testing.expect_value(t, string(entries[0].asset), "mesh bytes")
	testing.expect_value(t, string(entries[0].meta), "guid: 0123")
	testing.expect_value(t, entries[1].path, "Assets/A folder/With a long name.prefab")
	testing.expect_value(t, string(entries[1].asset), "prefab text")

	_, cut := uf.read_package_tar(tar[:700])
	testing.expect(t, cut != "")
	// GNU base-256 length near MAX_INT: the entry's end would overflow.
	tar[124] = 0x80
	tar[128] = 0x7f
	for i in 129 ..< 136 {
		tar[i] = 255
	}
	_, overflow := uf.read_package_tar(tar[:])
	testing.expect(t, overflow != "")
}

// Muscle curves by Unity's names (fingers as the clip binds them) and by
// AssetRipper's binding index; a single axis turns by exactly its angle,
// each side of a limit scaled on its own.
@(test)
unity_muscles_map_to_angles :: proc(t: ^testing.T) {
	testing.expect_value(t, ui.muscle_index("Spine Front-Back"), 0)
	testing.expect_value(t, ui.muscle_index("Right Hand In-Out"), 54)
	testing.expect_value(t, ui.muscle_index("LeftHand.Index.1 Stretched"), 59)
	testing.expect_value(t, ui.muscle_index("LeftHand.Index.Spread"), 60)
	testing.expect_value(t, ui.muscle_index("RightHand.Little.3 Stretched"), 94)
	testing.expect_value(t, ui.muscle_index("42"), 0)
	testing.expect_value(t, ui.muscle_index("136"), 94)
	testing.expect_value(t, ui.muscle_index("RootQ.w"), -1)
	testing.expect_value(t, ui.muscle_index("10"), -1)
	testing.expect_value(t, ui.muscle_angle(0.5, -1, 2), 1)
	testing.expect_value(t, ui.muscle_angle(-0.5, -1, 2), -0.5)
	for axis in 0 ..< 3 {
		angles: [3]f32
		angles[axis] = 0.7
		q := ui.swing_twist(angles.x, angles.y, angles.z)
		turned := math.acos(clamp(q.w, -1, 1)) * 2
		testing.expectf(t, abs(turned - 0.7) < 1e-5, "axis %d turns %f", axis, turned)
	}
}

// Skybox/Procedural's tint picks scattering wavelengths, not a colour: the
// default sky stays as it is, and the Standard Assets' greyish _SkyTint with
// _Exposure 0.8 darkens the sky and takes blue out of it, never turning it
// yellow-green as a plain multiply would.
@(test)
unity_procedural_sky_tint :: proc(t: ^testing.T) {
	plain := ui.sky_tint({procedural = true, tint = {0.5, 0.5, 0.5, 1}, exposure = 1.3, thickness = 1, found = true})
	for c in plain {
		testing.expectf(t, abs(c - 1) < 1e-5, "default sky tinted %v", plain)
	}
	dull := ui.sky_tint({procedural = true, tint = {0.28627452, 0.30980393, 0.21568629, 1}, exposure = 0.8, thickness = 1, found = true})
	testing.expectf(t, dull.r < 0.6 && dull.g < 0.6 && dull.b < dull.g && dull.b > 0.2, "Standard Assets sky tinted %v", dull)
	testing.expectf(t, abs(dull.r - dull.g) < 0.05, "Standard Assets sky tinted %v", dull)
	cubemap := ui.sky_tint({tint = {0.5, 0.5, 0.5, 1}, exposure = 1, found = true})
	testing.expectf(t, abs(cubemap.r - 1) < 1e-3, "cubemap sky tinted %v", cubemap)
}
