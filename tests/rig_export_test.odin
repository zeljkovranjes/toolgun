package tests

import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/formats/fbx"
import "../src/formats/gltf"
import "../src/formats/kv3"
import "../src/formats/model"
import "../src/formats/obj"
import "../src/formats/texture"
import "../src/formats/vmdl"
import "../src/usecases"

@(test)
rig_export_override_accepts_only_quality_failures :: proc(t: ^testing.T) {
	r: domain.Rig_Validation_Report
	defer delete(r.issues)
	defer delete(r.stress_tests)
	testing.expect(t, domain.rig_report_can_override(r))
	testing.expect(t, !domain.rig_report_passed(r))
	r.authored = true
	testing.expect(t, domain.rig_report_passed(r))
	testing.expect(t, !domain.rig_report_can_override(r))
	r.authored = false
	append(&r.issues, domain.Rig_Validation_Issue{code = "surface-reversal"})
	for code in ([]string{"skinning-candidate", "joint-placement", "helper-placement", "weight-region", "weight-ownership", "nondeforming-influence", "weight-bleeding", "head-weight-bleeding", "surface-seam", "deformation", "joint-deformation", "native-deformation"}) {
		append(&r.issues, domain.Rig_Validation_Issue{code = code, error = true})
		testing.expectf(t, domain.rig_report_can_override(r), "quality issue %s before stress tests", code)
	}
	append(&r.stress_tests, domain.Rig_Stress_Result{maximum_stretch = 10, minimum_area_ratio = .05})
	testing.expect(t, domain.rig_report_can_override(r))
	testing.expect(t, !domain.rig_report_passed(r))
	for code in ([]string{"profile", "duplicate", "hierarchy", "frame", "mapping", "required", "weights", "influences", "normalization", "cancelled", "unknown"}) {
		append(&r.issues, domain.Rig_Validation_Issue{code = code, error = true})
		testing.expectf(t, !domain.rig_report_can_override(r), "mixed quality and %s errors", code)
		pop(&r.issues)
	}
}

@(test)
rig_export_override_rejects_non_finite_stress_results :: proc(t: ^testing.T) {
	r: domain.Rig_Validation_Report
	defer delete(r.issues)
	defer delete(r.stress_tests)
	defer delete(r.joint_stress_tests)
	defer delete(r.native_stress_tests)
	append(&r.issues, domain.Rig_Validation_Issue{code = "deformation", error = true})
	append(&r.stress_tests, domain.Rig_Stress_Result{non_finite_measurements = 1})
	testing.expect(t, !domain.rig_report_can_override(r))
	r.stress_tests[0] = {maximum_stretch = math.INF_F32}
	testing.expect(t, !domain.rig_report_can_override(r))
	r.stress_tests[0] = {maximum_stretch = 5}
	append(&r.joint_stress_tests, domain.Rig_Stress_Result{non_finite_vertices = 1})
	testing.expect(t, !domain.rig_report_can_override(r))
	r.joint_stress_tests[0] = {folded_area_fraction = math.nan_f32()}
	testing.expect(t, !domain.rig_report_can_override(r))
	r.joint_stress_tests[0] = {minimum_area_ratio = .01}
	append(&r.native_stress_tests, domain.Rig_Stress_Result{source_edge_length = math.nan_f32()})
	testing.expect(t, !domain.rig_report_can_override(r))
	r.native_stress_tests[0] = {source_edge_length = 2}
	testing.expect(t, domain.rig_report_can_override(r))
}

// A tube along +Y around three bones (root at the feet, then up), with
// corner normals, uvs, colours and two materials; each vertex shares its
// weight between the two bones it lies between.
@(private = "file")
tube :: proc() -> (character: ^domain.Rig_Character, rig: ^domain.Rig_Generated) {
	SEGMENTS :: 12
	RINGS :: 9
	vertices := make([dynamic][3]f32)
	for r in 0 ..< RINGS {
		y := f32(r) * 20
		for s in 0 ..< SEGMENTS {
			a := f32(s) / SEGMENTS * 2 * math.PI
			append(&vertices, [3]f32{10 * math.cos(a), y, 10 * math.sin(a)})
		}
	}
	triangles := make([dynamic]i32)
	materials := make([dynamic]i32)
	for r in 0 ..< RINGS - 1 {
		for s in 0 ..< SEGMENTS {
			a := i32(r * SEGMENTS + s)
			b := i32(r * SEGMENTS + (s + 1) % SEGMENTS)
			c := a + SEGMENTS
			d := b + SEGMENTS
			append(&triangles, a, c, b, b, c, d)
			append(&materials, i32(r < 4 ? 0 : 1), i32(r < 4 ? 0 : 1))
		}
	}
	normals := make([][3]f32, len(triangles))
	uvs := make([][2]f32, len(triangles))
	colors := make([][4]f32, len(triangles))
	for v, i in triangles {
		p := vertices[v]
		normals[i] = domain.rig_normalize({p.x, 0, p.z})
		uvs[i] = {f32(v % SEGMENTS) / SEGMENTS, p.y / 160}
		colors[i] = {1, p.y / 160, .5, 1}
	}
	character = new(domain.Rig_Character)
	character^ = {
		name = "tube",
		meshes = make([]domain.Rig_Mesh_Part, 1),
		materials = make([]domain.Rig_Source_Material, 2),
	}
	character.meshes[0] = {
		name               = "body",
		vertices           = vertices[:],
		triangles          = triangles[:],
		corner_normals     = normals,
		uv_sets            = slice.clone([]model.UV_Set{{values = uvs}}),
		corner_colors      = colors,
		triangle_materials = materials[:],
	}
	character.materials[0] = domain.RIG_SOURCE_MATERIAL_DEFAULT
	character.materials[0].name = "skin"
	character.materials[0].color_factor = [3]f32{.8, .6, .5}
	character.materials[1] = domain.RIG_SOURCE_MATERIAL_DEFAULT
	character.materials[1].name = "shirt cloth"
	character.materials[1].double_sided = true

	profile := new(domain.Rig_Profile)
	profile^ = {version = 1, id = "test", name = "Test", maximum_influences = 4}
	definitions := []domain.Rig_Bone_Definition{{role = "Root", name = "root", required = true, deform = true}, {role = "Pelvis", name = "pelvis", parent = "Root", required = true, deform = true}, {role = "Head", name = "ns:head", parent = "Pelvis", required = true, deform = true}}
	profile.bones = slice.clone(definitions)
	quarter := domain.rig_q_axis_angle({0, 0, 1}, math.PI / 2)
	rig = new(domain.Rig_Generated)
	rig^ = {
		profile = profile,
		bones   = slice.clone([]domain.Rig_Bone{{role = "Root", name = "root", parent = -1, position = {0, 0, 0}, rotation = 1, deform = true}, {role = "Pelvis", name = "pelvis", parent = 0, position = {0, 60, 0}, rotation = quarter, deform = true}, {role = "Head", name = "ns:head", parent = 1, position = {0, 130, 2}, rotation = domain.rig_q_axis_angle({0, 1, 0}, .3) * quarter, deform = true}}),
	}
	rig.weights = make(domain.Rig_Weights, 1)
	rig.weights[0] = make([][]domain.Rig_Influence, len(vertices))
	for p, v in vertices {
		row := make([]domain.Rig_Influence, 2)
		switch {
		case p.y <= 60:
			t := p.y / 60
			row[0], row[1] = {1, t}, {0, 1 - t}
		case:
			t := min(1, (p.y - 60) / 70)
			row[0], row[1] = {2, t}, {1, 1 - t}
		}
		if row[0].weight < row[1].weight {
			row[0], row[1] = row[1], row[0]
		}
		if row[1].weight <= 0 {
			row = row[:1]
			row[0].weight = 1
		}
		rig.weights[0][v] = row
	}
	append(&rig.report.stress_tests, domain.Rig_Stress_Result{pose = "Neutral", maximum_stretch = 1, minimum_area_ratio = 1})
	return
}

@(test)
creature_joint_edits_survive_rebinding_and_rescaled_templates :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	c, _ := tube()
	w := domain.rig_wizard_make(nil)
	if !testing.expect_value(t, usecases.rig_load_creature(w, c, .Snake), "") {
		return
	}
	end := len(w.creature_bones)-1
	first, last := w.creature_bones[0], w.creature_bones[end]
	testing.expect(t, abs(last.position.y-first.position.y) > 128)
	for b, i in w.creature_bones {
		testing.expect_value(t, b.parent, i-1)
		testing.expect(t, abs(b.position.x) < 4 && abs(b.position.z) < 4)
	}
	stale := domain.rig_wizard_copy_for_continuation(w)
	_, bad := domain.rig_creature_add_bone(w, last.name, "HEAD")
	testing.expect(t, bad != "" && domain.rig_wizard_can_accept(w, stale))
	_, bad = domain.rig_creature_add_bone(w, "no_parent", "tip")
	testing.expect(t, bad != "")
	name, e := domain.rig_creature_add_bone(w, last.name, "fin")
	if !testing.expect_value(t, e, "") {
		return
	}
	testing.expect(t, !domain.rig_wizard_can_accept(w, stale))
	testing.expect(t, domain.rig_creature_remove_bone(w, last.name) != "")
	position := last.position + [3]f32{9, 0, 0}
	testing.expect_value(t, domain.rig_wizard_correct(w, name, position), "")
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := join(folder, "appendages.json")
	testing.expect_value(t, usecases.rig_save_creature_template(s, w, path), "")
	testing.expect_value(t, domain.rig_creature_remove_bone(w, name), "")
	testing.expect_value(t, len(w.anatomy.points), end+1)
	larger, _ := tube()
	for &v in larger.meshes[0].vertices {
		v = 2*v + [3]f32{4, 1, 7}
	}
	other := domain.rig_wizard_make(nil)
	testing.expect_value(t, usecases.rig_load_creature(other, larger, .Snake), "")
	if !testing.expect_value(t, usecases.rig_apply_creature_template(s, other, path), "") {
		return
	}
	testing.expect_value(t, domain.rig_wizard_continue(other), "")
	if !testing.expect(t, other.rig != nil && len(other.rig.bones) == end+2) {
		return
	}
	fin := other.rig.bones[end+1]
	testing.expect_value(t, fin.parent, end)
	testing.expect_value(t, fin.name, "fin")
	testing.expect(t, domain.rig_distance(fin.position, position*2 + [3]f32{4, 1, 7}) < .001)
	testing.expect_value(t, domain.rig_export_validate(larger, other.rig, {.Glb, .Vmdl}), "")
	testing.expect_value(t, domain.rig_wizard_correct(other, name, position), "")
	testing.expect(t, other.rig == nil && other.step == .Body)
}

