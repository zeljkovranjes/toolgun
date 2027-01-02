package tests

import "core:c"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import ac "../src/domain/assetcheck"
import "../src/formats/dmx"
import "../src/formats/model"
import "../src/formats/texture"
import "../src/formats/vmdl"
import "../src/presenters"
import "../src/usecases"

// A model of a mesh file with these nodes beside its render mesh.
@(private = "file")
body_model :: proc(mesh, nodes: string, base := "") -> string {
	return fmt.aprintf(`<!-- kv3 encoding:text:version{{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d}} format:modeldoc29:version{{3cec427c-1b0e-4d48-a90a-0436f33a6041}} -->
{{
	rootNode = 
	{{
		_class = "RootNode"
		children = 
		[
			{{
				_class = "RenderMeshList"
				children = 
				[
					{{
						_class = "RenderMeshFile"
						name = "body"
						filename = "%s"
						import_scale = 1.0
					}},
				]
			}},
%s
		]
		base_model_name = "%s"
	}}
}}
`, mesh, nodes, base)
}

@(private = "file")
RAGDOLL_NODES :: `			{
				_class = "PhysicsShapeList"
				children = 
				[
					{
						_class = "Folder"
						name = "Body"
						children = 
						[
							{ _class = "PhysicsShapeCapsule" parent_bone = "pelvis" radius = 3.0 point0 = [ 0.0, 0.0, 0.0 ] point1 = [ 0.0, 0.0, 4.0 ] },
							{ _class = "PhysicsHullFile" parent_bone = "head" filename = "models/prop/head.fbx" },
						]
					},
				]
			},
			{
				_class = "PhysicsJointList"
				children = 
				[
					{ _class = "PhysicsJointConical" parent_body = "pelvis" child_body = "head" },
				]
			},
			{
				_class = "PhysicsBodyMarkupList"
				children = 
				[
					{ _class = "PhysicsBodyMarkup" target_body = "head" mass_override = 4.0 },
				]
			},`

// A box of small triangles, so that levels of detail have some to take away.
@(private = "file")
fine_box_obj :: proc() -> string {
	STEPS :: 6
	b := strings.builder_make()
	for axis in 0 ..< 3 {
		for side in 0 ..< 2 {
			for i in 0 ..= STEPS {
				for k in 0 ..= STEPS {
					p: [3]f32
					p[axis] = side == 0 ? -8 : 8
					p[(axis + 1) % 3] = f32(i) / STEPS * 16 - 8
					p[(axis + 2) % 3] = f32(k) / STEPS * 16 - 8
					fmt.sbprintf(&b, "v %f %f %f\n", p.x, p.y, p.z)
				}
			}
		}
	}
	for face in 0 ..< 6 {
		first := face * (STEPS + 1) * (STEPS + 1) + 1
		for i in 0 ..< STEPS {
			for k in 0 ..< STEPS {
				a := first + i * (STEPS + 1) + k
				corners := face % 2 == 1 ? [4]int{a, a + STEPS + 1, a + STEPS + 2, a + 1} : [4]int{a, a + 1, a + STEPS + 2, a + STEPS + 1}
				fmt.sbprintf(&b, "f %d %d %d\nf %d %d %d\n", corners[0], corners[1], corners[2], corners[0], corners[2], corners[3])
			}
		}
	}
	return strings.to_string(b)
}

