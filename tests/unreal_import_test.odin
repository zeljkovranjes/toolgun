package tests

import "core:hash"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:testing"

import "../src/domain"
import "../src/domain/importer"
import ue "../src/domain/unrealimport"
import "../src/formats/model"
import "../src/formats/unreal"

@(private = "file")
near3 :: proc(a, b: [3]f32, eps: f32 = 1e-4) -> bool {
	return linalg.length(a - b) < eps
}

// Unreal's left-handed centimetres onto s&box's right-handed inches: Y
// mirrored, and a turn keeps turning the same way on screen (Unreal's +90
// yaw takes +X to its +Y, which is s&box's -Y).
@(test)
unreal_space_converts :: proc(t: ^testing.T) {
	testing.expect(t, near3(ue.to_sbox_position({254, 127, -25.4}), {100, -50, -10}))
	q := ue.to_sbox_rotation(ue.rotator_quat(0, 90, 0))
	testing.expect(t, near3(linalg.quaternion128_mul_vector3(q, [3]f32{1, 0, 0}), {0, -1, 0}))
	// Pitch: Unreal's +pitch lifts the nose (+X towards +Z) in both spaces.
	p := ue.to_sbox_rotation(ue.rotator_quat(90, 0, 0))
	testing.expect(t, near3(linalg.quaternion128_mul_vector3(p, [3]f32{1, 0, 0}), {0, 0, 1}))
	// A rotation and the mirror commute: rotate then mirror == mirror then rotate.
	r := ue.rotator_quat(20, 35, -50)
	v := [3]f32{3, -4, 5}
	uq := quaternion(w = r.w, x = r.x, y = r.y, z = r.z)
	testing.expect(t, near3(ue.to_sbox_direction(linalg.quaternion128_mul_vector3(uq, v)), linalg.quaternion128_mul_vector3(ue.to_sbox_rotation(r), ue.to_sbox_direction(v))))
}

// The helper's mesh.json with its .bin: geometry by offset, and a physics
// asset's bodies and constraints with Unreal's defaults for what it leaves out.
@(test)
unreal_reads_helper_mesh :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	positions := [3][3]f32{{0, 0, 0}, {10, 0, 0}, {0, 10, 0}}
	indices := [3]u32{0, 1, 2}
	bin := make([]byte, 48)
	position_bytes := transmute([36]byte)positions
	index_bytes := transmute([12]byte)indices
	copy(bin[0:36], position_bytes[:])
	copy(bin[36:48], index_bytes[:])
	text := `{"name": "SK_Test", "path": "/Game/SK_Test", "kind": "skeletal",
	"materials": [{"slot": "Body", "material": "/Game/M_Body"}],
	"lods": [{"screen_size": 1, "position": [0, 36], "uv": [], "indices": [36, 12],
		"sections": [{"material": 0, "first": 0, "count": 1}]}],
	"bones": [{"name": "root", "parent": -1, "position": [0, 0, 0], "rotation": [0, 0, 0, 1], "scale": [1, 1, 1]}],
	"collision": {"boxes": [], "spheres": [], "capsules": [], "convex": []},
	"physics_asset": "/Game/PA_Test",
	"physics": {"bodies": [{"bone": "root", "kinematic": false, "collision": {"boxes": [], "spheres": [{"center": [0, 0, 5], "radius": 2.54}], "capsules": [], "convex": []}}],
		"constraints": [{"child": "root", "parent": "root", "child_frame": {"position": [0, 0, 0], "x": [1, 0, 0], "y": [0, 1, 0]},
			"parent_frame": {"position": [2.54, 0, 0], "x": [1, 0, 0], "y": [0, 1, 0]},
			"swing1": 30, "swing2": 45, "twist": 10, "swing1_motion": "limited", "swing2_motion": "locked", "twist_motion": "locked", "collision": false}]}}`
	m, error := unreal.read_mesh(transmute([]byte)text, bin)
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(m.lods), 1)
	testing.expect_value(t, len(m.lods[0].positions), 3)
	testing.expect_value(t, m.lods[0].positions[1], [3]f32{10, 0, 0})
	testing.expect_value(t, m.lods[0].indices[2], 2)
	testing.expect_value(t, m.materials[0].material, "/Game/M_Body")
	testing.expect_value(t, len(m.physics.bodies), 1)
	testing.expect_value(t, m.physics.bodies[0].shapes.spheres[0].radius, 2.54)
	c := m.physics.constraints[0]
	testing.expect_value(t, c.swing1_motion, unreal.Constraint_Motion.Limited)
	testing.expect_value(t, c.twist_motion, unreal.Constraint_Motion.Locked)
	testing.expect(t, !c.collision)

	// A body index beyond the .bin is an error, not a read past it.
	_, bad := unreal.read_mesh(transmute([]byte)text, bin[:40])
	testing.expect(t, bad != "")
}