@(test)
creature_existing_hierarchy_handles_file_order_and_rejects_cycles :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c, _ := tube()
	w := domain.rig_wizard_make(nil)
	c.existing_bones = {{name = "end", parent = 2, position = {0, 140, 0}}, {name = "base", parent = -1}, {name = "mid", parent = 1, position = {0, 80, 0}}}
	if !testing.expect_value(t, usecases.rig_load_creature(w, c, .Existing), "") {
		return
	}
	testing.expect_value(t, w.creature_bones[0].name, "base")
	testing.expect_value(t, w.creature_bones[2].name, "end")
	testing.expect_value(t, w.creature_bones[2].parent, 1)
	c.existing_bones[1].parent = 0
	testing.expect(t, usecases.rig_load_creature(w, c, .Existing) != "")
	testing.expect_value(t, w.creature_bones[1].name, "mid")
}

// A file's own skeleton keeps how its joints are turned in every format, or a
// clip made for the file bends the result out of shape.
@(test)
creature_existing_joints_stay_turned_in_every_output :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	put_file(t, join(folder, "example.sbproj"), `{"Title":"Test","Type":"game","Ident":"test","Org":"local"}`)
	s := adapters.os_services()
	c, made := tube()
	made.bones[0].rotation = domain.rig_q_axis_angle({1, 0, 0}, -.7)
	made.bones[2].name = "head"
	glb, _, glb_error := domain.rig_export_gltf(c, made, "", c.materials, true, {})
	testing.expect_value(t, glb_error, "")
	plain, plain_error := domain.rig_export_fbx(c, made, c.materials)
	testing.expect_value(t, plain_error, "")
	turned, turned_rig := domain.rig_z_up(c, made)
	standing, standing_error := domain.rig_export_fbx(&turned, &turned_rig, c.materials, z_up = true)
	testing.expect_value(t, standing_error, "")

	// A clip that bends every joint, as it is keyed: against the parent.
	pose :: proc(skeleton: model.Skeleton, bend: bool, allocator := context.allocator) -> []model.Transform {
		skeleton := skeleton
		skeleton.bones = slice.clone(skeleton.bones, allocator)
		if bend {
			for &b in skeleton.bones {
				if b.name == "pelvis" || b.name == "head" {
					b.rest.rotation = b.rest.rotation * domain.rig_q_axis_angle({0, 0, 1}, .6)
				}
			}
		}
		world := make([]model.Transform, len(skeleton.bones), allocator)
		model.rest_world(skeleton, world)
		return world
	}
	wanted: model.Skeleton
	wanted.bones = make([]model.Bone, len(made.bones))
	for b, i in made.bones {
		position, rotation := domain.rig_bone_local(made, i)
		wanted.bones[i] = {name = b.name, parent = b.parent, rest = {position / 100, rotation, 1}}
	}
	for source, k in ([?]struct {
			name: string,
			data: []byte,
		}{{"bind.glb", glb}, {"bind.fbx", plain}, {"standing.fbx", standing}}) {
		path := join(folder, "source", source.name)
		put_file(t, path, string(source.data))
		request := usecases.Rig_Request{path = path, creature = .Existing, fingers = {.L = -1, .R = -1}}
		result, run_error := usecases.rig_run(s, request)
		if !testing.expect_value(t, run_error, "") {
			continue
		}
		defer usecases.rig_close_character(result.wizard.character)
		out := join(folder, "Assets", fmt.tprintf("out%d", k))
		files, save_error := usecases.rig_export(s, result.wizard.character, result.wizard.rig, {"kept", out, {.Fbx, .Glb, .Gltf, .Vmdl}}, allow_deformation_errors = true, meshopt = true)
		if !testing.expect_value(t, save_error, "") || !testing.expect_value(t, len(files), 4) {
			continue
		}
		for file in files {
			opened, open_error := usecases.retarget_open(s, file)
			testing.expect_value(t, open_error, "")
			unit := strings.has_suffix(file, ".vmdl") ? f32(.0254) : opened.skeleton.unit_meters
			for bend in ([2]bool{false, true}) {
				have, want := pose(opened.skeleton, bend), pose(wanted, bend)
				for b, i in wanted.bones {
					found := -1
					for other, j in opened.skeleton.bones {
						found = other.name == b.name ? j : found
					}
					if !testing.expectf(t, found >= 0, "%s from %s lacks %s", filepath.base(file), source.name, b.name) {
						continue
					}
					at, turn := have[found].translation * unit, have[found].rotation
					testing.expectf(t, domain.rig_distance(at, want[i].translation) < 1e-4, "%s from %s, bent %v: %s is at %v, not %v", filepath.base(file), source.name, bend, b.name, at, want[i].translation)
					testing.expectf(t, abs(domain.rig_q_dot(turn, want[i].rotation)) > .99999, "%s from %s, bent %v: %s is turned %v, not %v", filepath.base(file), source.name, bend, b.name, turn, want[i].rotation)
				}
			}
		}
	}
}

// Turning the model to the front turns its joints along, a template brings them
// back, and the root put above several is where their clips expect none.
@(test)
creature_existing_joints_turn_with_the_model :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	tilt := domain.rig_q_axis_angle({1, 0, 0}, .5)
	c, _ := tube()
	c.existing_bones = {{"base", -1, {0, 10, 0}, tilt}, {"tip", 0, {0, 140, 0}, 1}, {"prop", -1, {5, 60, 0}, tilt}}
	domain.rig_creature_orient(c, .Existing, .Pos_X)
	w := domain.rig_wizard_make(nil)
	if !testing.expect_value(t, usecases.rig_load_creature(w, c, .Existing), "") {
		return
	}
	// What pointed along +X points along +Z now.
	front := domain.rig_rotate(w.creature_bones[2].rotation, {1, 0, 0})
	testing.expectf(t, domain.rig_distance(front, {0, 0, 1}) < 1e-5, "the tip faces %v", front)
	testing.expect_value(t, w.creature_bones[0].position, [3]f32{})
	testing.expect_value(t, domain.rig_wizard_continue(w), "")
	for row in w.rig.weights[0] {
		for influence in row {
			testing.expect(t, influence.bone != 0, "the root above the file's own moves the skin")
		}
	}
	name, added := domain.rig_creature_add_bone(w, "base", "fin")
	testing.expect_value(t, added, "")
	path := join(folder, "template.json")
	testing.expect_value(t, usecases.rig_save_creature_template(s, w, path), "")
	again := domain.rig_wizard_make(nil)
	testing.expect_value(t, usecases.rig_load_creature(again, c, .Existing), "")
	testing.expect_value(t, usecases.rig_apply_creature_template(s, again, path), "")
	for b, i in again.creature_bones {
		kept := w.creature_bones[i]
		testing.expectf(t, abs(domain.rig_q_dot(b.rotation, kept.rotation)) > .99999, "the template turned %s", b.name)
		if b.name == name {
			testing.expect_value(t, kept.rotation, w.creature_bones[kept.parent].rotation)
		}
	}
}

@(test)
rig_part_drag_and_pin_round_trip_without_pulling_a_shared_seam :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	c, base := tube()
	p, ok := usecases.rig_parse_attachment("1:2@0.5,0,-1=Head")
	testing.expect(t, ok)
	_, selected, shared := domain.rig_part_vertices(c, p.part)
	testing.expect_value(t, selected, 48)
	testing.expect_value(t, shared, 12)
	before := c.meshes[0].vertices[60]
	moved, error := domain.rig_attach_parts(c, base, {{part = p.part, offset = p.offset}})
	if !testing.expect(t, error == "" && moved.adjusted != nil) {
		return
	}
	testing.expect(t, slice.equal(moved.weights[0][60], base.weights[0][60]))
	testing.expect_value(t, moved.adjusted.meshes[0].vertices[60], before + p.offset)
	testing.expect_value(t, c.meshes[0].vertices[60], before)
	testing.expect_value(t, moved.adjusted.meshes[0].vertices[48], c.meshes[0].vertices[48])
	rig, e := domain.rig_attach_parts(c, base, {p})
	testing.expect_value(t, e, "")
	testing.expect_value(t, rig.weights[0][60][0], domain.Rig_Influence{2, 1})
	testing.expect_value(t, len(base.weights[0][60]), 2)
	testing.expect(t, slice.equal(rig.weights[0][48], base.weights[0][48]))
	files, saved := usecases.rig_export(adapters.os_services(), c, rig, {"edited", folder, {.Fbx}})
	if !testing.expectf(t, saved == "" && len(files) > 0, "%s", saved) {
		return
	}
	data, err := os.read_entire_file(join(folder, "edited.fbx"), context.allocator)
	testing.expect_value(t, err, nil)
	back, read_error := fbx.read_character(data, "edited", "")
	if !testing.expect(t, read_error == "" && len(back.existing_skin) == 1) {
		return
	}
	testing.expect(t, domain.rig_distance(back.meshes[0].vertices[60], before + p.offset) < .001)
	row := back.existing_skin[0][60]
	testing.expect_value(t, row.weights[0], f32(1))
	testing.expect_value(t, back.existing_bones[row.joints[0]].name, "ns:head")
	for invalid in ([]domain.Rig_Attachment{{part = {0, -1}, role = "Head"}, {part = {7, -1}, role = "Head"}, {part = {0, 0}, role = "unknown"}}) {
		unchanged, problem := domain.rig_attach_parts(c, base, {p, invalid})
		testing.expect(t, problem != "" && unchanged == base)
	}
	for text in ([]string{"0=Head", "1:0=Head", "2", "2=", "1@1,2=Head"}) {
		_, parsed := usecases.rig_parse_attachment(text)
		testing.expect(t, !parsed)
	}
}