// A box on two bones, each vertex on both of them or each on one.
@(private = "file")
two_bone_dmx :: proc(blended: bool) -> string {
	bones := make([]model.Bone, 2)
	bones[0] = {name = "root", parent = -1, rest = model.TRANSFORM_IDENTITY}
	bones[1] = {name = "lid", parent = 0, rest = model.TRANSFORM_IDENTITY}
	mesh := domain.Mesh{name = "body", positions = make([][3]f32, 8), joints = make([][4]u16, 8), weights = make([][4]f32, 8)}
	for i in 0 ..< 8 {
		mesh.positions[i] = {i & 1 != 0 ? 8 : -8, i & 2 != 0 ? 8 : -8, i & 4 != 0 ? 8 : -8}
		mesh.joints[i] = blended ? {0, 1, 0, 0} : {i & 4 != 0 ? 1 : 0, 0, 0, 0}
		mesh.weights[i] = blended ? {.5, .5, 0, 0} : {1, 0, 0, 0}
	}
	indices := [?]u32{0, 2, 3, 0, 3, 1, 4, 5, 7, 4, 7, 6, 0, 1, 5, 0, 5, 4, 2, 6, 7, 2, 7, 3, 0, 4, 6, 0, 6, 2, 1, 3, 7, 1, 7, 5}
	mesh.indices = make([]u32, len(indices))
	copy(mesh.indices, indices[:])
	mesh.parts = make([]model.Mesh_Part, 1)
	mesh.parts[0] = {count = len(indices)}
	return string(dmx.write_model({bones = bones, up_axis = .Z, unit_meters = domain.INCH_METERS}, {mesh}, {"wood"}, "body", .Text))
}

@(private = "file")
shape_list :: proc(nodes: string) -> string {
	return fmt.aprintf(`			{{ _class = "PhysicsShapeList" children = [ %s ] }},`, nodes)
}

@(test)
publish_sees_every_kind_of_collision :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	put_file(t, join(root, "prop.sbproj"), `{"Title":"Prop","Type":"game","Org":"local","Ident":"prop"}`)
	put_file(t, join(root, "Assets", "models", "prop", "prop.obj"), fine_box_obj())
	MESH :: "models/prop/prop.obj"
	Case :: struct {
		what, nodes, base: string,
		collides:          bool,
	}
	cases := make([dynamic]Case)
	for class in ([?]string{"PhysicsShapeCapsule", "PhysicsShapeCylinder", "PhysicsShapeSphere", "PhysicsShapeBox", "PhysicsShapeHull", "PhysicsHullFile", "PhysicsMeshFile", "PhysicsHullFromRender", "PhysicsMeshFromRender"}) {
		append(&cases, Case{what = class, nodes = shape_list(fmt.tprintf(`{{ _class = "%s" }}`, class)), collides = true})
	}
	HULL :: `{ _class = "PhysicsHullFile" filename = "models/prop/hull.fbx" }`
	OFF :: `{ _class = "PhysicsHullFile" disabled = true }`
	append(&cases,
		Case{"in a folder", shape_list(`{ _class = "Folder" name = "a" children = [ ` + HULL + ` ] }`), "", true},
		Case{"in a prefab", `{ _class = "Prefab" target_file = "models/prop/shapes.vmdl_prefab" },`, "", true},
		Case{"in the base model", "", "models/prop/base.vmdl", true},
		Case{"no shapes in the list", shape_list(""), "", false},
		Case{"disabled", shape_list(OFF), "", false},
		Case{"in a disabled folder", shape_list(`{ _class = "Folder" disabled = true children = [ ` + HULL + ` ] }`), "", false},
		Case{"of a break piece", `{ _class = "BreakPieceList" children = [ { _class = "BreakPieceEmbedded" children = [ ` + HULL + ` ] } ] },`, "", false},
	)
	put_file(t, join(root, "Assets", "models", "prop", "shapes.vmdl_prefab"), body_model("", shape_list(HULL)))
	put_file(t, join(root, "Assets", "models", "prop", "base.vmdl"), body_model(MESH, shape_list(HULL)))
	path := join(root, "Assets", "models", "prop", "prop.vmdl")
	for c in cases {
		put_file(t, path, body_model(MESH, c.nodes, c.base))
		check, error := usecases.publish_model_check(s, path, "")
		testing.expect_value(t, error, "")
		testing.expectf(t, check.has_collision == c.collides, "%s: collision %v", c.what, check.has_collision)
		testing.expectf(t, check.can_add_collision == !c.collides, "%s: offers collision %v", c.what, check.can_add_collision)
	}
}