// A physics asset as s&box physics: shapes mirrored into the bone's frame in
// inches, a constraint with its twist and one swing locked a hinge about the
// other swing's axis, a ball joint's cone its widest swing.
@(test)
unreal_physics_asset_converts :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	bones := []unreal.Mesh_Bone{{name = "thigh_l", parent = -1, rotation = {0, 0, 0, 1}, scale = 1}, {name = "calf_l", parent = 0, rotation = {0, 0, 0, 1}, scale = 1}}
	spheres := []unreal.Collision_Sphere{{center = {0, 25.4, 0}, radius = 5.08}}
	p := unreal.Physics_Asset {
		bodies      = {{bone = "thigh_l", shapes = {spheres = spheres}}, {bone = "missing"}},
		constraints = {
			{child = "calf_l", parent = "thigh_l", parent_frame = {position = {0, 0, 25.4}, x = {1, 0, 0}, y = {0, 1, 0}}, swing1 = 60, swing2 = 45, twist = 45, swing1_motion = .Limited, swing2_motion = .Locked, twist_motion = .Locked},
			{child = "calf_l", parent = "thigh_l", parent_frame = {position = {0, 0, 0}, x = {0, 0, 1}, y = {1, 0, 0}}, swing1 = 20, swing2 = 35, twist = 15, swing1_motion = .Limited, swing2_motion = .Limited, twist_motion = .Limited},
		},
	}
	out, skipped := ue.convert_physics(p, bones)
	testing.expect_value(t, skipped, 1)
	testing.expect_value(t, len(out.shapes), 1)
	testing.expect(t, near3(out.shapes[0].point0, {0, -10, 0}))
	testing.expect(t, math.abs(out.shapes[0].radius - 2) < 1e-4)
	testing.expect_value(t, len(out.hitboxes), 1)
	testing.expect_value(t, out.hitboxes[0].tags, "leg left upper")

	hinge := out.joints[0]
	testing.expect_value(t, hinge.parent, "thigh_l")
	testing.expect(t, near3(hinge.origin, {0, 0, 10}))
	testing.expect_value(t, hinge.swing, f32(domain.RAGDOLL_HINGE_PLAY))
	testing.expect_value(t, hinge.twist_min, -60)
	testing.expect_value(t, hinge.twist_max, 60)
	// The hinge turns about Unreal's frame Z (up here), the frame's Z in s&box.
	hz := linalg.quaternion128_mul_vector3(domain.qangle_rotation(hinge.angles), [3]f32{0, 0, 1})
	testing.expect(t, math.abs(math.abs(hz.z) - 1) < 1e-3)

	cone := out.joints[1]
	testing.expect_value(t, cone.swing, 35)
	testing.expect_value(t, cone.twist_max, 15)
	// The twist axis is Unreal's frame X (here +Z), the joint frame's Z.
	cz := linalg.quaternion128_mul_vector3(domain.qangle_rotation(cone.angles), [3]f32{0, 0, 1})
	testing.expect(t, near3(cz, {0, 0, 1}, 1e-3))
}