@(test)
rig_export_force_saves_an_untested_skin_without_passing_validation :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	character, rig := tube()
	defer domain.rig_validation_release(character)
	rig.bones[2].position.x = 100
	rig.report = domain.rig_validator_validate(character, rig)
	testing.expect_value(t, len(rig.report.stress_tests), 0)
	request := domain.Rig_Export_Request{directory = folder, file_name = "untested", formats = {.Fbx}}
	_, blocked := usecases.rig_export(s, character, rig, request)
	testing.expect(t, strings.contains(blocked, "--allow-deformation-errors"))
	path := join(folder, "untested.fbx")
	testing.expect(t, s.files.kind(path) == .Missing)
	_, error := usecases.rig_export(s, character, rig, request, allow_deformation_errors = true)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect(t, !domain.rig_report_passed(rig.report))
	scene, read_error := fbx.read(transmute([]byte)read_text(path))
	if testing.expect_value(t, read_error, "") {
		expect_bones(t, scene.skeleton, rig, 1, same_name, "forced FBX")
		expect_weights(t, scene, character, rig, 1, same_name, "forced FBX")
	}
}

@(test)
rig_export_force_checks_the_actual_skin_before_optimization :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	request := domain.Rig_Export_Request{directory = folder, file_name = "broken", formats = {.Fbx}}
	for problem in ([]string{"parent", "frame", "mapping", "missing skin", "vertex count", "empty row", "bone index", "non-finite", "negative", "sum", "triangle", "material", "unreported stress"}) {
		character, rig := tube()
		append(&rig.report.issues, domain.Rig_Validation_Issue{code = "joint-placement", error = true})
		switch problem {
		case "parent":
			rig.bones[1].parent = 1
		case "frame":
			rig.bones[1].rotation = 0
		case "mapping":
			rig.bones[2].parent = 0
		case "missing skin":
			rig.weights = nil
		case "vertex count":
			rig.weights[0] = rig.weights[0][:1]
		case "empty row":
			rig.weights[0][0] = nil
		case "bone index":
			rig.weights[0][0][0].bone = i32(len(rig.bones))
		case "non-finite":
			rig.weights[0][0][0].weight = math.nan_f32()
		case "negative":
			rig.weights[0][0] = {{0, -.5}, {1, 1.5}}
		case "sum":
			rig.weights[0][0][0].weight = .25
		case "triangle":
			character.meshes[0].triangles[0] = -1
		case "material":
			character.materials[0].opacity_factor = math.nan_f32()
		case "unreported stress":
			clear(&rig.report.issues)
			rig.report.stress_tests[0].largest_fold = math.INF_F32
		}
		_, error := usecases.rig_export(s, character, rig, request, allow_deformation_errors = true, meshopt = true)
		testing.expectf(t, error != "" && !strings.contains(error, "--allow-deformation-errors"), "must refuse %s", problem)
		testing.expectf(t, s.files.kind(join(folder, "broken.fbx")) == .Missing, "wrote a file for %s", problem)
	}
}

// A reader's mesh vertex at position (in the file's units times scale)
// carries the weights of the character vertex there, by bone name.
@(private = "file")
expect_weights :: proc(t: ^testing.T, scene: model.Scene, character: ^domain.Rig_Character, rig: ^domain.Rig_Generated, scale: f32, name_of: proc(name: string) -> string, label: string) {
	at := make(map[[3]i32]int)
	for p, v in character.meshes[0].vertices {
		at[{i32(math.round(p.x * 100)), i32(math.round(p.y * 100)), i32(math.round(p.z * 100))}] = v
	}
	checked := 0
	for m in scene.meshes {
		testing.expectf(t, len(m.weights) == len(m.positions), "%s: the mesh is skinned", label)
		for p, i in m.positions {
			q := p * scale
			v, found := at[{i32(math.round(q.x * 100)), i32(math.round(q.y * 100)), i32(math.round(q.z * 100))}]
			if !testing.expectf(t, found, "%s: vertex %v is a character vertex", label, q) {
				return
			}
			for want in rig.weights[0][v] {
				got: f32
				for k in 0 ..< 4 {
					if m.weights[i][k] > 0 && scene.skeleton.bones[m.joints[i][k]].name == name_of(rig.bones[want.bone].name) {
						got += m.weights[i][k]
					}
				}
				if !testing.expectf(t, abs(got - want.weight) < 1e-4, "%s: vertex %d bone %d weight %v, want %v", label, v, want.bone, got, want.weight) {
					return
				}
			}
			checked += 1
		}
	}
	testing.expectf(t, checked >= len(character.meshes[0].vertices), "%s: every vertex read back (%d)", label, checked)
}

// The reader's bone of each rig bone sits where the rig put it.
@(private = "file")
expect_bones :: proc(t: ^testing.T, skeleton: model.Skeleton, rig: ^domain.Rig_Generated, scale: f32, name_of: proc(name: string) -> string, label: string) {
	worlds := make([]model.Transform, len(skeleton.bones))
	model.rest_world(skeleton, worlds)
	for b in rig.bones {
		index := model.find_bone(skeleton, name_of(b.name))
		if !testing.expectf(t, index >= 0, "%s: bone %s read back", label, b.name) {
			continue
		}
		p := worlds[index].translation * scale
		testing.expectf(t, domain.rig_distance(p, b.position) < 1e-3, "%s: %s at %v, want %v", label, b.name, p, b.position)
		q := worlds[index].rotation
		testing.expectf(t, abs(domain.rig_q_dot(q, b.rotation)) > 0.99999, "%s: %s rotation %v, want %v", label, b.name, q, b.rotation)
	}
}

@(private = "file")
same_name :: proc(name: string) -> string {
	return name
}

@(private = "file")
vmdl_name :: proc(name: string) -> string {
	return domain.rig_vmdl_bone_name(name, context.temp_allocator)
}

@(test)
rig_match_height_scales_bind_and_mesh_without_resizing_the_wizard :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, rig := tube()
	_, _, missing := domain.rig_match_height(character, rig)
	testing.expect(t, missing != "")
	reference := domain.Rig_Reference_Armature{model_scale = 1}
	rig.profile.reference = &reference
	for height in ([]f32{80, 192}) {
		reference.height_cm = height
		for optimize in ([]bool{false, true}) {
			c, r := character^, rig^
			if optimize {
				c, r = domain.rig_meshopt(character, rig)
			}
			out, skin, err := domain.rig_match_height(&c, &r, optimize)
			testing.expect_value(t, err, "")
			testing.expect_value(t, domain.rig_character_height(&out), height)
			testing.expect_value(t, domain.rig_character_minimum(&out).y, f32(0))
			testing.expect_value(t, skin.bones[2].position, [3]f32{0, 130, 2} * (height / 160))
			testing.expect_value(t, domain.rig_character_height(character), f32(160))
			testing.expect_value(t, rig.bones[2].position, [3]f32{0, 130, 2})
			data, write_error := domain.rig_export_fbx(&out, &skin, out.materials)
			testing.expect_value(t, write_error, "")
			scene, read_error := fbx.read(data)
			testing.expect_value(t, read_error, "")
			expect_bones(t, scene.skeleton, rig, 160 / height, same_name, "profile height FBX")
			expect_weights(t, scene, character, rig, 160 / height, same_name, "profile height FBX")
		}
	}
	for &v in character.meshes[0].vertices {
		v.y = 1
	}
	_, _, flat := domain.rig_match_height(character, rig)
	testing.expect(t, flat != "")
}

@(test)
rigged_morphs_follow_seams_height_and_vertex_reordering :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, rig := tube()
	m := &character.meshes[0]
	tip := len(m.vertices) - 1
	for &uv, i in m.uv_sets[0].values {
		uv.x = f32(i) / 1024
	}
	shift, turn := [3]f32{.254, -.508, 1.27}, [3]f32{0, .125, 0}
	positions := make([][3]f32, len(m.vertices))
	normals := make([][3]f32, len(m.vertices))
	positions[tip], normals[tip] = shift, turn
	m.morphs = {
		{name = "face.mouth", deltas = positions, normal_deltas = normals},
		{name = "face_mouth", deltas = make([][3]f32, len(m.vertices))},
	}
	character.expressions = {{name = "happy", binds = {{0, 0, .75}}}}
	reference := domain.Rig_Reference_Armature{
		height_cm = 80, model_scale = 1,
		model_doc = `{ rootNode = { _class = "RootNode" children = [
			{ _class = "AnimationList" children = [ { _class = "AnimFile" name = "idle" } ] },
			{ _class = "GameDataList" children = [] }
		] } }`,
	}
	rig.profile.reference = &reference
	for optimize in ([]bool{false, true}) {
		c, r := character^, rig^
		if optimize {
			c, r = domain.rig_meshopt(character, rig)
		}
		scaled, skin, problem := domain.rig_match_height(&c, &r, optimize)
		if !testing.expect_value(t, problem, "") {
			return
		}
		reference.bones = skin.bones
		data, doc, err := domain.rig_export_vmdl("tube.dmx", &scaled, &skin, nil)
		if !testing.expect_value(t, err, "") {
			return
		}
		scene, read_error := dmx.read(data)
		if !testing.expect_value(t, read_error, "") || !testing.expect_value(t, len(scene.meshes), 1) {
			return
		}
		mesh := scene.meshes[0]
		if !testing.expect_value(t, len(mesh.morphs), 2) {
			return
		}
		morph := mesh.morphs[0]
		testing.expect_value(t, morph.name, "face_mouth_2")
		testing.expect_value(t, mesh.morphs[1].name, "face_mouth")
		testing.expect_value(t, m.morphs[0].name, "face.mouth")
		if !testing.expect_value(t, len(morph.normal_deltas), len(mesh.positions)) {
			return
		}
		moved := 0
		for p, i in mesh.positions {
			if domain.rig_distance(p, m.vertices[tip] * .5 / 2.54) < .0001 {
				moved += 1
				testing.expect(t, domain.rig_distance(morph.deltas[i], shift * .5 / 2.54) < .00001)
				testing.expect_value(t, morph.normal_deltas[i], turn)
			} else {
				testing.expect_value(t, morph.deltas[i], [3]f32{})
			}
		}
		testing.expect(t, moved > 1, "the UV seam must move on both sides")
		testing.expect_value(t, positions[tip], shift)
		root, parse_error := kv3.parse(doc)
		testing.expect_value(t, parse_error, "")
		idle, expression := false, false
		for list in kv3.get_array(kv3.get(root, "rootNode"), "children") {
			if kv3.get_string(list, "_class") != "AnimationList" {
				continue
			}
			for node in kv3.get_array(list, "children") {
				idle ||= kv3.get_string(node, "name") == "idle"
				if kv3.get_string(node, "name") == "happy" {
					weights := kv3.get_array(node, "morph_weights")
					expression = len(weights) == 1 && kv3.get_string(weights[0], "morph") == morph.name && kv3.get_number(weights[0], "weight", 0) == .75
				}
			}
		}
		testing.expect(t, idle && expression, "the reference clip and weighted facial pose must coexist")
	}
	m.morphs[0].deltas = positions[:tip]
	testing.expect(t, domain.rig_character_validate(character) != "", "a missing control point must not reach the exporters")
}