// What holds a character together stays unless it was chosen for that very
// model: made levels leave it byte for byte, made collision is refused.
@(test)
lods_leave_a_ragdoll_alone :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	path := join(root, "Assets", "models", "prop", "prop.vmdl")
	put_file(t, join(root, "Assets", "models", "prop", "prop.obj"), fine_box_obj())
	plain, jointed := body_model("models/prop/prop.obj", ""), body_model("models/prop/prop.obj", RAGDOLL_NODES)
	hulls := usecases.Lod_Options{no_lods = true, collision = domain.COLLISION_DEFAULTS}

	put_file(t, path, plain)
	bare, open_error := usecases.lod_open(s, path, "")
	testing.expect_value(t, open_error, "")
	testing.expect_value(t, usecases.lod_default_collision(bare), domain.Collision_Mode.Hulls)
	made := usecases.lod_build(bare, hulls)
	testing.expect(t, len(made.shapes) > 0)

	// Another tool wrote a ragdoll since it was opened.
	put_file(t, path, jointed)
	_, error := usecases.lod_write(s, bare, made, {no_backup = true}, "")
	testing.expect(t, strings.contains(error, "joint"), error)
	testing.expect_value(t, read_text(path), jointed)

	session, _ := usecases.lod_open(s, path, "")
	testing.expect_value(t, session.bodies.shapes, 2)
	testing.expect_value(t, session.bodies.joints, 1)
	testing.expect_value(t, usecases.lod_default_collision(session), domain.Collision_Mode.None)
	testing.expect(t, usecases.lod_collision_problem(session) != "")

	// Levels alone.
	levels := usecases.lod_build(session, {max_error = usecases.LOD_MAX_ERROR, collision = {mode = .None}})
	testing.expect(t, len(levels.levels) > 0)
	written, levels_error := usecases.lod_write(s, session, levels, {no_backup = true}, "")
	testing.expect_value(t, levels_error, "")
	testing.expect_value(t, written.replaced_shapes, 0)
	testing.expect_value(t, presenters.lod_replaced_text(written), "")
	testing.expect(t, strings.contains(read_text(path), RAGDOLL_NODES), "the ragdoll changed")

	// Chosen for this model: the joints and masses of the bodies go too.
	written, error = usecases.lod_write(s, session, made, {no_backup = true, replace_bodies = true}, "")
	testing.expect_value(t, error, "")
	testing.expect_value(t, written.replaced_shapes, 2)
	testing.expect_value(t, written.replaced_joints, 1)
	testing.expect_value(t, presenters.lod_replaced_text(written), "Replaced 2 collision shapes and 1 joint the model had.")
	doc, _ := vmdl.read(read_text(path), {})
	testing.expect_value(t, vmdl.physics_shape_count(doc.physics), len(made.shapes))
	testing.expect_value(t, len(doc.physics.joints), 0)
	testing.expect_value(t, len(doc.physics.markups), 0)

	// Prefabs in the lists, as s&box's own Human has them, go with the lists;
	// one beside them stays, and that is said.
	put_file(t, join(root, "Assets", "models", "prop", "ragdoll.vmdl_prefab"), body_model("", RAGDOLL_NODES))
	PREFAB :: `{ _class = "Prefab" target_file = "models/prop/ragdoll.vmdl_prefab" },`
	for inside in ([2]bool{true, false}) {
		put_file(t, path, body_model("models/prop/prop.obj", inside ? shape_list(PREFAB) : PREFAB))
		session, _ = usecases.lod_open(s, path, "")
		written, error = usecases.lod_write(s, session, made, {no_backup = true, replace_bodies = true}, "")
		testing.expect_value(t, error, "")
		testing.expect_value(t, written.replaced_shapes, inside ? 2 : 0)
		testing.expect_value(t, written.replaced_joints, inside ? 1 : 0)
		testing.expect_value(t, len(written.notes), inside ? 0 : 1)
	}
}

