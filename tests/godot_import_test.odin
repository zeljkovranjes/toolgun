package tests

import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import gi "../src/domain/godotimport"
import "../src/domain/importer"
import "../src/formats/gltf"
import gd "../src/formats/godot"
import "../src/formats/texture"
import "../src/usecases"

// Fixtures written by Godot 4.7 (~/.cache/godot/vm/fixtures.gd): a red
// triangle ArrayMesh, plain and compressed, a scene placing it at (1, 2, 3)
// and a pack holding both.
GODOT_TRI :: #load("fixtures/godot/tri.res")
GODOT_TRI_Z :: #load("fixtures/godot/tri_z.res")
GODOT_SCENE :: #load("fixtures/godot/scene.scn")
GODOT_PCK :: #load("fixtures/godot/game.pck")

// The triangle as a binary resource: its surface's points, and its
// material a sub-resource with Godot's red.
@(private = "file")
expect_triangle :: proc(t: ^testing.T, data: []byte) {
	doc, error := gd.read(data)
	testing.expect_value(t, error, "")
	testing.expect_value(t, doc.main.type, "ArrayMesh")
	surfaces, mesh_error := gd.read_mesh(doc.main, doc.major)
	testing.expect_value(t, mesh_error, "")
	if !testing.expect_value(t, len(surfaces), 1) {
		return
	}
	s := surfaces[0]
	testing.expect_value(t, len(s.positions), 3)
	want := [3][3]f32{{0, 0, 0}, {1, 0, 0}, {0, 2, 0}}
	for p, i in s.positions {
		testing.expectf(t, linalg.length(p - want[i]) < 1e-5, "point %d is %v, not %v", i, p, want[i])
	}
	testing.expect_value(t, len(s.indices), 3)
	testing.expect_value(t, s.material.kind, gd.Kind.Sub)
	i := gd.find_sub(&doc, s.material.s)
	if testing.expect(t, i >= 0) {
		m := doc.subs[i]
		testing.expect_value(t, m.type, "StandardMaterial3D")
		testing.expect_value(t, gd.color_of(m.props, "albedo_color", {}), [4]f32{1, 0, 0, 1})
	}
}

@(test)
godot_binary_resource_reads :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	expect_triangle(t, GODOT_TRI)
}

// A compressed resource's offsets count from after RSCC, not from the
// inflated stream's start.
@(test)
godot_compressed_resource_reads :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	expect_triangle(t, GODOT_TRI_Z)
}

@(private = "file")
Godot_Files :: struct {
	files: map[string]^gi.File,
}

@(private = "file")
godot_test_loader :: proc(files: ^Godot_Files) -> gi.Loader {
	return {
		data = files,
		load = proc(data: rawptr, path: string) -> ^gi.File {
			return (^Godot_Files)(data).files[path]
		},
		model = proc(data: rawptr, path: string) -> (^gi.File, bool) {
			return nil, true
		},
	}
}

@(private = "file")
godot_file :: proc(t: ^testing.T, files: ^Godot_Files, path: string, data: []byte) -> ^gi.File {
	doc, error := gd.read(data)
	testing.expect_value(t, error, "")
	f := new(gi.File)
	f^ = {path = path, doc = doc}
	files.files[path] = f
	return f
}

// A packed scene (binary, compressed): its nodes and the triangle's place.
@(test)
godot_binary_scene_instances :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	files := Godot_Files{make(map[string]^gi.File)}
	f := godot_file(t, &files, "res://scene.scn", GODOT_SCENE)
	tree, root := gi.instance_scene(godot_test_loader(&files), f)
	testing.expect_value(t, root, 0)
	tri := gi.node_at(&tree, root, "Tri")
	if !testing.expect(t, tri >= 0) {
		return
	}
	testing.expect_value(t, tree.nodes[tri].type, "MeshInstance3D")
	testing.expect_value(t, gi.world_transform(&tree, tri).origin, [3]f32{1, 2, 3})
	mesh, has := gi.prop(&tree.nodes[tri], "mesh")
	testing.expect(t, has && mesh.value.kind == .Sub)
}