@(test)
meshopt_preserves_seams_translucent_order_and_skin :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, rig := tube()
	character.materials[1].translucent = true
	m := character.meshes[0]
	// Identify corners even when two faces share the same point at a seam.
	for &uv, i in m.uv_sets[0].values {
		uv.x = f32(i) / 1024
	}
	original := slice.clone(m.triangles)
	optimized, skin := domain.rig_meshopt(character, rig)
	mesh := optimized.meshes[0]
	testing.expect(t, slice.equal(original, m.triangles), "export mutated the live character")
	seen := make([]bool, len(original))
	reordered := false
	for index, i in mesh.triangles {
		from := int(mesh.uv_sets[0].values[i].x * 1024)
		testing.expect(t, !seen[from] && from % 3 == i % 3, "lost a corner or changed winding")
		seen[from] = true
		testing.expect_value(t, mesh.vertices[index], m.vertices[original[from]])
		testing.expect_value(t, mesh.corner_colors[i], m.corner_colors[from])
		testing.expect_value(t, mesh.corner_normals[i], m.corner_normals[from])
		testing.expect_value(t, mesh.triangle_materials[i / 3], m.triangle_materials[from / 3])
		if mesh.triangle_materials[i / 3] == 1 {
			testing.expect(t, from == i, "translucent draw order changed")
		}
		reordered ||= from != i
	}
	testing.expect(t, reordered && len(mesh.triangles) == len(original))
	fbx_data, fbx_error := domain.rig_export_fbx(&optimized, &skin, optimized.materials)
	testing.expect_value(t, fbx_error, "")
	fbx_scene, read_error := fbx.read(fbx_data)
	testing.expect_value(t, read_error, "")
	expect_weights(t, fbx_scene, character, rig, 1, same_name, "meshopt FBX")
	data, _, err := domain.rig_export_vmdl("tube.dmx", &optimized, &skin, nil)
	testing.expect_value(t, err, "")
	scene, dmx_error := dmx.read(data)
	testing.expect_value(t, dmx_error, "")
	expect_bones(t, scene.skeleton, rig, 2.54, vmdl_name, "meshopt DMX")
	expect_weights(t, scene, character, rig, 2.54, vmdl_name, "meshopt DMX")
	glb, _, glb_error := domain.rig_export_gltf(&optimized, &skin, "", optimized.materials, true, {})
	testing.expect_value(t, glb_error, "")
	glb_scene, scene_error := gltf.read(glb, {})
	testing.expect_value(t, scene_error, "")
	expect_weights(t, glb_scene, character, rig, 100, same_name, "meshopt GLB")
}

@(test)
meshopt_handles_islands_repeated_indices_and_unused_points :: proc(t: ^testing.T) {
	mesh := domain.Rig_Mesh_Part{
		vertices = {{0,0,0}, {1,0,0}, {2,0,0}, {3,0,0}, {4,0,0}, {5,0,0}, {6,0,0}},
		triangles = {5,4,5, 3,1,2, 4,5,6},
	}
	c := domain.Rig_Character{meshes = {mesh}}
	r := domain.Rig_Generated{weights = {make([][]domain.Rig_Influence, 7, context.temp_allocator)}}
	result, _ := domain.rig_meshopt(&c, &r)
	got := result.meshes[0]
	testing.expect(t, slice.equal(got.triangles, []i32{0,1,0, 1,0,2, 3,4,5}))
	testing.expect_value(t, got.vertices[6], mesh.vertices[0])
	testing.expect_value(t, len(got.uv_sets), 0)
}

@(test)
rig_strip_preserves_the_mesh_without_the_source_skeleton :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	character, rig := tube()
	data, error := domain.rig_export_fbx(character, rig, character.materials)
	testing.expect_value(t, error, "")
	glb, _, glb_error := domain.rig_export_gltf(character, rig, "", character.materials, true, {})
	testing.expect_value(t, glb_error, "")
	for file in ([?]string{"tube.fbx", "tube.glb"}) {
		path := join(folder, file)
		put_file(t, path, file == "tube.fbx" ? string(data) : string(glb))
		plain, plain_error := usecases.rig_open_character(s, path, strip_rig = true)
		if !testing.expect_value(t, plain_error, "") {
			continue
		}
		defer usecases.rig_close_character(plain)
		original, original_error := usecases.rig_open_character(s, path)
		if !testing.expect_value(t, original_error, "") {
			continue
		}
		defer usecases.rig_close_character(original)
		testing.expect(t, original.has_existing_skin && len(original.existing_bones) > 0)
		testing.expect(t, !plain.has_existing_skin && len(plain.existing_bones) == 0 && len(plain.existing_skin) == 0)
		testing.expect(t, slice.equal(plain.meshes[0].vertices, original.meshes[0].vertices))
		testing.expect(t, slice.equal(plain.meshes[0].triangles, original.meshes[0].triangles))
		testing.expect_value(t, len(plain.meshes[0].uv_sets), len(original.meshes[0].uv_sets))
		for set, i in plain.meshes[0].uv_sets {
			testing.expect(t, slice.equal(set.values, original.meshes[0].uv_sets[i].values))
		}
		testing.expect_value(t, len(plain.materials), len(original.materials))
	}
}

@(test)
rig_fbx_reads_back_bones_weights_and_mesh :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, rig := tube()
	data, error := domain.rig_export_fbx(character, rig, character.materials)
	testing.expect_value(t, error, "")
	scene, read_error := fbx.read(data)
	testing.expect_value(t, read_error, "")
	expect_bones(t, scene.skeleton, rig, 1, same_name, "fbx")
	expect_weights(t, scene, character, rig, 1, same_name, "fbx")
	back, character_error := fbx.read_character(data, "tube", "")
	testing.expect_value(t, character_error, "")
	testing.expect_value(t, len(back.meshes), 1)
	testing.expect_value(t, len(back.meshes[0].triangles), len(character.meshes[0].triangles))
	testing.expect_value(t, len(back.materials), 2)
	testing.expect(t, slice.equal(back.meshes[0].uv_sets[0].values, character.meshes[0].uv_sets[0].values))
	if testing.expect(t, len(back.existing_skin) == 1 && len(back.existing_skin[0]) == len(rig.weights[0])) {
		for row, v in back.existing_skin[0] {
			for w in rig.weights[0][v] {
				share: f32
				for b, k in row.joints {
					if back.existing_bones[b].name == rig.bones[w.bone].name {
						share += row.weights[k]
					}
				}
				testing.expect(t, abs(share - w.weight) < .0001, "Reimport lost the source joint's control-point weight")
			}
		}
	}
}

// Z up is the same character once a program has read the file's axes.
@(test)
rig_z_up_files_read_back_as_the_same_character :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, rig := tube()
	first := character.meshes[0].vertices[0]
	turned, turned_rig := domain.rig_z_up(character, rig)
	testing.expect_value(t, turned.meshes[0].vertices[0], [3]f32{first.x, -first.z, first.y})
	testing.expect_value(t, character.meshes[0].vertices[0], first)
	data, error := domain.rig_export_fbx(&turned, &turned_rig, character.materials, z_up = true)
	testing.expect_value(t, error, "")
	plain_data, _ := domain.rig_export_fbx(character, rig, character.materials)
	back, back_error := fbx.read_character(data, "tube", "")
	plain, plain_error := fbx.read_character(plain_data, "tube", "")
	testing.expect_value(t, back_error, "")
	testing.expect_value(t, plain_error, "")
	testing.expect_value(t, back.source_up_axis, 2)
	testing.expect_value(t, plain.source_up_axis, 1)
	if testing.expect_value(t, len(back.existing_bones), len(plain.existing_bones)) {
		for b, i in back.existing_bones {
			testing.expect_value(t, b.name, plain.existing_bones[i].name)
			testing.expectf(t, domain.rig_distance(b.position, plain.existing_bones[i].position) < 1e-3, "%s at %v, want %v", b.name, b.position, plain.existing_bones[i].position)
		}
	}
	if testing.expect_value(t, len(back.meshes[0].vertices), len(plain.meshes[0].vertices)) {
		for p, i in back.meshes[0].vertices {
			testing.expect(t, domain.rig_distance(p, plain.meshes[0].vertices[i]) < 1e-3)
		}
		for n, i in back.meshes[0].corner_normals {
			testing.expect(t, domain.rig_distance(n, plain.meshes[0].corner_normals[i]) < 1e-3)
		}
	}
	text, _, obj_error := domain.rig_export_obj(&turned, "tube.mtl", character.materials, z_up = true)
	testing.expect_value(t, obj_error, "")
	testing.expect(t, strings.contains(text, "# Z-up"))
}

@(test)
rig_gltf_and_glb_read_back_bones_weights_and_mesh :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, rig := tube()
	document, buffer, error := domain.rig_export_gltf(character, rig, "tube.bin", character.materials, false, {})
	testing.expect_value(t, error, "")
	loader := gltf.Loader {
		procedure = proc(data: rawptr, uri: string) -> ([]byte, bool) {
			return (^[]byte)(data)^, uri == "tube.bin"
		},
		data = &buffer,
	}
	scene, read_error := gltf.read(document, loader)
	testing.expect_value(t, read_error, "")
	expect_bones(t, scene.skeleton, rig, 100, same_name, "gltf")
	expect_weights(t, scene, character, rig, 100, same_name, "gltf")
	testing.expect_value(t, len(scene.materials), 2)

	glb, _, glb_error := domain.rig_export_gltf(character, rig, "", character.materials, true, {})
	testing.expect_value(t, glb_error, "")
	glb_scene, glb_read_error := gltf.read(glb, {})
	testing.expect_value(t, glb_read_error, "")
	expect_bones(t, glb_scene.skeleton, rig, 100, same_name, "glb")
	expect_weights(t, glb_scene, character, rig, 100, same_name, "glb")
}