@(test)
collision_on_moving_bones_is_not_replaced :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	path := join(root, "Assets", "models", "prop", "prop.vmdl")
	Case :: struct {
		what:            string,
		blended:         bool,
		nodes:           string,
		default:         domain.Collision_Mode,
		refused:         bool,
	}
	for c in ([]Case {
		{"a chest without collision", false, "", .Hulls, false},
		{"a chest with one box", false, shape_list(`{ _class = "PhysicsShapeBox" dimensions = [ 1.0, 1.0, 1.0 ] }`), .None, false},
		{"a chest with its root's box", false, shape_list(`{ _class = "PhysicsShapeBox" parent_bone = "root" dimensions = [ 1.0, 1.0, 1.0 ] }`), .None, false},
		{"a chest whose lid collides", false, shape_list(`{ _class = "PhysicsHullFile" parent_bone = "lid" }`), .None, true},
		{"a character without a ragdoll", true, "", .None, true},
	}) {
		put_file(t, join(root, "Assets", "models", "prop", "prop.dmx"), two_bone_dmx(c.blended))
		text := body_model("models/prop/prop.dmx", c.nodes)
		put_file(t, path, text)
		session, open_error := usecases.lod_open(s, path, "")
		testing.expect_value(t, open_error, "")
		testing.expectf(t, session.skinned == c.blended, "%s: skinned %v", c.what, session.skinned)
		testing.expectf(t, usecases.lod_default_collision(session) == c.default, "%s starts with %v", c.what, usecases.lod_default_collision(session))
		made := usecases.lod_build(session, {no_lods = true, collision = {mode = .Hull}})
		written, error := usecases.lod_write(s, session, made, {no_backup = true}, "")
		testing.expectf(t, (error != "") == c.refused, "%s: %q", c.what, error)
		if c.refused {
			testing.expectf(t, read_text(path) == text, "%s changed", c.what)
		} else {
			testing.expectf(t, written.replaced_shapes == (c.nodes == "" ? 0 : 1), "%s: %d shapes said to be replaced", c.what, written.replaced_shapes)
		}
	}
}

@(test)
asset_check_makes_no_collision_over_a_ragdoll :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	put_file(t, join(root, "prop.sbproj"), `{"Title":"Prop","Type":"game","Org":"local","Ident":"prop"}`)
	path := join(root, "Assets", "models", "prop", "prop.vmdl")
	put_file(t, join(root, "Assets", "models", "prop", "prop.obj"), fine_box_obj())
	for nodes in ([]string{RAGDOLL_NODES, shape_list(`{ _class = "PhysicsMeshFile" filename = "models/prop/prop.obj" }`)}) {
		text := body_model("models/prop/prop.obj", nodes)
		put_file(t, path, text)
		report, error := usecases.asset_check(s, {path = root, no_cache = true})
		testing.expect_value(t, error, "")
		defer usecases.asset_check_free(&report)
		report.findings = {{kind = .No_Collision, file = "Assets/models/prop/prop.vmdl", absolute = path, fix = {kind = .Lod, files = {path}, collision = true}}}
		fixed, fix_error := usecases.asset_check_fix(s, &report, {findings = {0}})
		testing.expect_value(t, fix_error, "")
		testing.expect(t, len(fixed.errors) > 0, "nothing is said")
		testing.expect(t, read_text(path) == text, "the model changed")
	}
}