// A text scene instancing another: the instance's nodes come with it, a
// scene's override of one of them applies, and a node under a node inside
// a model kept whole goes on the model's node.
@(test)
godot_text_scene_overrides :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	files := Godot_Files{make(map[string]^gi.File)}
	godot_file(t, &files, "res://crate.tscn", transmute([]byte)string(`[gd_scene load_steps=2 format=3]

[sub_resource type="BoxShape3D" id="BoxShape3D_a"]
size = Vector3(2, 2, 2)

[node name="Crate" type="StaticBody3D"]

[node name="Shape" type="CollisionShape3D" parent="."]
shape = SubResource("BoxShape3D_a")
`))
	main := godot_file(t, &files, "res://main.tscn", transmute([]byte)string(`[gd_scene load_steps=3 format=3]

[ext_resource type="PackedScene" path="res://crate.tscn" id="1_c"]
[ext_resource type="PackedScene" path="res://robot.glb" id="2_r"]

[node name="Main" type="Node3D"]

[node name="Crate" parent="." instance=ExtResource("1_c")]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 5, 0, 0)

[node name="Shape" parent="Crate" index="0"]
disabled = true

[node name="Robot" parent="." instance=ExtResource("2_r")]

[node name="Hat" type="Node3D" parent="Robot/Skeleton3D/Head"]
`))
	tree, root := gi.instance_scene(godot_test_loader(&files), main)
	crate := gi.node_at(&tree, root, "Crate")
	shape := gi.node_at(&tree, root, "Crate/Shape")
	if !testing.expect(t, crate >= 0 && shape >= 0) {
		return
	}
	testing.expect_value(t, tree.nodes[crate].type, "StaticBody3D")
	testing.expect_value(t, gi.world_transform(&tree, shape).origin, [3]f32{5, 0, 0})
	testing.expect(t, gd.as_bool(gi.prop_value(&tree.nodes[shape], "disabled"), false))
	robot := gi.node_at(&tree, root, "Robot")
	testing.expect_value(t, tree.nodes[robot].model, "res://robot.glb")
	testing.expect(t, gi.node_at(&tree, root, "Robot/Hat") >= 0)
}

// The same embedded image feeds the thumbnail, masked albedo and ORM
// channels. A resource's .tres text is not itself an image.
@(test)
godot_material_preview_and_export :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	root := join(dir, "godot")
	put_file(t, join(root, "project.godot"), "config_version=5\n[application]\nconfig/name=\"Tile\"\n")
	put_file(t, join(root, "ignored", ".gdignore"), "")
	put_file(t, join(root, "ignored", "other.png"), "unused")
	put_file(t, join(root, "Textures", "packed.tres"), `[gd_resource type="ImageTexture" load_steps=2 format=3]

[sub_resource type="Image" id="pixels"]
data = {"data": PackedByteArray(17, 42, 233, 158), "format": "RGBA8", "width": 1, "height": 1}

[resource]
image = SubResource("pixels")
`)
	put_file(t, join(root, "Surfaces", "Leaf.tres"), `[gd_resource type="ORMMaterial3D" load_steps=2 format=3]

[ext_resource type="Texture2D" path="../Textures/packed.tres" id="image"]

[resource]
albedo_texture = ExtResource("image")
orm_texture = ExtResource("image")
transparency = 2
alpha_scissor_threshold = 0.3
`)
	src, open_error := usecases.godot_open(s, root)
	defer usecases.godot_close(&src)
	testing.expect_value(t, open_error, "")
	testing.expect_value(t, importer.find_asset(&src.catalog, "res://ignored/other.png"), -1)
	tex := importer.find_asset(&src.catalog, "res://Textures/packed.tres")
	id := "res://Surfaces/Leaf.tres"
	material := importer.find_asset(&src.catalog, id)
	if !testing.expect(t, tex >= 0 && material >= 0) {
		return
	}
	img, decoded := usecases.godot_thumbnail_image(s, &src, src.catalog.assets[tex], 64)
	if testing.expect(t, decoded && len(img.pixels) == 4) {
		testing.expect_value(t, img.pixels[2], u8(233))
		testing.expect_value(t, img.pixels[3], u8(158))
	}
	ball, rendered := usecases.godot_thumbnail_image(s, &src, src.catalog.assets[material], 48)
	testing.expect(t, rendered && ball.width == 48 && ball.height == 48)

	project := join(dir, "out", "game.sbproj")
	put_file(t, project, "{}")
	result, error := usecases.godot_import(s, &src, {to = project, assets = {id}, threads = 1})
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(result.errors), 0)
	testing.expect_value(t, result.materials, 1)
	text := read_text(join(result.folder, "surfaces", "leaf.vmat"))
	testing.expect(t, strings.contains(text, "TextureTranslucency") && strings.contains(text, "TextureMetalness"))
	testing.expect_value(t, result.textures, 5)
	testing.expect(t, strings.contains(text, "godot/tile/surfaces/textures/"))
}