@(test)
rig_shader_uvs_keep_unreferenced_seams_and_channel_order :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, rig := tube()
	m := &character.meshes[0]
	// No material references the damage map. The shared point at corners
	// 2 and 3 differs only on that map; 1 and 4 only on the third.
	base := m.uv_sets[0].values
	damage, detail := slice.clone(base), slice.clone(base)
	damage[3] = {1.75, -.125}
	detail[4] = {-.5, .625}
	m.uv_sets = {{"Base", base}, {"Damage", damage}, {"Detail", detail}}
	c, skin := domain.rig_meshopt(character, rig)
	sets := c.meshes[0].uv_sets
	if !testing.expect_value(t, len(sets), 3) {
		return
	}
	damage_count, detail_count := 0, 0
	for uv, i in sets[1].values {
		if uv == damage[3] {
			damage_count += 1
			testing.expect_value(t, c.meshes[0].vertices[c.meshes[0].triangles[i]], m.vertices[m.triangles[3]])
		}
		if sets[2].values[i] == detail[4] {
			detail_count += 1
			testing.expect_value(t, c.meshes[0].vertices[c.meshes[0].triangles[i]], m.vertices[m.triangles[4]])
		}
	}
	testing.expect_value(t, damage_count, 1)
	testing.expect_value(t, detail_count, 1)
	check :: proc(t: ^testing.T, sets: []model.UV_Set, parts: []model.Corner_Mesh, named: bool) {
		at := 0
		for part in parts {
			if !testing.expect_value(t, len(part.uv_sets), len(sets)) {
				return
			}
			for got, channel in part.uv_sets {
				if named {
					testing.expect_value(t, got.name, sets[channel].name)
				}
				for uv, i in got.values {
					want := sets[channel].values[at + i]
					testing.expect(t, abs(uv.x - want.x) < .00001 && abs(uv.y - want.y) < .00001)
				}
			}
			at += len(part.triangles)
		}
		testing.expect_value(t, at, len(sets[0].values))
	}
	data, err := domain.rig_export_fbx(&c, &skin, c.materials)
	testing.expect_value(t, err, "")
	fb, problem := fbx.read_character(data, "tube", "", strip_rig = true)
	testing.expect_value(t, problem, "")
	check(t, sets, fb.meshes, true)
	for binary in ([2]bool{false, true}) {
		doc, buf, issue := domain.rig_export_gltf(&c, &skin, "tube.bin", c.materials, binary, {})
		testing.expect_value(t, issue, "")
		loader := gltf.Loader{data = &buf, procedure = proc(data: rawptr, uri: string) -> ([]byte, bool) {
			return (^[]byte)(data)^, uri == "tube.bin"
		}}
		back, read_error := gltf.read_character(doc, "tube", "", loader)
		testing.expect_value(t, read_error, "")
		check(t, sets, back.meshes, false)
	}
	text, _, export_error := domain.rig_export_vmdl("tube.dmx", &c, &skin, nil)
	testing.expect_value(t, export_error, "")
	scene, read_error := dmx.read(text)
	testing.expect_value(t, read_error, "")
	for binary in ([2]bool{false, true}) {
		if binary {
			bytes := dmx.write_model(scene.skeleton, scene.meshes, {"skin", "shirt"}, "tube", .Binary)
			scene, read_error = dmx.read(bytes)
			testing.expect_value(t, read_error, "")
		}
		if !testing.expect_value(t, len(scene.meshes), 1) {
			return
		}
		mesh := scene.meshes[0]
		if !testing.expect_value(t, len(mesh.extra_uvs), 2) {
			return
		}
		testing.expect_value(t, len(mesh.positions), len(m.vertices) + 2)
		testing.expect_value(t, len(mesh.indices), len(base))
		for v, i in mesh.indices {
			for set, j in sets {
				uv := j == 0 ? mesh.uvs[v] : mesh.extra_uvs[j - 1][v]
				want := set.values[i]
				testing.expect(t, abs(uv.x - want.x) < .00001 && abs(1 - uv.y - want.y) < .00001)
			}
		}
	}
	m.uv_sets[1].values = damage[1:]
	testing.expect(t, domain.rig_character_validate(character) != "", "a truncated damage map must not reach the exporter")
}

@(test)
rig_textureless_model_requests_a_second_shader_stream :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	put_file(t, join(folder, "example.sbproj"), `{"Title":"Test","Type":"game","Ident":"test","Org":"local"}`)
	assets := join(folder, "Assets")
	c, rig := tube()
	m := &c.meshes[0]
	m.uv_sets = {m.uv_sets[0], {"Damage", make([][2]f32, len(m.triangles))}}
	for _, i in m.triangle_materials {
		if i % 2 == 0 {
			m.triangle_materials[i] = -1
		}
	}
	_, error := usecases.rig_export(adapters.os_services(), c, rig, {directory = assets, file_name = "damage", formats = {.Vmdl}})
	if !testing.expect_value(t, error, "") {
		return
	}
	doc, issue := vmdl.read(read_text(join(assets, "damage.vmdl")), {})
	testing.expect_value(t, issue, "")
	testing.expect_value(t, len(doc.material_remaps), 3)
	for binding in doc.material_remaps {
		text := read_text(join(assets, binding.to))
		testing.expect(t, strings.contains(text, "F_SECONDARY_UV 1"), "the compiler strips the damage coordinates without a secondary stream")
		testing.expect(t, strings.contains(text, "g_bUseSecondaryUvForAmbientOcclusion 0"), "AO must not sample the damage map")
	}
}

@(test)
rig_material_maps_can_use_different_uv_sets :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c, rig := tube()
	base := c.meshes[0].uv_sets[0].values
	c.meshes[0].uv_sets = {{"Skin", base}, {"Baked", slice.clone(base)}}
	c.materials[0].color_texture = "skin.png"
	c.materials[0].occlusion_texture = "ao.png"
	c.materials[0].texture_uv[.Occlusion] = 1
	doc, buf, error := domain.rig_export_gltf(c, rig, "tube.bin", c.materials, false, {})
	testing.expect_value(t, error, "")
	loader := gltf.Loader{data = &buf, procedure = proc(data: rawptr, uri: string) -> ([]byte, bool) {
		return (^[]byte)(data)^, uri == "tube.bin"
	}}
	back, problem := gltf.read_character(doc, "tube", "tube.gltf", loader)
	if !testing.expect_value(t, problem, "") {
		return
	}
	testing.expect_value(t, back.materials[0].texture_uv[.Color], 0)
	testing.expect_value(t, back.materials[0].texture_uv[.Occlusion], 1)
	data, err := domain.rig_export_fbx(c, rig, c.materials)
	testing.expect_value(t, err, "")
	fb, issue := fbx.read_character(data, "tube", "")
	if testing.expect_value(t, issue, "") {
		testing.expect_value(t, fb.materials[0].texture_uv[.Color], 0)
		testing.expect_value(t, fb.materials[0].texture_uv[.Occlusion], 1)
	}

	// With the color explicitly on UV1, generated materials must still
	// sample that map. Keep the former UV0 available on the other slot.
	c.meshes[0].uv_sets[1].values[0] = {.75, .125}
	c.materials[0].texture_uv[.Color] = 1
	doc, buf, error = domain.rig_export_gltf(c, rig, "tube.bin", c.materials, false, {})
	testing.expect_value(t, error, "")
	back, problem = gltf.read_character(doc, "tube", "tube.gltf", loader)
	if !testing.expect_value(t, problem, "") {
		return
	}
	// glTF splits the tube by material, so each primitive has its own
	// vertex indices and skin.
	rig.weights = make(domain.Rig_Weights, len(back.meshes))
	for mesh, i in back.meshes {
		rig.weights[i] = make([][]domain.Rig_Influence, len(mesh.vertices))
		for &row in rig.weights[i] {
			row = {{0, 1}}
		}
	}
	blob, _, vmdl_error := domain.rig_export_vmdl("tube.dmx", &back, rig, nil)
	testing.expect_value(t, vmdl_error, "")
	scene, dmx_error := dmx.read(blob)
	if testing.expect_value(t, dmx_error, "") && testing.expect_value(t, len(scene.meshes[0].extra_uvs), 1) {
		mesh := scene.meshes[0]
		testing.expect_value(t, mesh.uvs[mesh.indices[0]], [2]f32{.75, .875})
		testing.expect_value(t, mesh.extra_uvs[0][mesh.indices[0]], [2]f32{0, 1})
	}
}

@(test)
rig_dmx_reads_back_in_inches :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, rig := tube()
	vmats := make(map[int]string)
	vmats[1] = "humanoid_rigger/tube_materials/material_1_shirt_cloth.vmat"
	data, doc, error := domain.rig_export_vmdl("tube.dmx", character, rig, vmats)
	testing.expect_value(t, error, "")
	scene, read_error := dmx.read(data)
	testing.expect_value(t, read_error, "")
	expect_bones(t, scene.skeleton, rig, 2.54, vmdl_name, "dmx")
	expect_weights(t, scene, character, rig, 2.54, vmdl_name, "dmx")
	testing.expect(t, strings.contains(string(data), `"color$0"`), "vertex colours are written")
	model_doc, doc_error := vmdl.read(doc, {})
	testing.expect_value(t, doc_error, "")
	if !testing.expect_value(t, len(scene.materials), 2) || !testing.expect_value(t, len(model_doc.material_remaps), 2) {
		return
	}
	testing.expect_value(t, scene.materials[0].name, "skin")
	testing.expect_value(t, scene.materials[1].name, "shirt cloth")
	testing.expect_value(t, model_doc.material_remaps[0], vmdl.Material_Remap{"skin.vmat", "materials/default/white.vmat"})
	testing.expect_value(t, model_doc.material_remaps[1], vmdl.Material_Remap{"shirt cloth.vmat", vmats[1]})
}

@(test)
rig_obj_reads_back_mesh_and_materials :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, _ := tube()
	mesh, mtl, error := domain.rig_export_obj(character, "tube.mtl", character.materials)
	testing.expect_value(t, error, "")
	Files_Data :: struct {
		mtl: string,
	}
	files_data := Files_Data{mtl}
	files := obj.Files {
		read = proc(data: rawptr, path: string) -> ([]byte, bool) {
			return transmute([]byte)(^Files_Data)(data).mtl, strings.has_suffix(path, "tube.mtl")
		},
		exists = proc(data: rawptr, path: string) -> bool {
			return strings.has_suffix(path, "tube.mtl")
		},
		data = &files_data,
	}
	back, read_error := obj.read_character(transmute([]byte)mesh, "tube", "/x/tube.obj", files)
	testing.expect_value(t, read_error, "")
	testing.expect_value(t, len(back.materials), 2)
	total := 0
	for m in back.meshes {
		total += len(m.triangles)
	}
	testing.expect_value(t, total, len(character.meshes[0].triangles))
	testing.expect(t, strings.contains(mtl, "newmtl material_1_shirt_cloth"), "materials are named by slot")
}