@(test)
gibs_keeps_the_collision_a_model_has :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	models := join(root, "Assets", "models", "prop")
	path := join(models, "prop.vmdl")
	put_file(t, join(models, "prop.obj"), fine_box_obj())
	put_file(t, join(models, "shapes.vmdl_prefab"), body_model("", shape_list(`{ _class = "PhysicsHullFile" filename = "models/prop/hull.fbx" }`)))
	write :: proc(t: ^testing.T, s: usecases.Services, path: string) {
		session, open_error := usecases.gibs_open(s, path, "")
		testing.expect_value(t, open_error, "")
		settings := session.settings
		settings.cut.count = 4
		_, error := usecases.gibs_write(s, session, settings, usecases.gibs_build(session, settings), {no_backup = true}, "")
		testing.expect_value(t, error, "")
	}

	put_file(t, path, body_model("models/prop/prop.obj", `			{ _class = "Prefab" target_file = "models/prop/shapes.vmdl_prefab" },`))
	write(t, s, path)
	testing.expect(t, !strings.contains(read_text(path), "PhysicsShapeList"), "a second collision beside the prefab's")

	// An empty list is no collision: the prop would fall through the floor.
	put_file(t, path, body_model("models/prop/prop.obj", shape_list("")))
	write(t, s, path)
	made, _ := vmdl.read(read_text(path), {})
	testing.expect(t, len(made.physics.shapes) > 0, "no collision")

	// The collision made here last time has become a ragdoll.
	put_file(t, path, body_model("models/prop/prop.obj", RAGDOLL_NODES))
	write(t, s, path)
	kept, _ := vmdl.read(read_text(path), {})
	testing.expect_value(t, len(kept.physics.joints), 1)
	testing.expect_value(t, vmdl.physics_shape_count(kept.physics), 2)
}

@(test)
disabled_nodes_are_not_in_the_model :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	OFF :: `
			{ _class = "PhysicsShapeList" disabled = true children = [ { _class = "PhysicsShapeBox" surface_prop = "stone" } ] },
			{ _class = "PhysicsJointList" disabled = true children = [ { _class = "PhysicsJointWeld" } ] },
			{ _class = "LODGroupList" disabled = true children = [ { _class = "LODGroup" name = "old" switch_threshold = 9.0 meshes = [ "body" ] } ] },
			{ _class = "BreakPieceList" disabled = true children = [ { _class = "BreakPieceExternal" model = "models/old.vmdl" } ] },
			{ _class = "GameDataList" children = [ { _class = "GenericGameData" disabled = true game_class = "prop_data" game_keys = { health = 7.0 } } ] },`
	text := body_model("models/prop/prop.obj", OFF)

	lods, lod_error := vmdl.lod_read(text)
	testing.expect_value(t, lod_error, "")
	testing.expect(t, !lods.has_shape_list && !lods.has_group_list && len(lods.groups) == 0)
	testing.expect_value(t, len(lods.files), 1)
	own, _ := vmdl.own_physics_lists(text)
	testing.expect_value(t, own, vmdl.Physics_Lists{})
	broken, _ := vmdl.break_read(text)
	testing.expect(t, !broken.has_shapes && !broken.has_data && len(broken.pieces) == 0 && broken.joints == 0 && broken.lods == 0 && len(broken.surfaces) == 0)

	// What is written goes beside them, and is what is read back.
	text, _ = vmdl.splice_physics(text, {shapes = {{class = .Sphere, radius = 2}}}, {.Shapes})
	text, _ = vmdl.splice_break(text, {health = 40}, {{model = "models/new.vmdl"}})
	text, _ = vmdl.splice_lods(text, lods, {groups = {{name = "LOD0", meshes = {"body"}}, {name = "LOD1", threshold = 5}}})
	lods, _ = vmdl.lod_read(text)
	testing.expect(t, lods.has_shape_list && len(lods.groups) == 2)
	broken, _ = vmdl.break_read(text)
	testing.expect(t, len(broken.pieces) == 1 && broken.data.health == 40)
	for old in ([?]string{`surface_prop = "stone"`, `name = "old"`, "models/old.vmdl", "health = 7.0"}) {
		testing.expectf(t, strings.contains(text, old), "%s went", old)
	}

	// One mesh of two, one shape of two, and a chain of Sway's.
	mixed := body_model("models/prop/prop.obj", `
			{ _class = "RenderMeshList" children = [ { _class = "RenderMeshFile" disabled = true name = "spare" filename = "models/prop/spare.obj" } ] },
			{ _class = "PhysicsShapeList" children = [
				{ _class = "Folder" name = "Loose_bones" children = [
					{ _class = "Folder" name = "tail" children = [ { _class = "PhysicsShapeSphere" parent_bone = "tail" }, { _class = "PhysicsShapeSphere" parent_bone = "tail_end" disabled = true } ] },
					{ _class = "Folder" name = "hair" disabled = true children = [ { _class = "PhysicsShapeSphere" parent_bone = "hair" } ] },
				] },
			] },`)
	lods, _ = vmdl.lod_read(mixed)
	testing.expect_value(t, len(lods.files), 1)
	sway, sway_error := vmdl.read_sway(mixed)
	testing.expect_value(t, sway_error, "")
	if testing.expect_value(t, len(sway.groups), 1) {
		testing.expect_value(t, sway.groups[0].name, "tail")
		testing.expect_value(t, len(sway.groups[0].shapes), 1)
	}
	off, _ := strings.replace_all(mixed, `name = "Loose_bones"`, `name = "Loose_bones" disabled = true`)
	sway, _ = vmdl.read_sway(off)
	testing.expect(t, vmdl.sway_empty(sway))
}

