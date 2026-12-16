package tests

// Smart Port end to end on the stock models: the Citizen's setup and clips
// ported onto a copy of the s&box Human (the Citizen's skeleton in other
// proportions, its source in centimetres), onto toolgun's export of the
// Mixamo Soldier (another skeleton, in metres), and added to the Human beside
// its own graph. Checked is what a wrong rig, wrong units or a dropped list
// breaks: the lists each mode keeps, the bones the model names, and where the
// ported walk puts the pelvis and feet. The ports skip without the s&box
// install, the Soldier without the fixtures.

import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/formats/kv3"
import "../src/formats/model"
import "../src/formats/resource"
import "../src/formats/vmdl"
import "../src/usecases"

@(private = "file")
SOLDIER_GLB :: "/tmp/toolgun-fixtures/threejs/gltf/Soldier.glb"

// The lists Smart Port takes from the target (the Skeleton too, which gains
// the source's helper bones).
@(private = "file")
TARGET_LISTS := [?]string {
	"RenderMeshList",
	"MaterialGroupList",
	"BodyGroupList",
	"LODGroupList",
	"PhysicsShapeList",
	"PhysicsJointList",
	"HitboxSetList",
	"MorphControlList",
	"MorphRuleList",
	"MorphGroupList",
	"ModelModifierList",
}

@(private = "file")
parse :: proc(t: ^testing.T, text: string) -> kv3.Document {
	doc, error := kv3.parse_document(text)
	testing.expect_value(t, error, "")
	return doc
}

@(private = "file")
modifiers_doc :: proc(t: ^testing.T, modifiers: string) -> kv3.Document {
	return parse(t, strings.concatenate({`{ rootNode = { _class = "RootNode" children = [ { _class = "ModelModifierList" children = [ `, modifiers, ` ] } ] } }`}, context.temp_allocator))
}

@(test)
smartport_takes_the_targets_scale_and_refuses_mirrors :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	scale, error := domain.smartport_source_scale(modifiers_doc(t, `{ _class = "ModelModifier_ScaleAndMirror" scale = 0.3937 mirror_x = false }`))
	testing.expect_value(t, error, "")
	testing.expect(t, abs(scale - 0.3937) < 1e-6, "ScaleAndMirror's scale")
	_, error = domain.smartport_source_scale(modifiers_doc(t, `{ _class = "ModelModifier_ScaleAndMirror" scale = 1.0 mirror_y = true }`))
	testing.expect(t, error != "", "a mirroring target is refused")
	_, error = domain.smartport_source_scale(modifiers_doc(t, `{ _class = "ModelModifier_Translate" translation = [ 1.0, 0.0, 0.0 ] }`))
	testing.expect(t, error != "", "an unknown modifier is refused")
	scale, error = domain.smartport_source_scale(parse(t, `{ rootNode = { _class = "RootNode" children = [ ] } }`))
	testing.expect(t, error == "" && scale == 1, "no modifiers: engine units")
}

// s&box's compiler multiplies bone origins and relative_origins by the
// model's ScaleAndMirror, but not constraint translation offsets or game data.
@(test)
smartport_divides_only_what_the_compiler_scales :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	doc := parse(t, `{ children = [
		{ _class = "Bone" name = "b" origin = [ 1.0, 2.0, 4.0 ] angles = [ 10.0, 0.0, 0.0 ] },
		{ _class = "Attachment" relative_origin = [ 1.0, 0.0, 0.0 ] children = [ { _class = "AttachmentInfluence" relative_origin = [ 2.0, 0.0, 0.0 ] } ] },
		{ _class = "AnimConstraintParent" translation_offset = [ 3.0, 0.0, 0.0 ] children = [ { _class = "AnimConstraintSlave" relative_origin = [ 4.0, 0.0, 0.0 ] } ] },
		{ _class = "Foot" balloffset = [ 5.0, 0.0, 0.0 ] },
	] }`)
	domain.smartport_to_source_units(&doc.root, 0.5)
	first :: proc(n: ^kv3.Node, key: string) -> f64 {
		return kv3.number(&kv3.member(n, key).items[0])
	}
	items := kv3.member(&doc.root, "children").items[:]
	testing.expect_value(t, first(&items[0], "origin"), 2)
	testing.expect_value(t, first(&items[0], "angles"), 10)
	testing.expect_value(t, first(&items[1], "relative_origin"), 2)
	testing.expect_value(t, first(&kv3.member(&items[1], "children").items[0], "relative_origin"), 4)
	testing.expect_value(t, first(&items[2], "translation_offset"), 3)
	testing.expect_value(t, first(&kv3.member(&items[2], "children").items[0], "relative_origin"), 8)
	testing.expect_value(t, first(&items[3], "balloffset"), 5)
}