@(test)
godot_imported_obj_arraymesh :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	root := join(dir, "godot")
	put_file(t, join(root, "project.godot"), "config_version=5\n")
	put_file(t, join(root, "Models", "Tri.obj.import"), `[remap]
importer="obj"
type="ArrayMesh"
path="res://.godot/imported/tri.mesh"
`)
	put_file(t, join(root, ".godot", "imported", "tri.mesh"), string(GODOT_TRI))
	src, open_error := usecases.godot_open(s, root)
	defer usecases.godot_close(&src)
	testing.expect_value(t, open_error, "")
	index := importer.find_asset(&src.catalog, "res://Models/Tri.obj")
	if !testing.expect(t, index >= 0) {
		return
	}
	testing.expect_value(t, usecases.godot_measure(s, &src, {index}), "")
	testing.expect_value(t, src.catalog.assets[index].triangles, 1)
	p, ok := usecases.godot_preview_model(s, &src, src.catalog.assets[index], 64)
	testing.expect(t, ok && len(p.meshes) == 1 && len(p.meshes[0].indices) == 3)
	project := join(dir, "out", "game.sbproj")
	put_file(t, project, "{}")
	result, error := usecases.godot_import(s, &src, {to = project, threads = 1})
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(result.errors), 0)
	testing.expect_value(t, result.models, 1)
	testing.expect(t, s.files.kind(join(result.folder, "models", "tri.dmx")) == .File)
	testing.expect(t, strings.contains(read_text(join(result.folder, "models", "tri.vmdl")), "models/tri.dmx"))
	// A writable mesh path does not mean the VMDL was written.
	blocked := join(dir, "out", "Assets", "blocked")
	put_file(t, join(blocked, "models", "tri.vmdl", "keep"), "occupied")
	failed, write_error := usecases.godot_import(s, &src, {to = blocked, threads = 1})
	testing.expect_value(t, write_error, "")
	testing.expect_value(t, failed.models, 0)
	testing.expect(t, len(failed.errors) > 0 && strings.contains(read_text(failed.report), "tri.vmdl"))
}

@(test)
godot_raw_gltf_rejects_cyclic_hierarchy :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for text in ([]string{
		`{"nodes":[{"children":[0]}]}`,
		`{"nodes":[{},{"children":[2]},{"children":[1]}]}`,
		`{"nodes":[{"children":[2]},{"children":[2]},{}]}`,
		`{"nodes":[{"children":[3]}]}`,
	}) {
		_, error := gltf.read(transmute([]byte)text, {}, allow_static = true)
		testing.expect(t, strings.contains(error, "node"))
	}
	valid := `{"nodes":[{"name":"child"},{"name":"parent","children":[0]}]}`
	_, error := gltf.read(transmute([]byte)valid, {}, allow_static = true)
	testing.expect_value(t, error, "")
}