// A material graph baked over UV space: a texture times an instance's colour
// parameter (overriding the parent's default) into the base colour, a
// constant into roughness, and an emissive glow over 1 kept unclipped (stored
// divided by its peak).
@(test)
unreal_graph_bakes :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	text := `{"Type": "Material", "Name": "M_Test", "Properties": {}, "Graph": {
	"inputs": {"BaseColor": {"ExpressionName": "Mul", "OutputIndex": 0}, "Roughness": {"ExpressionName": "Rough", "OutputIndex": 0}, "EmissiveColor": {"ExpressionName": "Glow", "OutputIndex": 0}},
	"nodes": {
		"Mul": {"class": "Multiply", "properties": {"A": {"ExpressionName": "Tex", "OutputIndex": 0}, "B": {"ExpressionName": "Tint", "OutputIndex": 0}}},
		"Glow": {"class": "Multiply", "properties": {"A": {"ExpressionName": "Tex", "OutputIndex": 0}, "B": {"ExpressionName": "Four", "OutputIndex": 0}}},
		"Tex": {"class": "TextureSample", "properties": {"Texture": {"ObjectPath": "/Game/T_Test.T_Test"}}},
		"Tint": {"class": "VectorParameter", "properties": {"ParameterName": "Tint", "DefaultValue": {"R": 1, "G": 0, "B": 0, "A": 1}}},
		"Four": {"class": "Constant", "properties": {"R": 4}},
		"Rough": {"class": "Constant", "properties": {"R": 0.3}}}}}`
	e, error := unreal.read_material_export(transmute([]byte)text)
	testing.expect_value(t, error, "")
	testing.expect(t, e.has_graph)
	instance := unreal.Material {
		name    = "MI_Test",
		vectors = make(map[string][4]f32),
	}
	instance.vectors["Tint"] = {0, 1, 0, 1}
	chain := []^unreal.Material{&instance, &e.material}
	loader := ue.Texture_Loader {
		procedure = proc(data: rawptr, path: string) -> (ue.Bake_Texture, bool) {
			if path != "/Game/T_Test" {
				return {}, false
			}
			pixels := make([]u8, 16)
			copy(pixels, []u8{255, 255, 255, 255, 128, 128, 128, 255, 0, 0, 0, 255, 255, 255, 255, 255})
			return {image = model.Image{width = 2, height = 2, pixels = pixels}, srgb = true}, true
		},
	}
	r := ue.bake_material(&e.graph, chain, loader, {})
	testing.expect(t, r.base_color.wired)
	testing.expect_value(t, r.base_color.image.width, 2)
	px := r.base_color.image.pixels
	testing.expect_value(t, [3]u8{px[0], px[1], px[2]}, [3]u8{0, 255, 0})
	testing.expect_value(t, [3]u8{px[4], px[5], px[6]}, [3]u8{0, 128, 0})
	testing.expect_value(t, [3]u8{px[8], px[9], px[10]}, [3]u8{0, 0, 0})
	testing.expect(t, r.roughness.wired && r.roughness.image.pixels == nil)
	testing.expect(t, math.abs(r.roughness.constant.r - 0.3) < 1e-5)
	testing.expect(t, math.abs(r.emissive.peak - 4) < 1e-3)
	ex := r.emissive.image.pixels
	testing.expect_value(t, [2]u8{ex[0], ex[4]}, [2]u8{255, 128})
}

// A clamped sampler reads its edge outside 0..1 instead of repeating the
// texture (Manny's chest logo: tiled over the body when wrapped); the same
// texture through its own wrapping sampler repeats.
@(test)
unreal_graph_sampler_clamps :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	text := `{"Type": "Material", "Name": "M_Test", "Properties": {}, "Graph": {
	"inputs": {"BaseColor": {"ExpressionName": "Clamped", "OutputIndex": 0}, "Roughness": {"ExpressionName": "Wrapped", "OutputIndex": 1}},
	"nodes": {
		"Clamped": {"class": "TextureSample", "properties": {"SamplerSource": "SSM_Clamp_WorldGroupSettings", "Texture": {"ObjectPath": "/Game/T_Logo.T_Logo"}, "Coordinates": {"ExpressionName": "UV", "OutputIndex": 0}}},
		"Wrapped": {"class": "TextureSample", "properties": {"Texture": {"ObjectPath": "/Game/T_Logo.T_Logo"}, "Coordinates": {"ExpressionName": "UV", "OutputIndex": 0}}},
		"UV": {"class": "TextureCoordinate", "properties": {"UTiling": 1.5}}}}}`
	e, error := unreal.read_material_export(transmute([]byte)text)
	testing.expect_value(t, error, "")
	chain := []^unreal.Material{&e.material}
	loader := ue.Texture_Loader {
		procedure = proc(data: rawptr, path: string) -> (ue.Bake_Texture, bool) {
			// One row: white, then three black texels.
			pixels := make([]u8, 16)
			copy(pixels, []u8{255, 255, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255})
			return {image = model.Image{width = 4, height = 1, pixels = pixels}}, true
		},
	}
	r := ue.bake_material(&e.graph, chain, loader, {})
	// The third pixel falls between the last texel and the one past the
	// edge: black again when clamped, a quarter of the white first texel when
	// wrapped.
	testing.expect_value(t, r.base_color.image.pixels[8], 0)
	testing.expect(t, r.roughness.image.pixels != nil && abs(int(r.roughness.image.pixels[8]) - 64) <= 2)
}