@(test)
smartport_can_release_graph_labels_after_selecting_a_bare_target :: proc(t: ^testing.T) {
	labels := context.allocator
	context.allocator = context.temp_allocator
	folder := temp_folder(t)
	defer os.remove_all(folder)
	target := join(folder, "character.vmdl")
	put_file(t, target, vmdl.MODELDOC_HEADER + "\n" + `{ rootNode = { _class = "RootNode" children = [ ] } }`)
	source_label, target_label := usecases.smartport_graph_systems(adapters.os_services(), {target = target, graph = "models/walk.ag"}, labels)
	defer delete(source_label, labels)
	defer delete(target_label, labels)
	testing.expect_value(t, source_label, "AnimGraph2 · models/walk.ag")
	testing.expect_value(t, target_label, "no graph")
}

@(test)
smartport_names_bones_as_the_compiler_does :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	testing.expect_value(t, vmdl.compiled_node_name("mixamorig:Hips"), "mixamorig_Hips")
	testing.expect_value(t, vmdl.compiled_node_name("Head-Top#1(x)"), "Head_Top_1_x_")
	testing.expect_value(t, vmdl.compiled_node_name("Left/Arm|Ä"), "Left_Arm___")
	testing.expect_value(t, vmdl.compiled_node_name("spine_0"), "spine_0")
}

// Where a ported clip puts a model's bones, in engine units: its pelvis's mean
// height, its feet's lowest point and how far apart they get across the floor.
@(private = "file")
Gait :: struct {
	pelvis, lowest_foot, stride: f32,
}

@(private = "file")
gait_of :: proc(t: ^testing.T, file: string, units: f32, pelvis, foot_l, foot_r: string) -> (g: Gait, ok: bool) {
	data, read_error := os.read_entire_file(file, context.allocator)
	if !testing.expectf(t, read_error == nil, "cannot read %s", file) {
		return
	}
	clip, skeleton, error := dmx.read_clip(data, 0)
	if !testing.expect_value(t, error, "") {
		return
	}
	index :: proc(s: model.Skeleton, name: string) -> int {
		for b, i in s.bones {
			if b.name == name {
				return i
			}
		}
		return -1
	}
	hips, left, right := index(skeleton, pelvis), index(skeleton, foot_l), index(skeleton, foot_r)
	if !testing.expectf(t, hips >= 0 && left >= 0 && right >= 0 && clip.frames > 0, "%s: no %s, %s or %s", file, pelvis, foot_l, foot_r) {
		return
	}
	n := len(skeleton.bones)
	world := make([]model.Transform, n)
	g.lowest_foot = max(f32)
	for f in 0 ..< clip.frames {
		for b, i in skeleton.bones {
			local := model.Transform{clip.translations[f * clip.bone_count + i], clip.rotations[f * clip.bone_count + i], {1, 1, 1}}
			world[i] = b.parent < 0 ? local : model.transform_mul(world[b.parent], local)
		}
		g.pelvis += world[hips].translation.z * units / f32(clip.frames)
		g.lowest_foot = min(g.lowest_foot, world[left].translation.z * units, world[right].translation.z * units)
		apart := world[left].translation.xy - world[right].translation.xy
		g.stride = max(g.stride, linalg.length(apart) * units)
	}
	return g, true
}