@(test)
rig_model_doc_writes_markup_and_parts :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, rig := tube()
	_, text, error := domain.rig_export_vmdl("humanoid_rigger\\tube.dmx", character, rig, nil)
	testing.expect_value(t, error, "")
	root, parse_error := kv3.parse(text)
	testing.expect_value(t, parse_error, "")
	children := kv3.get_array(kv3.get(root, "rootNode"), "children")
	testing.expect_value(t, len(children), 3)
	mesh := kv3.get_array(children[0], "children")[0]
	testing.expect_value(t, kv3.get_string(mesh, "filename"), "humanoid_rigger/tube.dmx")
	testing.expect_value(t, kv3.get_string(mesh, "name"), "body")
	testing.expect_value(t, kv3.get(mesh, "import_scale").(i64), 1)
	marks := kv3.get_array(children[1], "children")
	testing.expect_value(t, kv3.get_string(marks[2], "target_bone"), "ns_head")
	groups := kv3.get_array(children[2], "children")
	testing.expect_value(t, kv3.get_bool(groups[0], "use_global_default"), false)
}

@(test)
rig_source_choices_and_skin_destinations_survive_vmdl :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c, rig := tube()
	c.meshes = {c.meshes[0], c.meshes[0]}
	c.meshes[1].name, c.meshes[1].hidden = "alternate", true
	rig.weights = {rig.weights[0], rig.weights[0]}
	c.variants = {groups = {{"outfit", {0, -1, 1}}}, skins = {{0, 1}, {1, 1}}}
	vmats := make(map[int]string)
	vmats[0], vmats[1] = "models/base.vmat", "models/blue.vmat"
	_, text, issue := domain.rig_export_vmdl("outfit.dmx", c, rig, vmats)
	if !testing.expect_value(t, issue, "") {return}
	root, err := kv3.parse(text)
	if !testing.expect_value(t, err, "") {return}
	groups, skins: []kv3.Value
	for child in kv3.get_array(kv3.get(root, "rootNode"), "children") {
		switch kv3.get_string(child, "_class") {
		case "BodyGroupList": groups = kv3.get_array(child, "children")
		case "MaterialGroupList": skins = kv3.get_array(child, "children")
		}
	}
	if !testing.expect_value(t, len(groups), 1) || !testing.expect_value(t, len(skins), 2) {return}
	testing.expect_value(t, kv3.get_string(groups[0], "name"), "outfit")
	choices := kv3.get_array(groups[0], "children")
	if !testing.expect_value(t, len(choices), 3) {return}
	testing.expect_value(t, kv3.get_array(choices[0], "meshes")[0].(string), "body")
	testing.expect_value(t, len(kv3.get_array(choices[1], "meshes")), 0)
	testing.expect_value(t, kv3.get_array(choices[2], "meshes")[0].(string), "alternate")
	remaps := kv3.get_array(skins[1], "remaps")
	if !testing.expect_value(t, len(remaps), 1) {return}
	testing.expect_value(t, kv3.get_string(remaps[0], "from"), "models/base.vmat")
	testing.expect_value(t, kv3.get_string(remaps[0], "to"), "models/blue.vmat")
}

// A mesh the file hides is rigged like the rest. In a VMDL it is a body
// group whose first choice (the one a model draws until told otherwise) is
// empty; a format with no such switch is given the character without it.
@(test)
rig_hidden_meshes_become_body_groups :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, rig := tube()
	character.materials = nil
	part := character.meshes[0]
	part.triangle_materials = nil
	character.meshes = {part, part}
	character.meshes[1].name = "Jacket"
	character.meshes[1].hidden = true
	rig.weights = {rig.weights[0], rig.weights[0]}

	_, text, error := domain.rig_export_vmdl("tube.dmx", character, rig, nil)
	if !testing.expect_value(t, error, "") {
		return
	}
	root, parse_error := kv3.parse(text)
	testing.expect_value(t, parse_error, "")
	children := kv3.get_array(kv3.get(root, "rootNode"), "children")
	testing.expect_value(t, len(kv3.get_array(children[0], "children")), 2)
	groups: []kv3.Value
	for child in children {
		if kv3.get_string(child, "_class") == "BodyGroupList" {
			groups = kv3.get_array(child, "children")
		}
	}
	if !testing.expect_value(t, len(groups), 1) {
		return
	}
	testing.expect_value(t, kv3.get_string(groups[0], "name"), "Jacket")
	choices := kv3.get_array(groups[0], "children")
	if !testing.expect_value(t, len(choices), 2) {
		return
	}
	testing.expect_value(t, len(kv3.get_array(choices[0], "meshes")), 0)
	on := kv3.get_array(choices[1], "meshes")
	if testing.expect_value(t, len(on), 1) {
		testing.expect_value(t, on[0].(string), "Jacket")
	}

	testing.expect(t, domain.rig_has_hidden(character))
	shown, skin := domain.rig_without_hidden(character, rig)
	testing.expect_value(t, len(shown.meshes), 1)
	testing.expect_value(t, shown.meshes[0].name, character.meshes[0].name)
	testing.expect_value(t, len(skin.weights), 1)

	// A character that hides nothing gets no body groups.
	character.meshes[1].hidden = false
	testing.expect(t, !domain.rig_has_hidden(character))
	_, plain, plain_error := domain.rig_export_vmdl("tube.dmx", character, rig, nil)
	testing.expect_value(t, plain_error, "")
	testing.expect(t, !strings.contains(plain, "BodyGroupList"))
}

// Unassigned faces on two parts must not collapse into one global material.
// ModelDoc's filter and the DMX DAG must agree even on duplicate mesh names.
@(test)
rig_unassigned_parts_remap_independently :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	character, rig := tube()
	character.materials = nil
	part := character.meshes[0]
	part.name, part.triangle_materials = "Body.smd", nil
	character.meshes = {part, part}
	character.meshes[1].name = "Body_smd"
	rig.weights = {rig.weights[0], rig.weights[0]}
	data, doc, error := domain.rig_export_vmdl("tube.dmx", character, rig, nil)
	if !testing.expect_value(t, error, "") {
		return
	}
	scene, read_error := dmx.read(data)
	md, doc_error := vmdl.read(doc, {})
	testing.expect_value(t, read_error, "")
	testing.expect_value(t, doc_error, "")
	if !testing.expect_value(t, len(scene.meshes), 2) || !testing.expect_value(t, len(md.meshes), 2) || !testing.expect_value(t, len(md.material_remaps), 2) {
		return
	}
	for node, i in ([2]string{"Body_smd", "Body_smd_2"}) {
		testing.expect_value(t, scene.meshes[i].name, node)
		testing.expect_value(t, md.meshes[i].name, node)
		testing.expect_value(t, md.meshes[i].exceptions[0], node)
		slot := character.meshes[i].name
		testing.expect_value(t, scene.materials[scene.meshes[i].parts[0].material].name, slot)
		testing.expect_value(t, md.material_remaps[i].from, strings.concatenate({strings.to_lower(slot), ".vmat"}))
		testing.expect_value(t, md.material_remaps[i].to, "materials/default/white.vmat")
	}
}

// A level can drop entire materials and visit the rest in another order.
@(test)
lod_material_slots_follow_source_indices :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	mesh := model.Mesh {
		name = "Body",
		positions = {{0, 0, 0}, {1, 0, 0}, {0, 1, 0}, {1, 1, 0}},
		indices = {0, 1, 2, 2, 1, 3},
		parts = {{first = 0, count = 3, material = 2}, {first = 3, count = 3, material = 0}},
	}
	names, bare, remaps := domain.model_material_slots({mesh}, {{"Skin", "skin.vmat"}, {"Unused", ""}, {"Cloth.001", "blue.vmat"}})
	testing.expect_value(t, mesh.parts[0].material, 2)
	testing.expect_value(t, mesh.parts[1].material, 0)
	testing.expect_value(t, len(remaps), 2)
	level := mesh
	level.parts = {{first = 0, count = 3, material = 0}, {first = 3, count = 3, material = 2}}
	data := dmx.write_model({up_axis = .Z}, {level}, names, "lod1", .Binary, unassigned = bare)
	scene, error := dmx.read(data)
	if !testing.expect_value(t, error, "") || !testing.expect_value(t, len(scene.materials), 2) {
		return
	}
	for part, i in scene.meshes[0].parts {
		name := scene.materials[part.material].name
		testing.expect_value(t, name, i == 0 ? "Skin" : "Cloth.001")
		testing.expect_value(t, remaps[1 - i].from, strings.concatenate({strings.to_lower(name), ".vmat"}))
		testing.expect_value(t, remaps[1 - i].to, i == 0 ? "skin.vmat" : "blue.vmat")
	}
}

@(test)
rig_export_skips_missing_maps_and_keeps_the_edited_skin :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	put_file(t, join(folder, "example.sbproj"), `{"Title":"Test","Type":"game","Ident":"test","Org":"local"}`)
	assets := join(folder, "Assets")
	character, rig := tube()
	rig.bones[2].position.x = 3
	character.source_path = join(folder, "model.fbx")
	link :: `textures\Head_BaseColor.png`
	character.materials[0].color_factor = nil
	character.materials[0].color_texture = link
	character.materials[1].normal_texture = "textures/Head_BaseColor.png"
	character.materials[1].color_texture = "cloth.png"
	blue := texture.encode_png({width = 1, height = 1, pixels = {0, 0, 255, 255}})
	character.embedded_textures = {{name = "cloth.png", data = blue}}
	put_file(t, join(folder, "unrelated.png"), string(blue))
	missing: [dynamic]string
	request := domain.Rig_Export_Request{directory = assets, file_name = "rigged", formats = {.Fbx, .Vmdl}}
	_, error := usecases.rig_export(s, character, rig, request, missing_textures = &missing)
	if !testing.expect_value(t, error, "") {
		return
	}
	if testing.expect_value(t, len(missing), 1) {
		testing.expect_value(t, missing[0], link)
	}
	testing.expect(t, !os.exists(join(assets, "rigged_materials", "unrelated.png")))
	data := transmute([]byte)read_text(join(assets, "rigged.fbx"))
	scene, read_error := fbx.read(data)
	if testing.expect_value(t, read_error, "") {
		expect_bones(t, scene.skeleton, rig, 1, same_name, "edited FBX")
		expect_weights(t, scene, character, rig, 1, same_name, "edited FBX")
	}
	back, import_error := fbx.read_character(data, "rigged", "")
	if testing.expect_value(t, import_error, "") && testing.expect_value(t, len(back.materials), 2) {
		testing.expect_value(t, back.materials[0].color_texture, "")
		testing.expect_value(t, back.materials[1].normal_texture, "")
		testing.expect(t, read_text(join(assets, back.materials[1].color_texture)) == string(blue))
	}
	doc, doc_error := vmdl.read(read_text(join(assets, "rigged.vmdl")), {})
	if testing.expect_value(t, doc_error, "") && testing.expect_value(t, len(doc.material_remaps), 2) {
		testing.expect_value(t, doc.material_remaps[0].to, "materials/default/white.vmat")
		testing.expect(t, strings.contains(read_text(join(assets, doc.material_remaps[1].to)), "cloth.png"))
	}

	// Restore the missing image and save from the same session, without reimporting.
	put_file(t, join(folder, "textures", "Head_BaseColor.png"), string(blue))
	request.file_name = "restored"
	clear(&missing)
	_, error = usecases.rig_export(s, character, rig, request, missing_textures = &missing)
	if testing.expect_value(t, error, "") {
		testing.expect_value(t, len(missing), 0)
		testing.expect(t, strings.contains(read_text(join(assets, "restored.fbx")), "Head_BaseColor.png"))
	}
}