// The editor keeps its pictures in the project, by the asset's path in
// lowercase, those of cloud assets in a folder of their own.
@(test)
asset_check_shows_the_editors_pictures :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	put_picture :: proc(t: ^testing.T, path: string, shade: u8) {
		pixels := make([]u8, 4 * 4 * 4)
		for &p, i in pixels {
			p = i % 4 == 3 ? 255 : shade
		}
		put_file(t, path, string(texture.encode_png({width = 4, height = 4, pixels = pixels})))
	}
	thumbs := join(root, ".sbox", "thumbnails")
	put_picture(t, join(thumbs, "models", "crate.vmdl.png"), 40)
	put_picture(t, join(thumbs, "models", "hero.vmdl.png"), 80)
	put_picture(t, join(thumbs, ".cloud", "models", "crate.vmdl.png"), 120)
	assets, cloud := join(root, "Assets"), join(root, ".sbox", "cloud")
	index := ac.Index{roots = {{.Project, "game", assets}, {.Cloud, "cloud", cloud}}}
	report := usecases.Asset_Check_Report{project_dir = root, index = &index}
	Case :: struct {
		file:  string,
		shade: u8,
	}
	for c in ([]Case {
		{join(assets, "models", "crate.vmdl"), 40},
		{join(assets, "models", "Hero.vmdl"), 80},
		{join(cloud, "models", "crate.vmdl"), 120},
	}) {
		img, kind, _, ok := usecases.asset_check_preview(s, &report, c.file, 64)
		if testing.expectf(t, ok && kind == .Image, "%s has no picture", c.file) {
			testing.expectf(t, img.pixels[0] == c.shade, "%s shows another's picture (%d)", c.file, img.pixels[0])
		}
	}
	_, _, _, found := usecases.asset_check_preview(s, &report, join(assets, "models", "none.vmdl"), 64)
	testing.expect(t, !found)
}

// Only the ragdoll's shapes written: Sway's bodies stay with its joints.
@(test)
ragdoll_shapes_alone_leave_sway_its_bodies :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	path := join(root, "Assets", "models", "prop", "prop.vmdl")
	put_file(t, join(root, "Assets", "models", "prop", "prop.dmx"), two_bone_dmx(true))
	put_file(t, path, body_model("models/prop/prop.dmx", `
			{ _class = "PhysicsShapeList" children = [ { _class = "Folder" name = "Loose_bones" children = [ { _class = "Folder" name = "lid" children = [ { _class = "PhysicsShapeSphere" parent_bone = "lid" radius = 1.0 } ] } ] } ] },
			{ _class = "PhysicsJointList" children = [ { _class = "Folder" name = "Loose_bones" children = [ { _class = "Folder" name = "lid" children = [ { _class = "PhysicsJointWeld" parent_body = "root" child_body = "lid" } ] } ] } ] },`))
	source, open_error := usecases.retarget_open(s, path, context.allocator, "", false, static_meshes = true)
	testing.expect_value(t, open_error, "")
	_, error := usecases.ragdoll_write(s, {source = source, node_scale = 1}, {}, {lists = {.Shapes}, no_backup = true}, "")
	testing.expect_value(t, error, "")
	sway, _ := vmdl.read_sway(read_text(path))
	if testing.expect_value(t, len(sway.groups), 1) {
		testing.expect_value(t, len(sway.groups[0].shapes), 1)
		testing.expect_value(t, len(sway.groups[0].joints), 1)
	}
}