// A material made with Use Material Attributes (a SetMaterialAttributes node,
// Unreal's M_ProcGrid) bakes its attributes; a world-aligned texture reads
// across one terrain tile when baked for a terrain, and is one colour (its
// WorldPosition taken as 0) otherwise.
@(test)
unreal_graph_attributes_world :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	text := `{"Type": "Material", "Name": "M_Grid", "Properties": {}, "Graph": {
	"inputs": {"MaterialAttributes": {"ExpressionName": "Set", "OutputIndex": 0}},
	"nodes": {
		"Set": {"class": "SetMaterialAttributes", "properties": {"Inputs": [
			{"Expression": null, "InputName": "None", "ExpressionName": "None"},
			{"InputName": "Base Color", "ExpressionName": "Tex", "OutputIndex": 0},
			{"InputName": "Roughness", "ExpressionName": "Rough", "OutputIndex": 0}]}},
		"Tex": {"class": "TextureSample", "properties": {"Texture": {"ObjectPath": "/Game/T_Grid.T_Grid"}, "Coordinates": {"ExpressionName": "Div", "OutputIndex": 0, "Mask": 1, "MaskR": 1, "MaskG": 1}}},
		"Div": {"class": "Divide", "properties": {"A": {"ExpressionName": "World", "OutputIndex": 0}, "ConstB": 200}},
		"World": {"class": "WorldPosition", "properties": {}},
		"Rough": {"class": "Constant", "properties": {"R": 0.7}}}}}`
	e, error := unreal.read_material_export(transmute([]byte)text)
	testing.expect_value(t, error, "")
	chain := []^unreal.Material{&e.material}
	loader := ue.Texture_Loader {
		procedure = proc(data: rawptr, path: string) -> (ue.Bake_Texture, bool) {
			// One row: a white texel, then a black one.
			pixels := make([]u8, 8)
			copy(pixels, []u8{255, 255, 255, 255, 0, 0, 0, 255})
			return {image = model.Image{width = 2, height = 1, pixels = pixels}, srgb = true}, true
		},
	}
	r := ue.bake_material(&e.graph, chain, loader, {}, world = true)
	testing.expect(t, r.world_aligned)
	testing.expect(t, math.abs(r.roughness.constant.r - 0.7) < 1e-5)
	// 200 cm across the tile (TERRAIN_TILE_UNITS): one repeat of the texture.
	testing.expect(t, math.abs(ue.WORLD_TILE_CM - 200) < 0.01)
	px := r.base_color.image.pixels
	testing.expect_value(t, len(px), 8)
	if len(px) == 8 {
		testing.expect_value(t, [2]u8{px[0], px[4]}, [2]u8{255, 0})
	}
	// Without the world, every pixel reads the same texel.
	flat := ue.bake_material(&e.graph, chain, loader, {})
	testing.expect(t, !flat.world_aligned)
	fp := flat.base_color.image.pixels
	testing.expect(t, fp == nil || len(fp) == 8 && fp[0] == fp[4])
}

// Lights: Unreal's units to candelas, defaults landing on s&box's 1, and a
// physically lit level exposed so its sun is 2.5.
@(test)
unreal_light_brightness :: proc(t: ^testing.T) {
	testing.expect(t, math.abs(ue.light_candelas(5000, "Unitless") / ue.LIGHT_CANDELA_AT_ONE - 1) < 1e-5)
	testing.expect(t, math.abs(ue.light_candelas(8, "Candelas") / ue.LIGHT_CANDELA_AT_ONE - 1) < 1e-5)
	testing.expect(t, math.abs(ue.light_candelas(4 * math.PI, "Lumens") - 1) < 1e-5)
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	m := unreal.Map_File {
		components = {
			{class = "DirectionalLightComponent", actor = "Sun", intensity = 120000, color = 255, rotation = {0, 0, 0, 1}, scale = 1},
			{class = "PointLightComponent", actor = "Lamp", intensity = 5000, units = "Unitless", color = 255, radius = 254, rotation = {0, 0, 0, 1}, scale = 1},
		},
	}
	level := ue.convert_level(&m, {})
	testing.expect_value(t, level.lights, 2)
	testing.expect(t, math.abs(level.exposure * 120000 / ue.SUN_LUX_AT_ONE - 2.5) < 1e-3)
}