@(private = "file")
model_height :: proc(s: domain.Skeleton, name: string) -> f32 {
	world := make([]model.Transform, len(s.bones), context.temp_allocator)
	for b, i in s.bones {
		world[i] = b.parent < 0 ? b.rest : model.transform_mul(world[b.parent], b.rest)
		if b.name == name {
			return world[i].translation.z
		}
	}
	return 0
}

// A ported walk on a target whose pelvis stands rest high: the pelvis near
// that height (a walk dips it a little), the feet on the floor and apart.
@(private = "file")
expect_walk :: proc(t: ^testing.T, what: string, g: Gait, rest: f32) {
	testing.expectf(t, g.pelvis > rest * .8 && g.pelvis < rest * 1.02, "%s: the pelvis walks %.1f high, its rest height is %.1f", what, g.pelvis, rest)
	testing.expectf(t, g.lowest_foot > -2 && g.lowest_foot < 6, "%s: the feet come down to %.1f, not to the floor", what, g.lowest_foot)
	testing.expectf(t, g.stride > rest * .3, "%s: the feet are at most %.1f apart: no step", what, g.stride)
}

@(private = "file")
list_classes :: proc(doc: ^kv3.Document) -> []string {
	out := make([dynamic]string)
	for &n in domain.vmdl_nodes(doc).items {
		append(&out, kv3.text_of(&n, "_class"))
	}
	return out[:]
}

// The AnimFile source files of a ModelDoc, by asset path.
@(private = "file")
clip_files :: proc(doc: ^kv3.Document) -> map[string]string {
	out := make(map[string]string)
	objects := make([dynamic]^kv3.Node)
	domain.smartport_objects(domain.vmdl_list(doc, "AnimationList"), &objects)
	for o in objects {
		if kv3.text_of(o, "_class") == "AnimFile" {
			out[kv3.text_of(o, "name")] = kv3.text_of(o, "source_filename")
		}
	}
	return out
}

@(private = "file")
strings_in :: proc(n: ^kv3.Node) -> []string {
	out := make([dynamic]string)
	domain.smartport_strings(n, &out)
	return out[:]
}

@(private = "file")
read_doc :: proc(t: ^testing.T, file: string) -> kv3.Document {
	return parse(t, read_text(file))
}