// Drag holds a body back against the world: told of by both tools, taken out by
// the fix and put back by its undo. Sway's bodies need theirs, and a little
// drag or a node that is switched off is nobody's business.
@(test)
dragged_bodies_are_told_of_and_mended :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	put_file(t, join(root, "prop.sbproj"), `{"Title":"Prop","Type":"game","Org":"local","Ident":"prop"}`)
	path := join(root, "Assets", "models", "prop", "prop.vmdl")
	put_file(t, join(root, "Assets", "models", "prop", "prop.dmx"), two_bone_dmx(false))
	nodes :: proc(own, sway: string) -> string {
		return fmt.aprintf(`
			{{ _class = "PhysicsShapeList" children = [ {{ _class = "PhysicsShapeSphere" parent_bone = "root" radius = 1.0 }}, {{ _class = "Folder" name = "Loose_bones" children = [ {{ _class = "Folder" name = "lid" children = [ {{ _class = "PhysicsShapeSphere" parent_bone = "lid" radius = 1.0 }} ] }} ] }} ] }},
			{{ _class = "PhysicsBodyMarkupList" children = [
				{{ _class = "PhysicsBodyMarkup" target_body = "root" mass_override = 4.0 linear_damping = %s angular_damping = 9.0 }},
				{{ _class = "PhysicsBodyMarkup" target_body = "root" linear_damping = 8.0 disabled = true }},
				{{ _class = "Folder" name = "Loose_bones" children = [ {{ _class = "Folder" name = "lid" children = [ {{ _class = "PhysicsBodyMarkup" target_body = "lid" linear_damping = %s }} ] }} ] }},
			] }},`, own, sway)
	}
	tell :: proc(t: ^testing.T, s: usecases.Services, root, path: string) -> (report: usecases.Asset_Check_Report, found: int, noted: bool) {
		error: string
		report, error = usecases.asset_check(s, {path = root, no_cache = true, options = {only = {.High_Damping}}})
		testing.expect_value(t, error, "")
		session, open_error := usecases.ragdoll_open(s, path, "")
		testing.expect_value(t, open_error, "")
		for n in session.notes {
			noted ||= strings.contains(n, "linear_damping") && strings.contains(n, "root 8")
		}
		return report, len(report.findings), noted
	}
	put_file(t, path, body_model("models/prop/prop.dmx", nodes("0.3", "2.5")))
	report, found, noted := tell(t, s, root, path)
	usecases.asset_check_free(&report)
	testing.expect_value(t, found, 0)
	testing.expect(t, !noted)

	text := body_model("models/prop/prop.dmx", nodes("8.0", "2.5"))
	put_file(t, path, text)
	report, found, noted = tell(t, s, root, path)
	defer usecases.asset_check_free(&report)
	testing.expect(t, noted, "ragdoll says nothing of it")
	if !testing.expect_value(t, found, 1) {
		return
	}
	testing.expect_value(t, report.findings[0].severity, ac.Severity.Warning)
	testing.expect_value(t, report.findings[0].line, 1 + strings.count(text[:strings.index(text, "8.0")], "\n"))
	fixed, fix_error := usecases.asset_check_fix(s, &report, {findings = {0}})
	testing.expect_value(t, fix_error, "")
	for e in fixed.errors {
		testing.expect_value(t, e, "no s&box install: nothing to compile with")
	}
	testing.expect_value(t, read_text(path), body_model("models/prop/prop.dmx", nodes("0.0", "2.5")))
	undone, undo_error := usecases.asset_check_undo(s, root)
	testing.expect(t, undo_error == "" && len(undone.errors) == 0)
	testing.expect_value(t, read_text(path), text)

	// What Toolgun writes itself has none, whatever stood there.
	session, _ := usecases.ragdoll_open(s, path, "")
	session.swayed = nil
	ragdoll: domain.Ragdoll
	ragdoll.bodies = make([]domain.Ragdoll_Body, 1)
	ragdoll.bodies[0] = {name = "root", shape = .Sphere, radius = 1, mass = 4}
	_, write_error := usecases.ragdoll_write(s, session, ragdoll, {no_backup = true}, "")
	testing.expect_value(t, write_error, "")
	doc, _ := vmdl.read(read_text(path), {})
	for m in doc.physics.markups {
		testing.expectf(t, m.body == "lid" || m.drag == 0, "%s is written with a drag of %g", m.body, m.drag)
	}
}