// A landscape grid as a square terrain: a power of two, rows read from
// Unreal's far edge (the mirror), the object at that edge.
@(test)
unreal_landscape_to_terrain :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	// 3 x 3 vertices; Unreal's last row (y = 2) high, the rest at zero.
	heights := []u16{32768, 32768, 32768, 32768, 32768, 32768, 32768 + 1280, 32768 + 1280, 32768 + 1280}
	l := unreal.Map_Landscape {
		name = "Land",
		transform = {position = {0, 0, 0}, rotation = {0, 0, 0, 1}, scale = {254, 254, 100}},
		width = 3,
		height = 3,
		heights = heights,
	}
	tree: ue.Level_Result
	terrain, ok := ue.convert_landscape(&l, &tree.tree)
	testing.expect(t, ok)
	testing.expect_value(t, terrain.resolution, 4)
	// 1280 units of 1/128, scaled by 100: 1000 cm.
	testing.expect(t, math.abs(terrain.height - 1000 / 2.54) < 1e-2)
	// Row 0 of the terrain is Unreal's high far row.
	testing.expect_value(t, terrain.heights[0], 65535)
	testing.expect_value(t, terrain.heights[3 * 4], 0)
	// The object sits at Unreal's y = 2 * 254 cm, mirrored: s&box y = -200 in.
	o := tree.tree.objects[terrain.object]
	testing.expect(t, near3(o.position, {0, -200, 0}, 1e-3))
	// 2 quads of 100 in over 3 cells: 4 texels cover 4/3 x 200 in.
	testing.expect(t, math.abs(terrain.size - 4 * 200.0 / 3) < 1e-2)
}

// A 5 x 4 landscape painted with three layers: ties, a zero texel, a layer
// alone, and shares of every size.
painted_landscape :: proc() -> unreal.Map_Landscape {
	heights := make([]u16, 20)
	for &h, i in heights {
		h = u16(32768 + (i * 977) % 4000)
	}
	weights := [3][20]u8 {
		{255, 128, 0, 0, 90, 200, 17, 64, 64, 0, 255, 3, 100, 50, 0, 128, 7, 255, 1, 0},
		{0, 127, 255, 0, 90, 55, 17, 64, 0, 0, 0, 252, 100, 200, 30, 64, 7, 255, 2, 0},
		{0, 0, 0, 0, 75, 0, 221, 127, 191, 255, 0, 0, 55, 5, 225, 63, 241, 0, 3, 0},
	}
	layers := make([]unreal.Map_Layer, 3)
	for k in 0 ..< 3 {
		layers[k] = {name = "layer", weights = make([]u8, 20)}
		copy(layers[k].weights, weights[k][:])
	}
	return {
		name = "Painted",
		transform = {position = {10, 20, 30}, rotation = {0, 0, 0, 1}, scale = {100, 100, 100}},
		width = 5,
		height = 4,
		heights = heights,
		layers = layers,
	}
}

// Unreal's landscapes go through the shared terrain writer (splat_texel,
// terrain_storage_text) and write the very bytes Unreal's own writer wrote
// before the switch: its length and FNV-1a hash, and the packed texels.
@(test)
unreal_landscape_storage_unchanged :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	l := painted_landscape()
	tree: ue.Level_Result
	terrain, ok := ue.convert_landscape(&l, &tree.tree)
	testing.expect(t, ok)
	testing.expect_value(t, terrain.splat[0], 87072)
	testing.expect_value(t, terrain.splat[5], 104482)
	testing.expect_value(t, terrain.splat[29], 65538)
	testing.expect_value(t, terrain.splat[41], 130080)
	testing.expect_value(t, terrain.splat[63], 0)
	terrain.materials = {"a.tmat", "b.tmat", "c.tmat"}
	text := importer.terrain_storage_text(terrain.storage)
	testing.expect_value(t, len(text), 597)
	testing.expect_value(t, hash.fnv64a(transmute([]byte)text), 0xe411ac4baefdd8d8)
}