@(test)
rig_fbx_blender_phong_links_preserve_pbr_maps :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	source :: `
FBXHeaderExtension: {
    Creator: "Blender (stable FBX IO)"
}
Objects: {
    Model: 1, "Model::body", "Mesh" {}
    Geometry: 2, "Geometry::body", "Mesh" {
        Vertices: *9 { a: 0,0,0, 1,0,0, 1,2,3 }
        PolygonVertexIndex: *3 { a: 0,1,-3 }
    }
    Material: 3, "Material::skin", "" {}
    Texture: 4, "Texture::r", "" { RelativeFilename: "surface.png" }
    Texture: 5, "Texture::m", "" { RelativeFilename: "metal.png" }
}
Connections: {
    C: "OO", 2,1
    C: "OO", 3,1
    C: "OP", 4,3,"ShininessExponent"
    C: "OP", 5,3,"ReflectionFactor"
}
`
	for creator in ([]string{"Blender", "Other"}) {
		text, _ := strings.replace(source, "Blender", creator, 1)
		character, error := fbx.read_character(transmute([]byte)text, "example", "")
		if testing.expect_value(t, error, "") && testing.expect_value(t, len(character.materials), 1) {
			testing.expect_value(t, character.materials[0].roughness_texture, creator == "Blender" ? "surface.png" : "")
			testing.expect_value(t, character.materials[0].metalness_texture, creator == "Blender" ? "metal.png" : "")
		}
	}
}

// Both previews and the exported FBX should use the same full-size source,
// even if a Windows path points to the artist's PSD instead of the PNG.
@(test)
rig_and_retarget_recover_the_same_external_textures :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	character, rig := tube()
	character.source_path = join(folder, "models", "example.fbx")
	character.materials[0].color_texture = `C:\artist\original\Face.psd`
	character.materials[1].color_texture = `stale\cloth.png`
	face := texture.encode_png({width = 1, height = 1, pixels = {255, 0, 0, 255}})
	cloth := texture.encode_png({width = 1, height = 1, pixels = {0, 0, 255, 255}})
	put_file(t, join(folder, "models", "materials", "FACE.png"), string(face))
	put_file(t, join(folder, "models", "materials", "FACE.jpg"), string(cloth))
	put_file(t, join(folder, "example.fbm", "Cloth.png"), string(cloth))
	put_file(t, join(folder, "example.fbm", "old", "Cloth.png"), string(face))
	put_file(t, join(folder, "models", "cloth.jpg"), string(face))
	data, error := domain.rig_export_fbx(character, rig, character.materials)
	if !testing.expect_value(t, error, "") {
		return
	}
	put_file(t, character.source_path, string(data))
	source, open_error := usecases.retarget_open(s, character.source_path)
	if !testing.expect_value(t, open_error, "") || !testing.expect_value(t, len(source.materials), 2) {
		return
	}
	preview := usecases.rig_preview_images(s, character)
	_, error = usecases.rig_export(s, character, rig, {directory = folder, file_name = "saved", formats = {.Fbx}})
	if !testing.expect_value(t, error, "") {
		return
	}
	back, import_error := fbx.read_character(transmute([]byte)read_text(join(folder, "saved.fbx")), "saved", "")
	if !testing.expect_value(t, import_error, "") || !testing.expect_value(t, len(back.materials), 2) {
		return
	}
	for png, i in ([2][]byte{face, cloth}) {
		texture_index := source.materials[i].texture
		if testing.expect(t, texture_index >= 0 && texture_index < len(source.images)) {
			testing.expect(t, len(preview[i].pixels) > 0 && slice.equal(preview[i].pixels, source.images[texture_index].pixels))
		}
		path := back.materials[i].color_texture
		testing.expect(t, strings.has_suffix(path, ".png") && read_text(join(folder, path)) == string(png))
	}
}

@(test)
rig_export_does_not_guess_between_ambiguous_maps :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	character, rig := tube()
	character.source_path = join(folder, "model.fbx")
	character.materials[0].color_texture = "missing/skin.png"
	for part in ([]string{"one", "two"}) {
		put_file(t, join(folder, "textures", part, "skin.png"), "ambiguous")
	}
	_, error := usecases.rig_export(adapters.os_services(), character, rig, {directory = folder, file_name = "rigged", formats = {.Fbx}}, allow_deformation_errors = true)
	testing.expect(t, strings.contains(error, "More than one texture matches"))
	testing.expect(t, !os.exists(join(folder, "rigged.fbx")))
}

// A packed colour map on an ordinary FBX slot has no material-name hint.
// Test real exported pixels, including an opaque use of the same image.
@(test)
rig_packed_transparency_roundtrips_without_slot_hints :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	put_file(t, join(root, "example.sbproj"), `{"Title":"Test","Type":"game","Ident":"test","Org":"local"}`)
	assets := join(root, "Assets")
	c, rig := tube()
	s := adapters.os_services()
	png := texture.encode_png({width = 3, height = 1, pixels = {0, 0, 0, 0, 0, 80, 40, 255, 200, 255, 255, 255}})
	c.embedded_textures = {{name = "surface.png", data = png}}
	for &m in c.materials {m.color_texture = "surface.png"}
	c.materials[1].authored_pbr = true
	_, err := usecases.rig_export(s, c, rig, {directory = assets, file_name = "cards", formats = {.Vmdl}})
	if !testing.expect_value(t, err, "") {return}
	scene, re := usecases.retarget_open(s, join(assets, "cards.vmdl"))
	if !testing.expect_value(t, re, "") || !testing.expect_value(t, len(scene.materials), 2) {return}
	testing.expect_value(t, scene.materials[0].alpha, model.Alpha_Mode.Mask)
	testing.expect_value(t, scene.materials[1].alpha, model.Alpha_Mode.Opaque)
	if !testing.expect(t, scene.materials[0].texture >= 0 && scene.material_reports[0].alpha.file != "") {return}
	image := scene.images[scene.materials[0].texture]
	if !testing.expect_value(t, image.width, 4) {return}
	testing.expect_value(t, image.pixels[3], u8(0))
	testing.expect_value(t, image.pixels[15], u8(255))

	c.materials[0].alpha_test = true
	fbx_data, fe := domain.rig_export_fbx(c, rig, c.materials)
	if !testing.expect_value(t, fe, "") {return}
	back, be := fbx.read_character(fbx_data, "cards", join(root, "cards.fbx"))
	if !testing.expect_value(t, be, "") {return}
	testing.expect_value(t, back.materials[0].opacity_texture, "surface.png")
	testing.expect_value(t, back.materials[1].opacity_texture, "")
}

@(test)
rig_opacity_map_and_scalar_survive_export :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	put_file(t, join(root, "example.sbproj"), `{"Title":"Test","Type":"game","Ident":"test","Org":"local"}`)
	assets := join(root, "Assets")
	c, rig := tube()
	s := adapters.os_services()
	c.embedded_textures = {
		{name = "plain.png", data = texture.encode_png({width = 1, height = 1, pixels = {255, 255, 255, 255}})},
		{name = "coverage.png", data = texture.encode_png({width = 1, height = 1, pixels = {96, 96, 96, 255}})},
	}
	for &m in c.materials {
		m.authored_pbr, m.translucent, m.opacity_factor = true, true, .4
		m.color_texture = "plain.png"
	}
	c.materials[0].opacity_texture = "coverage.png"
	preview := usecases.rig_preview_images(s, c)
	if testing.expect_value(t, len(preview[0].pixels), 4) {testing.expect_value(t, preview[0].pixels[3], u8(96))}
	_, err := usecases.rig_export(s, c, rig, {directory = assets, file_name = "glass", formats = {.Vmdl, .Glb}})
	if !testing.expect_value(t, err, "") {return}
	_, re := usecases.retarget_export(s, join(assets, "glass.glb"), join(assets, "converted.vmdl"), {})
	if !testing.expect_value(t, re, "") {return}
	for name in ([2]string{"glass.vmdl", "converted.vmdl"}) {
		scene, e := usecases.retarget_open(s, join(assets, name))
		if !testing.expect_value(t, e, "") || !testing.expect_value(t, len(scene.materials), 2) {continue}
		for m in scene.materials {
			testing.expect_value(t, m.alpha, model.Alpha_Mode.Blend)
			testing.expect_value(t, m.base_color.a, f32(.4))
		}
		if testing.expect(t, scene.materials[0].texture >= 0) {
			testing.expect_value(t, scene.images[scene.materials[0].texture].pixels[3], u8(96))
		}
	}
}