@(test)
smartport_ports_the_citizen_onto_other_characters :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine, citizen := "", ""
	for e in usecases.every_engine(s) {
		folder := join(e.path, "addons/citizen/Assets")
		if os.exists(join(folder, "models/citizen/citizen.vmdl_c")) && os.exists(join(folder, "models/citizen_human/human.vmdl")) {
			engine, citizen = e.path, folder
			break
		}
	}
	if engine == "" {
		return
	}
	data, _ := os.read_entire_file(join(citizen, "models/citizen/citizen.vmdl_c"), context.allocator)
	m, model_error := resource.read_model(data)
	if !testing.expect_value(t, model_error, "") {
		return
	}
	recovered := resource.recover_model(&m)

	root := temp_folder(t)
	defer os.remove_all(root)
	assets := join(root, "Assets")
	human := join(assets, "models/targets/human.vmdl")
	put_file(t, human, read_text(join(citizen, "models/citizen_human/human.vmdl")))
	human_doc := read_doc(t, human)
	human_skeleton, skeleton_error := usecases.smartport_target_skeleton(s, human, engine)
	testing.expect_value(t, skeleton_error, "")
	human_pelvis := model_height(human_skeleton, "pelvis")

	port :: proc(t: ^testing.T, s: usecases.Services, target, name, engine: string, mode: usecases.Smartport_Mode) -> (result: usecases.Smartport_Result, doc: kv3.Document, ok: bool) {
		error: string
		result, error = usecases.smartport_port(s, {source = "models/citizen/citizen.vmdl", target = target, mode = mode, folder = "models/ported", name = name, engine = engine})
		if !testing.expectf(t, error == "", "%s: %s", name, error) {
			return
		}
		for f in result.files {
			testing.expectf(t, os.exists(join(filepath_assets(result.model_file, result.model_path), f)), "%s: %s was not written", name, f)
		}
		return result, read_doc(t, result.model_file), true
	}

	// Setup onto the Human: the Citizen's lists, the Human's geometry and
	// scale, every clip retargeted onto its proportions.
	if result, doc, ok := port(t, s, human, "human_setup", engine, .Setup); ok {
		testing.expect(t, result.retargeted, "the Human's proportions differ: the clips are retargeted")
		testing.expectf(t, len(result.sequences) == len(m.animations), "%d sequences for the source's %d clips", len(result.sequences), len(m.animations))
		classes := list_classes(&doc)
		for class in list_classes(&recovered.vmdl) {
			if !slice.contains(TARGET_LISTS[:], class) {
				testing.expectf(t, slice.contains(classes, class), "the source's %s is missing", class)
			}
		}
		for class in TARGET_LISTS {
			if theirs := domain.vmdl_list(&human_doc, class); theirs != nil {
				ours := domain.vmdl_list(&doc, class)
				testing.expectf(t, ours != nil && kv3.deep_equal(ours, theirs), "the target's %s is not the target's", class)
			}
		}
		testing.expect_value(t, kv3.text_of(domain.vmdl_root(&doc), "anim_graph_name"), result.graph_path)
		files := clip_files(&doc)
		testing.expect_value(t, len(files), len(m.animations))
		if walk, has := files["Walk_N"]; testing.expect(t, has, "Walk_N is ported") {
			if g, read := gait_of(t, join(filepath_assets(result.model_file, result.model_path), walk), .3937, "pelvis", "ankle_L", "ankle_R"); read {
				expect_walk(t, "Human", g, human_pelvis)
			}
		}
	}

	// Added to the Human: its own clips (behind prefabs) and graph stay, the
	// Citizen's come beside them under names and folders of their own.
	if result, doc, ok := port(t, s, human, "human_add", engine, .Add); ok {
		testing.expect_value(t, result.parameter, "hr_smartport_clip")
		ours := domain.vmdl_list(&doc, "AnimationList")
		theirs := domain.vmdl_list(&human_doc, "AnimationList")
		kept := 0
		for &entry in kv3.member(theirs, "children").items {
			for &item in kv3.member(ours, "children").items {
				if kv3.deep_equal(&entry, &item) {
					kept += 1
					break
				}
			}
		}
		testing.expectf(t, kept == len(kv3.member(theirs, "children").items), "%d of the target's %d animation entries kept", kept, len(kv3.member(theirs, "children").items))
		objects := make([dynamic]^kv3.Node)
		for &item in kv3.member(ours, "children").items[len(kv3.member(theirs, "children").items):] {
			domain.smartport_objects(&item, &objects)
		}
		for o in objects {
			switch kv3.text_of(o, "_class") {
			case "Folder", "AnimFile":
				// A ported folder named as one of the target's prefab folders
				// replaces it when the model compiles.
				testing.expectf(t, strings.has_prefix(kv3.text_of(o, "name"), "hr_port_"), "ported %s %s keeps the source's name", kv3.text_of(o, "_class"), kv3.text_of(o, "name"))
			}
		}
		testing.expect(t, slice.contains(strings_in(&doc.root), result.graph_path), "the model plays the extended graph")
		graph := read_doc(t, join(filepath_assets(result.model_file, result.model_path), result.graph_path))
		testing.expect(t, slice.contains(strings_in(&graph.root), "hr_smartport_clip"), "the graph has the clip selector")
		walk := ""
		for c in result.clips {
			if c.name == "hr_port_Walk_N" {
				walk = c.name
			}
		}
		testing.expect(t, walk != "", "the selector offers hr_port_Walk_N")
		if file, has := clip_files(&doc)["hr_port_Walk_N"]; testing.expect(t, has, "hr_port_Walk_N is in the model") {
			if g, read := gait_of(t, join(filepath_assets(result.model_file, result.model_path), file), .3937, "pelvis", "ankle_L", "ankle_R"); read {
				expect_walk(t, "Human, added", g, human_pelvis)
			}
		}
	}

	// No conversion first: bring a skinned file outside the project straight
	// into Setup. The finished model must not depend on a staging VMDL.
	body := join(citizen, "models/citizen_human/bodies/male/citizen_human_body_male.fbx")
	if os.exists(body) {
		request := usecases.Smartport_Request {
			source = "models/citizen/citizen.vmdl", target = body, engine = engine,
			folder = join(assets, "models/characters"), name = "walker",
		}
		result, err := usecases.smartport_port(s, request)
		if testing.expect_value(t, err, "") {
			testing.expect_value(t, result.model_file, join(assets, "models/characters/walker.vmdl"))
			testing.expect(t, os.exists(join(assets, result.graph_path)), "no graph for the imported character")
			testing.expect(t, !os.exists(join(assets, "models/characters/walker_smart_port/character.vmdl")), "left a second, unanimated VMDL")
			back, problem := usecases.retarget_open(s, result.model_file, context.allocator, engine, images = false)
			if testing.expect_value(t, problem, "") {
				testing.expect(t, len(back.meshes) > 0, "the output lost its character mesh")
				testing.expect_value(t, len(back.clips), len(m.animations))
				found := false
				for clip, i in back.clips {
					if clip.name == "Walk_N" {
						found = true
						walk, load_error := usecases.retarget_load_clip(s, back, i)
						testing.expect_value(t, load_error, "")
						testing.expect(t, walk.frames > 1, "the ported walk is only a pose")
					}
				}
				testing.expect(t, found, "Walk_N is missing on the imported character")
			}
			testing.expect(t, usecases.smartport_problem(s, request) != "", "allowed replacing an existing port")
		}
	}

	// Setup onto the Soldier: Mixamo's bones, named as they compile.
	if !os.exists(SOLDIER_GLB) {
		return
	}
	soldier := join(assets, "models/soldier/soldier.vmdl")
	_, export_error := usecases.retarget_export(s, SOLDIER_GLB, soldier, {}, engine)
	if !testing.expect_value(t, export_error, "") {
		return
	}
	soldier_skeleton, soldier_error := usecases.smartport_target_skeleton(s, soldier, engine)
	testing.expect_value(t, soldier_error, "")
	units, _ := domain.smartport_source_scale(read_doc(t, soldier))
	if result, doc, ok := port(t, s, soldier, "soldier_setup", engine, .Setup); ok {
		pairs := make(map[string]string)
		for p in result.bone_map {
			pairs[p.source] = p.target
		}
		testing.expect_value(t, pairs["pelvis"], "mixamorig_Hips")
		testing.expect_value(t, pairs["hand_R"], "mixamorig_RightHand")
		for v in strings_in(&doc.root) {
			testing.expectf(t, !strings.has_prefix(v, "mixamorig:"), "%s names a bone the compiled model does not have", v)
		}
		if walk, has := clip_files(&doc)["Walk_N"]; testing.expect(t, has, "Walk_N is ported") {
			if g, read := gait_of(t, join(filepath_assets(result.model_file, result.model_path), walk), units, "mixamorig_Hips", "mixamorig_LeftFoot", "mixamorig_RightFoot"); read {
				expect_walk(t, "Soldier", g, model_height(soldier_skeleton, "mixamorig_Hips"))
			}
		}
	}
}

// The Assets folder of a written model, from its file and asset path.
@(private = "file")
filepath_assets :: proc(file, asset: string) -> string {
	return file[:len(file) - len(asset) - 1]
}