// The pack Godot's PCKPacker wrote: its files, each read back as written.
@(test)
godot_pack_reads :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	data := GODOT_PCK
	r := gd.Read_At {
		data = &data,
		procedure = proc(p: rawptr, offset: i64, size: int) -> ([]byte, bool) {
			d := (^[]byte)(p)^
			if offset < 0 || offset > i64(len(d)) {
				return nil, false
			}
			return d[offset:][:min(size, len(d) - int(offset))], true
		},
	}
	pck, error := gd.read_pck(r, i64(len(data)))
	testing.expect_value(t, error, "")
	testing.expect_value(t, pck.major, 4)
	found := 0
	for e in pck.entries {
		switch e.path {
		case "tri.res":
			bytes, read_error := gd.pck_file(r, e, nil)
			testing.expect_value(t, read_error, "")
			testing.expect_value(t, string(bytes), string(GODOT_TRI))
			found += 1
		case "scene.scn":
			found += 1
		}
	}
	testing.expect_value(t, found, 2)
}

// Blocks with known pixels: BC1's four colours, ASTC's void-extent block.
@(test)
godot_texture_blocks_decode :: proc(t: ^testing.T) {
	// BC1: red and blue end points, the first row using all four colours.
	bc1 := []byte{0x00, 0xf8, 0x1f, 0x00, 0xe4, 0x00, 0x00, 0x00}
	pixels, ok := texture.decode_blocks(.BC1, bc1, 4, 4, allocator = context.temp_allocator)
	if testing.expect(t, ok) {
		want := [4][4]u8{{255, 0, 0, 255}, {0, 0, 255, 255}, {170, 0, 85, 255}, {85, 0, 170, 255}}
		for w, x in want {
			for c in 0 ..< 4 {
				got := int(pixels[x * 4 + c])
				testing.expectf(t, abs(got - int(w[c])) <= 1, "BC1 pixel %d channel %d is %d, not %d", x, c, got, w[c])
			}
		}
		// Index 0 elsewhere: red.
		testing.expect_value(t, [4]u8{pixels[60], pixels[61], pixels[62], pixels[63]}, [4]u8{255, 0, 0, 255})
	}
	// ASTC 4x4 void extent: one colour, 16-bit channels.
	astc := []byte{0xfc, 0xfd, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x80, 0x80, 0xff, 0xff}
	solid, astc_ok := texture.decode_blocks(.ASTC, astc, 4, 4, 4, 4, context.temp_allocator)
	if testing.expect(t, astc_ok) {
		for k in 0 ..< 16 {
			testing.expect_value(t, [4]u8{solid[k * 4], solid[k * 4 + 1], solid[k * 4 + 2], solid[k * 4 + 3]}, [4]u8{255, 0, 128, 255})
		}
	}
}

// Godot's front (+Z) is s&box's forward (+X), its left (+X) s&box's left
// (+Y), its up (+Y) s&box's up (+Z); metres are inches; a turn about
// Godot's up is the same turn about s&box's.
@(test)
godot_axes_map :: proc(t: ^testing.T) {
	near :: proc(a, b: [3]f32) -> bool {
		return linalg.length(a - b) < 1e-3
	}
	testing.expect(t, near(gi.to_sbox_position({0, 0, 1}), {39.3700787, 0, 0}))
	testing.expect(t, near(gi.to_sbox_position({1, 0, 0}), {0, 39.3700787, 0}))
	testing.expect(t, near(gi.to_sbox_position({0, 1, 0}), {0, 0, 39.3700787}))
	yaw := linalg.quaternion_angle_axis_f32(math.PI / 2, {0, 1, 0})
	q := gi.to_sbox_rotation(yaw)
	want := linalg.quaternion_angle_axis_f32(math.PI / 2, {0, 0, 1})
	testing.expect(t, abs(linalg.dot(q, want)) > 0.9999)
	// A point turned in Godot then mapped lands where the mapped turn puts it.
	p := [3]f32{0.3, -1.2, 2}
	a := gi.to_sbox_position(linalg.quaternion_mul_vector3(yaw, p))
	b := linalg.quaternion_mul_vector3(q, gi.to_sbox_position(p))
	testing.expect(t, near(a, b))
}