// As xdotool's click and a tap on a touchpad came through on X11 with a
// window manager: from the device and from the pointer, one after the other.
@(test)
one_click_is_one_click_on_x11 :: proc(t: ^testing.T) {
	Generic :: struct {
		type:              c.int,
		serial:            c.ulong,
		send_event:        b32,
		display:           rawptr,
		extension, evtype: c.int,
		cookie:            c.uint,
		data:              rawptr,
	}
	Device :: struct {
		type:              c.int,
		serial:            c.ulong,
		send_event:        b32,
		display:           rawptr,
		extension, evtype: c.int,
		time:              c.ulong,
	}
	Core :: struct {
		type:                    c.int,
		serial:                  c.ulong,
		send_event:              b32,
		display:                 rawptr,
		window, root, subwindow: c.ulong,
		time:                    c.ulong,
	}
	// SDL's part: a press while it is down, or a release while it is up, is
	// no news.
	Button :: struct {
		clicks: adapters.X11_Clicks,
		down:   bool,
		seen:   int,
	}
	report :: proc(b: ^Button, down: bool, button: u8 = 1) {
		if b.down == down {
			return
		}
		b.down = down
		if !adapters.x11_click_copied(&b.clicks, down, button) && !down {
			b.seen += 1
		}
	}
	send :: proc(b: ^Button, down: bool, time: c.ulong) {
		device := Device{type = 35, evtype = down ? 4 : 5, time = time}
		event := Generic{type = 35, evtype = device.evtype, data = &device}
		adapters.x11_clicks_event(&b.clicks, &event)
		report(b, down)
	}
	short, slow, double: Button
	for down in ([?]bool{true, false, true, false}) {
		send(&short, down, 5000)
	}
	testing.expect_value(t, short.seen, 1)
	for down in ([?]bool{true, true, false, false}) {
		send(&slow, down, down ? 5000 : 5080)
	}
	testing.expect_value(t, slow.seen, 1)
	// A second click right after the first is one, whole or copied.
	for time in ([?]c.ulong{5000, 5000, 5060, 5060}) {
		send(&double, true, time)
		send(&double, false, time)
	}
	testing.expect_value(t, double.seen, 2)
	// The copies of both come after both. Another click comes later, also when the
	// server's time starts over, and one of another button at any time.
	late: Button
	for time in ([?]c.ulong{5000, 5060, 5000, 5060, 5200, 4294967290, 10}) {
		send(&late, true, time)
		send(&late, false, time)
	}
	testing.expect_value(t, late.seen, 5)

	// Without XInput, and with no X at all.
	plain: Button
	for down in ([?]bool{true, false, true, false}) {
		event := Core{type = down ? 4 : 5, time = 7000}
		adapters.x11_clicks_event(&plain.clicks, &event)
		report(&plain, down)
	}
	testing.expect_value(t, plain.seen, 1)
	motion := Core{type = 6, time = 7000}
	adapters.x11_clicks_event(&plain.clicks, &motion)
	for down in ([?]bool{true, false, true, false}) {
		report(&plain, down)
	}
	testing.expect_value(t, plain.seen, 3)
}