// A material that is only a colour keeps it, in the gamma encoding s&box
// reads: without a file of its own it was white in the game.
@(test)
flat_colours_survive_rig_and_retarget_export :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	put_file(t, join(folder, "example.sbproj"), `{"Title":"Test","Type":"game","Ident":"test","Org":"local"}`)
	assets := join(folder, "Assets")
	character, rig := tube()
	green := [3]f32{.0375, .214, .0065}
	character.materials[0].color_factor = green
	character.materials[1].color_factor = [3]f32{.8, .8, .8}
	_, rig_error := usecases.rig_export(s, character, rig, {directory = assets, file_name = "rigged", formats = {.Vmdl, .Glb}})
	if !testing.expect_value(t, rig_error, "") {
		return
	}
	_, export_error := usecases.retarget_export(s, join(assets, "rigged.glb"), join(assets, "converted.vmdl"), {})
	if !testing.expect_value(t, export_error, "") {
		return
	}
	for file in ([2]string{"rigged.vmdl", "converted.vmdl"}) {
		doc, doc_error := vmdl.read(read_text(join(assets, file)), {})
		testing.expect_value(t, doc_error, "")
		if !testing.expect_value(t, len(doc.material_remaps), 2) {
			continue
		}
		written := read_text(join(assets, doc.material_remaps[0].to))
		testing.expectf(t, strings.contains(written, "TextureColor \"[0.2135") && strings.contains(written, " 0.4999"), "%s: %s", file, written)
		testing.expect_value(t, doc.material_remaps[1].to, "materials/default/white.vmat")
		back, back_error := usecases.retarget_open(s, join(assets, file))
		testing.expect_value(t, back_error, "")
		if testing.expect_value(t, len(back.materials), 2) {
			testing.expect(t, linalg.length(back.materials[0].base_color.rgb - green) < .001)
		}
	}
}

// s&box draws a JPEG of a few pixels with red and blue changed over: no
// material written names one.
@(test)
tiny_jpegs_are_not_given_to_sbox :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	put_file(t, join(folder, "example.sbproj"), `{"Title":"Test","Type":"game","Ident":"test","Org":"local"}`)
	assets := join(folder, "Assets")
	// 2 by 2, brown.
	brown, _ := base64.decode("/9j/2wBDABALDA4MChAODQ4SERATGCgaGBYWGDEjJR0oOjM9PDkzODdASFxOQERXRTc4UG1RV19iZ2hnPk1xeXBkeFxlZ2P/2wBDARESEhgVGC8aGi9jQjhCY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2P/wAARCAACAAIDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAX/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFAEBAAAAAAAAAAAAAAAAAAAAA//EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AIAAjv/Z")
	character, rig := tube()
	character.materials[0].color_texture = "beard.jpg"
	character.embedded_textures = {{name = "beard.jpg", data = brown}}
	_, rig_error := usecases.rig_export(s, character, rig, {directory = assets, file_name = "rigged", formats = {.Vmdl, .Glb}})
	testing.expect_value(t, rig_error, "")
	_, export_error := usecases.retarget_export(s, join(assets, "rigged.glb"), join(assets, "converted.vmdl"), {})
	testing.expect_value(t, export_error, "")
	for file in ([2]string{"rigged.vmdl", "converted.vmdl"}) {
		doc, _ := vmdl.read(read_text(join(assets, file)), {})
		if !testing.expect(t, len(doc.material_remaps) > 0) {
			continue
		}
		written := read_text(join(assets, doc.material_remaps[0].to))
		testing.expectf(t, strings.contains(written, "TextureColor") && !strings.contains(written, ".jpg\"") && !strings.contains(written, "TextureColor \"["), "%s: %s", file, written)
	}
}

// An FBX with an embedded image next to a bare material. Replace only the
// bare slot in the exported VMDL, as in ModelDoc, then reload the real files.
@(test)
fbx_material_remaps_survive_rig_and_retarget_export :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	put_file(t, join(folder, "example.sbproj"), `{"Title":"Test","Type":"game","Ident":"test","Org":"local"}`)
	assets := join(folder, "Assets")
	character, rig := tube()
	character.materials[0].name = "Bare Skin"
	character.materials[0].color_factor = nil
	character.materials[1].color_texture = "cloth.png"
	blue := texture.encode_png({width = 1, height = 1, pixels = {0, 0, 255, 255}})
	character.embedded_textures = {{name = "cloth.png", data = blue}}
	data, fbx_error := domain.rig_export_fbx(character, rig, character.materials)
	if !testing.expect_value(t, fbx_error, "") {
		return
	}
	input := join(folder, "example.fbx")
	put_file(t, input, string(data))
	imported, import_error := fbx.read_character(data, "example", input)
	if !testing.expect_value(t, import_error, "") {
		return
	}
	_, rig_error := usecases.rig_export(s, &imported, rig, {directory = assets, file_name = "rigged", formats = {.Vmdl}})
	if !testing.expect_value(t, rig_error, "") {
		return
	}
	_, export_error := usecases.retarget_export(s, input, join(assets, "converted.vmdl"), {})
	if !testing.expect_value(t, export_error, "") {
		return
	}
	put_file(t, join(assets, "custom.vmat"), vmdl.write_material({color = "custom.png", tint = 1}))
	put_file(t, join(assets, "custom.png"), string(texture.encode_png({width = 1, height = 1, pixels = {255, 0, 0, 255}})))
	for file in ([2]string{"rigged.vmdl", "converted.vmdl"}) {
		path := join(assets, file)
		text := read_text(path)
		doc, doc_error := vmdl.read(text, {})
		testing.expect_value(t, doc_error, "")
		if !testing.expect_value(t, len(doc.material_remaps), 2) {
			continue
		}
		testing.expect_value(t, doc.material_remaps[0], vmdl.Material_Remap{"bare skin.vmat", "materials/default/white.vmat"})
		testing.expect_value(t, doc.material_remaps[1].from, "shirt cloth.vmat")
		before, before_error := usecases.retarget_open(s, path)
		testing.expect_value(t, before_error, "")
		if !testing.expect_value(t, len(before.materials), 2) {
			continue
		}
		testing.expect_value(t, before.materials[0].texture, -1)
		testing.expect_value(t, before.materials[0].base_color, [4]f32{1, 1, 1, 1})
		edited, _ := strings.replace(text, "materials/default/white.vmat", "custom.vmat", 1)
		put_file(t, path, edited)
		back, back_error := usecases.retarget_open(s, path)
		testing.expect_value(t, back_error, "")
		if !testing.expect_value(t, len(back.meshes), 1) || !testing.expect_value(t, len(back.meshes[0].parts), 2) {
			continue
		}
		testing.expect_value(t, back.meshes[0].name, "body")
		for part, i in back.meshes[0].parts {
			index := back.materials[part.material].texture
			if !testing.expectf(t, index >= 0 && index < len(back.images), "%s: missing texture for part %d", file, i) {
				continue
			}
			pixels := back.images[index].pixels
			if testing.expect(t, len(pixels) >= 4) {
				testing.expect_value(t, pixels[0], i == 0 ? u8(255) : u8(0))
				testing.expect_value(t, pixels[2], i == 1 ? u8(255) : u8(0))
			}
		}
	}
}

// The reference's rig categories replace the generated ones; a fitted rig
// keeps no stock clips and has CopyPinky disabled; prefabs become folders.
@(test)
rig_reference_settings_apply_to_the_model_doc :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	source := `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->
{ rootNode = { _class = "RootNode" anim_graph_name = "x.vanmgrph" children = [
	{ _class = "RenderMeshList" children = [] },
	{ _class = "AnimationList" children = [ { _class = "AnimFile" name = "idle" } ] },
	{ _class = "AnimConstraintList" children = [ { _class = "Prefab" target_file = "p.vmdl_prefab" disabled = true }, { _class = "AnimConstraintOrient" name = "CopyPinky" } ] },
	{ _class = "BoneMarkupList" children = [ { _class = "BoneMarkup" target_bone = "root" } ] },
	{ _class = "ModelModifierList" children = [ { _class = "ModelModifier_ScaleAndMirror" scale = 0.3937 } ] }
] } }`
	prefab := `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->
{ rootNode = { _class = "RootNode" children = [ { _class = "AnimConstraintList" note = "from prefab" children = [ { _class = "AnimConstraintAim" name = "Aim" } ] } ] } }`
	settings, read_error := domain.rig_reference_model_doc_read(source, proc(data: rawptr, path: string) -> (string, bool) {
			return (^string)(data)^, path == "p.vmdl_prefab"
		}, &prefab)
	testing.expect_value(t, read_error, "")
	testing.expect(t, !strings.contains(settings, "RenderMeshList"), "render meshes are not copied")
	testing.expect(t, strings.contains(settings, `_class = "Folder"`), "a prefab becomes a folder")
	testing.expect(t, strings.contains(settings, `note = "from prefab"`), "the prefab category's keys are kept")
	scale, scale_error := domain.rig_reference_model_doc_scale(settings)
	testing.expect_value(t, scale_error, "")
	testing.expect(t, abs(scale - 0.3937) < 1e-6, "the scale modifier is read")

	character, rig := tube()
	rig.profile.reference = new(domain.Rig_Reference_Armature)
	rig.profile.reference^ = {model_doc = settings, model_scale = scale, bones = rig.bones}
	_, stock, error := domain.rig_export_vmdl("t.dmx", character, rig, nil)
	testing.expect_value(t, error, "")
	testing.expect(t, strings.contains(stock, `anim_graph_name = "x.vanmgrph"`), "the stock bind keeps the graph")
	testing.expect(t, strings.contains(stock, `name = "idle"`), "the stock bind keeps the clips")
	testing.expect(t, strings.contains(stock, `target_bone = "ns_head"`), "generated markup joins the reference's")
	testing.expect(t, strings.contains(stock, "import_scale = 2.540005"), "the import compensates the reference scale")
	root, parse_error := kv3.parse(stock)
	testing.expect_value(t, parse_error, "")
	_ = root
}

@(test)
rig_export_plan_names_every_file :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	assets := "/p/Assets"
	plan, error := domain.rig_export_plan({"hero.fbx", "humanoid_rigger", {.Fbx, .Vmdl, .Gltf, .Obj}}, assets, true)
	testing.expect_value(t, error, "")
	testing.expect_value(t, plan.file_name, "hero")
	testing.expect_value(t, len(plan.files), 7)
	testing.expect_value(t, slashed(plan.material_directory), "/p/Assets/humanoid_rigger/hero_materials")
	_, outside := domain.rig_export_plan({"hero", "/elsewhere", {.Vmdl}}, assets, false)
	testing.expect(t, outside != "", "Vmdl outside Assets is refused")
	_, reserved := domain.rig_export_plan({"con", "/elsewhere", {.Fbx}}, "", false)
	testing.expect_value(t, reserved, "That filename is reserved by Windows.")
	_, none := domain.rig_export_plan({"hero", "/elsewhere", {}}, "", false)
	testing.expect_value(t, none, "Select at least one export format.")
}
