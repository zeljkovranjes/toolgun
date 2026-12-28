package tests

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/adapters"
import "../src/domain"
import ac "../src/domain/assetcheck"
import "../src/formats/kv3"
import "../src/usecases"

@(private = "file")
VMDL_HEAD :: "<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc29:version{3cec427c-1b0e-4d48-a90a-0436f33a6041} -->\n"

// A ModelDoc file of these root children.
@(private = "file")
model_text :: proc(children: ..string) -> string {
	return strings.concatenate({VMDL_HEAD, "{\n\trootNode =\n\t{\n\t\t_class = \"RootNode\"\n\t\tchildren =\n\t\t[\n", strings.join(children, "\n"), "\n\t\t]\n\t}\n}\n"})
}

@(private = "file")
node :: proc(class: string, inside: string = "", children: ..string) -> string {
	return fmt.aprintf("{{ _class = \"%s\" %s children = [ %s ] }},", class, inside, strings.join(children, " "))
}

// Every trap found in real models: a list that is there without anything in
// it, one level of detail, what Sway writes, what is switched off, and the
// prop data that break pieces have as well.
@(test)
marks_count_what_a_model_has :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	capsule := node("PhysicsShapeCapsule", `parent_bone = "hip"`)
	joint := node("PhysicsJointConical", `parent_body = "hip"`)
	Case :: struct {
		name, text: string,
		source:     ac.Model_Source,
	}
	for c in ([]Case {
		{"an empty shape list", model_text(node("PhysicsShapeList")), {}},
		{"a hull made of a file", model_text(node("PhysicsShapeList", "", node("PhysicsHullFile", `filename = "a.fbx"`))), {shapes = 1}},
		{"a mesh made of what is drawn", model_text(node("PhysicsShapeList", "", node("PhysicsMeshFromRender"))), {shapes = 1}},
		{"shapes in folders", model_text(node("PhysicsShapeList", "", node("Folder", `name = "Body"`, capsule, capsule))), {shapes = 2}},
		{"a shape that is off", model_text(node("PhysicsShapeList", "", node("PhysicsShapeBox", "disabled = true"))), {}},
		{"a list that is off", model_text(node("PhysicsShapeList", "disabled = true", capsule)), {}},
		{"one level", model_text(node("LODGroupList", "", node("LODGroup", "switch_threshold = 0.0"))), {lods = 1}},
		{"two levels", model_text(node("LODGroupList", "", node("LODGroup"), node("LODGroup"))), {lods = 2}},
		{"a ragdoll", model_text(node("PhysicsShapeList", "", capsule), node("PhysicsJointList", "", joint)), {shapes = 1, joints = 1}},
		{"a weld bends nothing", model_text(node("PhysicsJointList", "", node("PhysicsJointWeld"))), {}},
		{"Sway's own bodies", model_text(node("PhysicsShapeList", "", node("Folder", `name = "Loose_bones"`, node("Folder", `name = "tail"`, capsule))), node("PhysicsJointList", "", node("Folder", `name = "Loose_bones"`, joint))), {loose_bones = 1}},
		{"Sway's folder as it was called", model_text(node("PhysicsShapeList", "", node("Folder", `name = "Loose bones"`, capsule))), {loose_bones = 1}},
		{"hitboxes in their set", model_text(node("HitboxSetList", "", node("HitboxSet", `name = "a"`, node("HitboxCapsule"), node("HitboxCapsule")))), {hitboxes = 2}},
		{"break pieces", model_text(node("BreakPieceList", "", node("BreakPieceExternal", `model = "gibs/a.vmdl"`))), {breaks = true, pieces = {"gibs/a.vmdl"}}},
		{"a break piece's own shape", model_text(node("BreakPieceList", "", node("BreakPiece", "", node("RenderMeshFile", `filename = "gib.fbx"`), node("PhysicsShapeList", "", capsule)))), {breaks = true}},
		{"no break pieces", model_text(node("BreakPieceList")), {}},
		{"prop data alone", model_text(node("GameDataList", "", node("GenericGameData", `game_class = "prop_data"`))), {}},
		{"animations", model_text(node("AnimationList", "", node("AnimFile", `name = "walk"`), node("AnimBindPose"))), {animations = 1}},
		{"jiggle bones", model_text(node("JiggleBoneList", "", node("JiggleBone"))), {jiggle = 1}},
		{"a base model", strings.concatenate({VMDL_HEAD, `{ rootNode = { _class = "RootNode" children = [ ] base_model_name = "models/base.vmdl" } }`}), {prefabs = {"models/base.vmdl"}}},
		{"meshes and prefabs", model_text(node("RenderMeshList", "", node("RenderMeshFile", `filename = "models/a.fbx"`), node("RenderMeshFile", `filename = "models/b.fbx"`)), node("Prefab", `target_file = "models/p.vmdl_prefab"`)), {mesh = "models/a.fbx", prefabs = {"models/p.vmdl_prefab"}}},
	}) {
		facts: ac.File_Facts
		ac.read_text_facts(c.text, .Kv3, "vmdl", nil, &facts, context.allocator)
		testing.expectf(t, facts.parse_error == "", "%s: %s", c.name, facts.parse_error)
		testing.expectf(t, fmt.tprint(facts.source) == fmt.tprint(c.source), "%s: %v, not %v", c.name, facts.source, c.source)
	}
}

// ---- whose bones ------------------------------------------------------------------------------

// Bones as "name<parent", the parent by its place.
@(private = "file")
bones_of :: proc(text: string) -> domain.Skeleton {
	bones := make([dynamic]domain.Bone)
	for word in strings.fields(text) {
		name, _, parent := strings.partition(word, "<")
		at := -1
		for b, i in bones {
			if b.name == parent {
				at = i
			}
		}
		append(&bones, domain.Bone{name = name, parent = at, rest = {translation = {f32(len(bones) % 7), 3, 1}, rotation = 1, scale = 1}})
	}
	return {bones = bones[:], up_axis = .Z, unit_meters = domain.INCH_METERS}
}

@(private = "file")
fingers :: proc(side: string) -> string {
	b := strings.builder_make()
	for finger in ([]string{"thumb", "index", "middle", "ring", "pinky"}) {
		fmt.sbprintf(&b, " finger_%s_0_%s<hand_%s finger_%s_1_%s<finger_%s_0_%s", finger, side, side, finger, side, finger, side)
	}
	return strings.to_string(b)
}

@(private = "file")
SBOX_BODY :: "pelvis spine_0<pelvis spine_1<spine_0 spine_2<spine_1 neck_0<spine_2 head<neck_0 clavicle_L<spine_2 arm_upper_L<clavicle_L arm_lower_L<arm_upper_L hand_L<arm_lower_L clavicle_R<spine_2 arm_upper_R<clavicle_R arm_lower_R<arm_upper_R hand_R<arm_lower_R"
@(private = "file")
SBOX_LEGS :: " leg_upper_L<pelvis leg_lower_L<leg_upper_L ankle_L<leg_lower_L ball_L<ankle_L leg_upper_R<pelvis leg_lower_R<leg_upper_R ankle_R<leg_lower_R ball_R<ankle_R"
@(private = "file")
SBOX_ARMS :: "root arm_upper_L<root arm_lower_L<arm_upper_L hand_L<arm_lower_L arm_upper_R<root arm_lower_R<arm_upper_R hand_R<arm_lower_R"

@(test)
bones_tell_a_person_from_arms_and_clothes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	presets := usecases.retarget_presets(adapters.os_services())
	Case :: struct {
		name, bones: string,
		// The meshes hang on the fingers.
		fingers:     bool,
		body:        domain.Skeleton_Body,
	}
	for c in ([]Case {
		{"a person", strings.concatenate({SBOX_BODY, SBOX_LEGS, fingers("L"), fingers("R")}), true, {human = true}},
		{"a person without fingers", strings.concatenate({SBOX_BODY, SBOX_LEGS}), true, {human = true}},
		{"a person of no known rig", "hips chest<hips neck<chest head<neck upper_arm_L<chest forearm_L<upper_arm_L hand_L<forearm_L upper_arm_R<chest forearm_R<upper_arm_R hand_R<forearm_R thigh_L<hips shin_L<thigh_L foot_L<shin_L toe_L<foot_L thigh_R<hips shin_R<thigh_R foot_R<shin_R toe_R<foot_R", true, {human = true}},
		// Compiled without a clip: only what moves points is left.
		{"a person of twist bones", strings.concatenate({"pelvis spine_0<pelvis spine_2<spine_0 clavicle_L<spine_2 clavicle_R<spine_2 hand_L<clavicle_L hand_R<clavicle_R neck_0<spine_2 head<neck_0 ankle_L<pelvis ankle_R<pelvis leg_upper_L_twist0<pelvis leg_lower_L_twist0<pelvis leg_upper_R_twist0<pelvis leg_lower_R_twist0<pelvis arm_lower_L_twist0<clavicle_L arm_lower_R_twist0<clavicle_R", fingers("L"), fingers("R")}), true, {human = true}},
		{"first-person arms", strings.concatenate({SBOX_ARMS, fingers("L"), fingers("R")}), true, {arms = true, fingers = true}},
		{"a weapon on their bones", strings.concatenate({SBOX_ARMS, fingers("L"), fingers("R"), " weapon_root<root slide<weapon_root"}), false, {arms = true}},
		// A coat has the arms, the head and the knees, and nothing on the feet.
		{"a coat", strings.concatenate({SBOX_BODY, " leg_upper_L<pelvis leg_lower_L<leg_upper_L leg_upper_R<pelvis leg_lower_R<leg_upper_R"}), true, {}},
		{"gloves", strings.concatenate({"root hand_L<root hand_R<root", fingers("L"), fingers("R")}), true, {}},
		{"an animal", "root spine<root spine1<spine neck<spine1 head<neck ear_L<head ear_R<head tail1<root tail2<tail1 tail3<tail2 leg_front_L<spine1 leg_front_R<spine1 leg_back_L<root leg_back_R<root", true, {}},
		{"a chair", "seat wheel<seat", true, {}},
	}) {
		skeleton := bones_of(c.bones)
		drawn := make([]bool, len(skeleton.bones))
		for &d in drawn {
			d = c.fingers
		}
		body := domain.skeleton_body(skeleton, drawn, presets)
		testing.expectf(t, body == c.body, "%s: %v, not %v", c.name, body, c.body)
	}
}

// ---- a compiled model -------------------------------------------------------------------------

// A compiled model of what the lists read of one: bones, which its mesh hangs
// on, and triangles.
@(private = "file")
compiled_model :: proc(skeleton: domain.Skeleton, triangles: int) -> string {
	names, parents, drawn := kv3.make_array(), kv3.make_array(), kv3.make_array()
	for b, i in skeleton.bones {
		append(&names.items, kv3.make_string(b.name))
		append(&parents.items, kv3.make_int(i64(b.parent)))
		append(&drawn.items, kv3.make_int(i64(i)))
	}
	bones := kv3.make_object()
	append(&bones.members, kv3.Field{"m_boneName", names}, kv3.Field{"m_nParent", parents})
	data := kv3.make_object()
	append(&data.members, kv3.Field{"m_modelSkeleton", bones}, kv3.Field{"m_remappingTable", drawn})
	call, object, mesh := kv3.make_object(), kv3.make_object(), kv3.make_object()
	append(&call.members, kv3.Field{"m_nIndexCount", kv3.make_int(i64(triangles) * 3)})
	calls, objects := kv3.make_array(), kv3.make_array()
	append(&calls.items, call)
	append(&object.members, kv3.Field{"m_drawCalls", calls})
	append(&objects.items, object)
	append(&mesh.members, kv3.Field{"m_sceneObjects", objects})
	blocks := [2]struct {
		type: string,
		data: []byte,
	}{{"DATA", kv3_bytes(data)}, {"MDAT", kv3_bytes(mesh)}}
	out := make([dynamic]byte)
	size := 16 + 12 * len(blocks) + len(blocks[0].data) + len(blocks[1].data)
	number(&out, size)
	append(&out, 12, 0, 0, 0)
	number(&out, 8)
	number(&out, len(blocks))
	at := 16 + 12 * len(blocks)
	for b in blocks {
		append(&out, ..transmute([]byte)b.type)
		number(&out, at - len(out))
		number(&out, len(b.data))
		at += len(b.data)
	}
	for b in blocks {
		append(&out, ..b.data)
	}
	return string(out[:])
}

@(private = "file")
number :: proc(out: ^[dynamic]byte, n: int) {
	bytes := transmute([4]byte)i32(n)
	append(out, ..bytes[:])
}

// Binary KV3 in its oldest form: a table of strings, then the values.
@(private = "file")
kv3_bytes :: proc(root: kv3.Node) -> []byte {
	table := make([dynamic]string)
	id :: proc(table: ^[dynamic]string, s: string) -> int {
		for known, i in table {
			if known == s {
				return i
			}
		}
		append(table, s)
		return len(table) - 1
	}
	write :: proc(out: ^[dynamic]byte, table: ^[dynamic]string, n: kv3.Node) {
		#partial switch n.kind {
		case .String:
			append(out, 6)
			number(out, id(table, n.text))
		case .Int:
			append(out, 11)
			number(out, int(n.int))
		case .Array:
			append(out, 8)
			number(out, len(n.items))
			for item in n.items {
				write(out, table, item)
			}
		case .Object:
			append(out, 9)
			number(out, len(n.members))
			for m in n.members {
				number(out, id(table, m.key))
				write(out, table, m.value)
			}
		}
	}
	values := make([dynamic]byte)
	write(&values, &table, root)
	out := make([dynamic]byte)
	append(&out, 'V', 'K', 'V', 3)
	for name in ([]string{"binary", "generic"}) {
		for known in kv3.KV3_IDS {
			if known.name == name {
				guid := known.guid
				append(&out, ..guid[:])
			}
		}
	}
	number(&out, len(table))
	for s in table {
		append(&out, ..transmute([]byte)s)
		append(&out, 0)
	}
	append(&out, ..values[:])
	number(&out, -1)
	return out[:]
}

// ---- a project --------------------------------------------------------------------------------

@(private = "file")
settings_at: string

// toolgun's settings in the test's own folder, for the cache.
@(private = "file")
services_in :: proc(folder: string) -> usecases.Services {
	s := adapters.os_services()
	settings_at = folder
	s.env.config_directory = proc(allocator := context.allocator) -> string {
		return strings.clone(settings_at, allocator)
	}
	return s
}

@(private = "file")
scene_text :: proc(components: ..string) -> string {
	return fmt.aprintf(`{{"GameObjects": [{{"Name": "a", "Components": [%s], "Children": []}}]}}`, strings.join(components, ", "))
}

@(private = "file")
put_project :: proc(t: ^testing.T, dir: string) -> (engine: string) {
	assets := join(dir, "game", "Assets")
	engine = join(dir, "engine")
	put_file(t, join(dir, "game", "game.sbproj"), `{"Title": "Lists", "Type": "game", "Org": "local", "Ident": "lists"}`)
	person := bones_of(strings.concatenate({SBOX_BODY, SBOX_LEGS, fingers("L"), fingers("R")}))
	arms := bones_of(strings.concatenate({SBOX_ARMS, fingers("L"), fingers("R")}))
	static := bones_of("root")
	model :: proc(t: ^testing.T, assets, path: string, compiled: string, children: ..string) {
		put_file(t, join(assets, path), model_text(..children))
		if compiled != "" {
			put_file(t, strings.concatenate({join(assets, path), "_c"}), compiled)
		}
	}
	mesh_of :: proc(path: string) -> string {
		return node("RenderMeshList", "", node("RenderMeshFile", fmt.aprintf(`filename = "%s"`, path)))
	}
	put_file(t, join(assets, "props/crate.fbx"), "mesh")
	put_file(t, join(assets, "props/unused.fbx"), "mesh")
	model(t, assets, "props/crate.vmdl", compiled_model(static, 6000), mesh_of("Props/Crate.fbx"), node("BreakPieceList", "", node("BreakPieceExternal", `model = "props/gibs/crate_1.vmdl"`)))
	model(t, assets, "props/gibs/crate_1.vmdl", compiled_model(static, 10))
	model(t, assets, "props/barrel.vmdl", compiled_model(static, 100), node("PhysicsShapeList", "", node("PhysicsHullFromRender")))
	model(t, assets, "props/chair.vmdl", compiled_model(bones_of("seat wheel<seat"), 100))
	model(t, assets, "props/new.vmdl", "")
	// Its ragdoll is in a prefab of the project, its hitboxes in one of the install.
	put_file(t, join(assets, "chars/ragdoll.vmdl_prefab"), model_text(node("PhysicsShapeList", "", node("PhysicsShapeCapsule")), node("PhysicsJointList", "", node("PhysicsJointConical"))))
	put_file(t, join(engine, "addons/citizen/Assets/models/hitboxes.vmdl_prefab"), model_text(node("HitboxSetList", "", node("HitboxSet", "", node("HitboxCapsule")))))
	model(t, assets, "chars/hero.vmdl", compiled_model(person, 3000), node("Prefab", `target_file = "chars/ragdoll.vmdl_prefab"`), node("Prefab", `target_file = "models/hitboxes.vmdl_prefab"`))
	model(t, assets, "chars/plain.vmdl", compiled_model(person, 3000), node("Prefab", `target_file = "models/hitboxes.vmdl_prefab" disabled = true`))
	model(t, assets, "chars/fresh.vmdl", "", node("Prefab", `target_file = "models/citizen_human/animations.vmdl_prefab"`))
	model(t, assets, "clothes/coat.vmdl", compiled_model(person, 900))
	put_file(t, join(assets, "clothes/coat.clothing"), `{"Title": "Coat", "Model": "clothes/coat.vmdl", "HumanAltModel": null}`)
	model(t, assets, "guns/v_gun.vmdl", compiled_model(arms, 900))
	model(t, assets, "guns/w_gun.vmdl", compiled_model(static, 900))
	model(t, assets, "first_person/v_arms.vmdl", compiled_model(arms, 900))
	put_file(t, join(assets, "guns/gun.prefab"), scene_text(`{"__type": "MyGame.CarbineWeapon"}`, `{"__type": "Sandbox.SkinnedModelRenderer", "Model": "guns/v_gun.vmdl"}`, `{"__type": "Sandbox.SkinnedModelRenderer", "Model": "first_person/v_arms.vmdl"}`, `{"__type": "Sandbox.ModelRenderer", "Model": "guns/w_gun.vmdl"}`, `{"__type": "Sandbox.SkinnedModelRenderer", "Model": "chars/hero.vmdl"}`))
	put_file(t, join(assets, "scenes/main.scene"), `{"GameObjects": [
		{"Name": "with a prop", "Components": [{"__type": "Sandbox.Prop", "Model": "props/crate.vmdl"}, {"__type": "Sandbox.ModelRenderer", "Model": "props/crate.vmdl"}],
			"Children": [{"Name": "without", "Components": [{"__type": "Sandbox.ModelRenderer", "Model": "Props/crate.vmdl"}]}]},
		{"Name": "barrel", "Components": [{"__type": "Sandbox.ModelRenderer", "Model": "props/barrel.vmdl"}]}
	]}`)
	put_file(t, join(assets, "downloaded/statue.vmdl_c"), compiled_model(static, 50))
	put_file(t, join(dir, "game/.sbox/cloud/models/cloud_arms.vmdl_c"), compiled_model(arms, 50))
	model(t, join(dir, "game/Libraries/shared/Assets"), "lib/lamp.vmdl", compiled_model(static, 50))
	put_file(t, join(assets, "shaders/glow.shader"), "")
	put_file(t, join(assets, "shaders/glow.vmat"), "\"Layer0\"\n{\n\t\"shader\" \"shaders/glow.shader\"\n}\n")
	put_file(t, join(dir, "sources/gun.fbx"), "mesh")
	put_file(t, join(assets, "guns/made/gun.weapon.json"), fmt.aprintf(`{{"Name": "gun", "Source": "%s"}}`, slashed(join(dir, "sources/gun.fbx"))))
	put_file(t, join(assets, "guns/gone/old.weapon.json"), `{"Name": "old", "Source": "/nowhere/old.fbx"}`)
	return
}

@(private = "file")
row_of :: proc(rows: []domain.Project_Model_Row, asset: string) -> (row: domain.Project_Model_Row, found: bool) {
	for r in rows {
		if r.asset == asset {
			return r, true
		}
	}
	return
}

@(test)
a_project_lists_what_its_models_are :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	engine := put_project(t, dir)
	s := adapters.os_services()
	s.env.config_directory = proc(allocator := context.allocator) -> string {return ""}
	early: []domain.Project_Model_Row
	models, error := usecases.project_models(s, join(dir, "game"), engine, early = {proc(data: rawptr, rows: []domain.Project_Model_Row) {(^[]domain.Project_Model_Row)(data)^ = rows}, &early})
	testing.expect_value(t, error, "")
	// The names were there first.
	named, first := row_of(early, "props/crate.vmdl")
	testing.expect(t, first && named.marks == {}, "names come before marks")

	Case :: struct {
		asset:           string,
		kind:            domain.Model_Kind,
		marks:           bit_set[domain.Model_Mark],
		bones:           domain.Known,
		triangles:       int,
		uses, bare:      int,
	}
	for c in ([]Case {
		{"props/crate.vmdl", .Prop, {.Breakable}, .No, 6000, 2, 1},
		{"props/gibs/crate_1.vmdl", .Piece, {}, .No, 10, 0, 0},
		{"props/barrel.vmdl", .Prop, {.Collision}, .No, 100, 1, 1},
		{"props/chair.vmdl", .Other_Rig, {}, .Yes, 100, 0, 0},
		{"props/new.vmdl", .Prop, {.Not_Compiled}, .Unknown, -1, 0, 0},
		{"props/unused.fbx", .Mesh_File, {}, .Unknown, -1, 0, 0},
		{"chars/hero.vmdl", .Character, {.Collision, .Ragdoll, .Hitboxes}, .Yes, 3000, 1, 0},
		{"chars/plain.vmdl", .Character, {}, .Yes, 3000, 0, 0},
		{"chars/fresh.vmdl", .Character, {.Not_Compiled}, .Yes, -1, 0, 0},
		{"clothes/coat.vmdl", .Clothing, {}, .Yes, 900, 0, 0},
		{"guns/v_gun.vmdl", .Weapon, {}, .Yes, 900, 1, 0},
		{"guns/w_gun.vmdl", .Weapon, {}, .No, 900, 1, 1},
		{"first_person/v_arms.vmdl", .Arms, {}, .Yes, 900, 1, 0},
		{"downloaded/statue.vmdl", .Prop, {}, .No, 50, 0, 0},
		{"models/cloud_arms.vmdl", .Arms, {}, .Yes, 50, 0, 0},
		{"lib/lamp.vmdl", .Prop, {}, .No, 50, 0, 0},
		{"shaders/glow.shader", .Shader, {}, .Unknown, -1, 1, 0},
		{"guns/made/gun.weapon.json", .Weapon_Setup, {}, .Unknown, -1, 0, 0},
	}) {
		row, found := row_of(models.rows, c.asset)
		testing.expectf(t, found, "%s is not listed", c.asset)
		got := Case{c.asset, row.kind, row.marks, row.bones, row.triangles, row.uses, row.uses_without_prop}
		testing.expectf(t, fmt.tprint(got) == fmt.tprint(c), "%v\nnot %v", got, c)
	}
	_, used := row_of(models.rows, "props/crate.fbx")
	testing.expect(t, !used, "a mesh a model is made of is no mesh file of its own, whatever its capitals")
	crate, _ := row_of(models.rows, "props/crate.vmdl")
	testing.expect_value(t, slashed(crate.mesh), slashed(join(dir, "game/Assets/props/crate.fbx")))
	testing.expect_value(t, slashed(crate.thumb), slashed(join(dir, "game/.sbox/thumbnails/props/crate.vmdl.png")))
	testing.expect_value(t, crate.name, "crate")
	cloud, _ := row_of(models.rows, "models/cloud_arms.vmdl")
	testing.expect(t, cloud.compiled_only)
	testing.expect_value(t, slashed(cloud.thumb), slashed(join(dir, "game/.sbox/thumbnails/.cloud/models/cloud_arms.vmdl.png")))
	lamp, _ := row_of(models.rows, "lib/lamp.vmdl")
	testing.expect(t, lamp.library && !lamp.compiled_only)
	made, _ := row_of(models.rows, "guns/made/gun.weapon.json")
	testing.expect_value(t, slashed(made.path), slashed(join(dir, "sources/gun.fbx")))
	testing.expect(t, !made.missing)
	old, _ := row_of(models.rows, "guns/gone/old.weapon.json")
	testing.expect(t, old.missing, "a weapon whose file is gone says so")
}

// A list reads only the files that say something of a model. What a check
// read of the others stays, and what is kept is never mistaken for read.
@(test)
the_cache_keeps_what_a_list_did_not_read :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	engine := put_project(t, dir)
	s := services_in(join(dir, "settings"))
	project := join(dir, "game")
	put_file(t, join(project, "Assets/ui/hud.png"), "png")
	put_file(t, join(project, "Code/Game.cs"), "public class Game { string A = \"props/none.vmdl\"; }")

	findings :: proc(t: ^testing.T, s: usecases.Services, project, engine: string, no_cache := false) -> (text: string, read, cached: int) {
		report, error := usecases.asset_check(s, {path = project, engine = engine, no_cache = no_cache})
		testing.expect_value(t, error, "")
		defer usecases.asset_check_free(&report)
		lines := make([dynamic]string)
		for f in report.findings {
			append(&lines, fmt.aprintf("%v %s %s", f.kind, f.file, f.reason))
		}
		return strings.join(lines[:], "\n"), report.read, report.cached
	}
	fresh, _, _ := findings(t, s, project, engine, no_cache = true)
	_ = os.remove_all(join(dir, "settings"))

	// The list first: the check after it has everything else still to read.
	listed, _ := usecases.project_models(s, project, engine)
	testing.expect(t, listed.read > 0)
	after_list, read, cached := findings(t, s, project, engine)
	testing.expect_value(t, after_list, fresh)
	testing.expect(t, read > 0 && cached > 0, "the check reads what the list left and takes the rest")

	// Then a list that reads one file anew leaves the check nothing to read.
	time.sleep(20 * time.Millisecond)
	put_file(t, join(project, "Assets/props/barrel.vmdl"), model_text(node("PhysicsShapeList")))
	again, _ := usecases.project_models(s, project, engine)
	testing.expect_value(t, again.read, 1)
	barrel, _ := row_of(again.rows, "props/barrel.vmdl")
	testing.expect_value(t, barrel.marks, bit_set[domain.Model_Mark]{})
	_, read, _ = findings(t, s, project, engine)
	testing.expect_value(t, read, 0)
	// Nor has the check dropped what only the list reads: the install's prefab
	// and the downloaded model.
	last, _ := usecases.project_models(s, project, engine)
	testing.expect_value(t, last.read, 0)
	testing.expect_value(t, len(last.rows), len(again.rows))
}

@(test)
a_project_is_listed_again_only_when_it_changed :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	engine := put_project(t, dir)
	s := adapters.os_services()
	s.env.config_directory = proc(allocator := context.allocator) -> string {return ""}
	project := join(dir, "game")
	first, _ := usecases.project_models(s, project, engine)
	same, _ := usecases.project_models(s, project, engine, first.signature)
	testing.expect(t, same.same && len(same.rows) == 0)
	put_file(t, join(project, "Assets/props/another.vmdl"), model_text())
	more, _ := usecases.project_models(s, project, engine, first.signature)
	testing.expect(t, !more.same && len(more.rows) == len(first.rows) + 1)
}

// ---- what a tool shows ------------------------------------------------------------------------

@(test)
a_list_puts_what_needs_work_first :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	rows := []domain.Project_Model_Row {
		0 = {name = "barrel", folder = "props/yard", kind = .Prop, bones = .No, triangles = 9000, uses = 1, marks = {.Collision, .Lods}},
		1 = {name = "crate", folder = "props/yard", kind = .Prop, bones = .No, triangles = 100, uses = 2},
		2 = {name = "wall", folder = "props/house", kind = .Prop, bones = .No, triangles = 8000, uses = 9, marks = {.Collision}},
		3 = {name = "hero", folder = "chars", kind = .Character, bones = .Yes, triangles = 3000},
		4 = {name = "crate_1", folder = "props/yard/gibs", kind = .Piece, bones = .No, triangles = 10},
		5 = {name = "lamp", folder = "lib", kind = .Prop, bones = .No, triangles = 100, library = true},
		6 = {name = "statue", folder = "cloud", kind = .Prop, bones = .No, triangles = 100, compiled_only = true},
		7 = {name = "new", folder = "props", kind = .Prop, bones = .Unknown, triangles = -1},
		8 = {name = "brick", folder = "props/house", kind = .Prop, bones = .No, triangles = 12, uses = 9, marks = {.Collision}},
	}
	Case :: struct {
		name:  string,
		spec:  domain.Model_List_Spec,
		view:  domain.Model_List_View,
		shown: []int,
	}
	lods := domain.Model_List_Spec{kinds = {.Prop, .Character}, missing = {.Lods, .Collision}}
	for c in ([]Case {
		// The wall has collision and no levels, the crate no collision.
		{"needs work, then used, then by name", lods, {}, {2, 1, 8, 0, 3, 7}},
		{"only what needs work", lods, {needs_work = true}, {2, 1}},
		{"for lack of one thing", lods, {needs_work = true, gap = .Collision}, {1}},
		{"most triangles first", lods, {by_triangles = true}, {0, 2, 3, 1, 8, 7}},
		{"every word, in the name or the folder", lods, {search = "YARD cr"}, {1}},
		{"a word of nothing", lods, {search = "door"}, {}},
		{"pieces when asked for", lods, {shown = {.Pieces}, search = "crate"}, {1, 4}},
		{"libraries when asked for", lods, {shown = {.Libraries}, search = "lib"}, {5}},
		{"never what it cannot open", lods, {shown = {.Compiled_Only}, search = "statue"}, {}},
		// One that was never compiled can have bones, and comes last.
		{"needs bones", {kinds = {.Character}, bones = true}, {}, {3, 7}},
		{"one kind before the others", {kinds = {.Prop, .Character}, first = {.Character}}, {}, {3, 8, 2, 1, 0, 7}},
	}) {
		shown, hidden, _, _ := domain.model_list(rows, c.spec, c.view)
		testing.expectf(t, fmt.tprint(shown) == fmt.tprint(c.shown), "%s: %v, not %v", c.name, shown, c.shown)
		if .Prop in c.spec.kinds {
			testing.expect_value(t, hidden[.Libraries], 1)
			testing.expect_value(t, hidden[.Pieces], 1)
		}
	}
	_, hidden, total, working := domain.model_list(rows, {kinds = {.Prop}, compiled = true, missing = {.Breakable}}, {search = "wall"})
	testing.expect_value(t, hidden[.Compiled_Only], 1)
	testing.expect_value(t, total, 5)
	testing.expect_value(t, working, 5)
}

// A project whose folder has two .sbproj files is listed by the one that is
// open; its folder alone does not say which.
@(test)
a_project_beside_another_is_listed_by_its_file :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	engine := put_project(t, dir)
	s := adapters.os_services()
	s.env.config_directory = proc(allocator := context.allocator) -> string {return ""}
	put_file(t, join(dir, "game", "other.sbproj"), `{"Title": "Other", "Type": "game", "Org": "local", "Ident": "other"}`)
	_, by_folder := usecases.project_models(s, join(dir, "game"), engine)
	testing.expect(t, by_folder != "")
	models, error := usecases.project_models(s, join(dir, "game", "game.sbproj"), engine)
	testing.expect_value(t, error, "")
	_, found := row_of(models.rows, "props/crate.vmdl")
	testing.expect(t, found)
}

@(private = "file")
locked: bool

@(private = "file")
read_unlocked: proc(path: string, allocator: runtime.Allocator) -> (data: []byte, ok: bool)

// A file another program holds for a moment says nothing lasting: neither
// its reading nor the list is kept.
@(test)
a_file_that_was_locked_is_read_again :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	engine := put_project(t, dir)
	s := adapters.os_services()
	locked_settings = join(dir, "settings")
	s.env.config_directory = proc(allocator := context.allocator) -> string {return strings.clone(locked_settings, allocator)}
	read_unlocked, locked = s.files.read_file, true
	s.files.read_file = proc(path: string, allocator: runtime.Allocator) -> (data: []byte, ok: bool) {
		if locked && strings.has_suffix(path, "barrel.vmdl") {
			return nil, false
		}
		return read_unlocked(path, allocator)
	}
	project := join(dir, "game")
	first, _ := usecases.project_models(s, project, engine)
	barrel, _ := row_of(first.rows, "props/barrel.vmdl")
	testing.expect(t, .Collision not_in barrel.marks)
	locked = false
	// The file is the same as before, and so is every other.
	second, _ := usecases.project_models(s, project, engine, first.signature)
	testing.expect_value(t, second.read, 1)
	barrel, _ = row_of(second.rows, "props/barrel.vmdl")
	testing.expect(t, .Collision in barrel.marks)
	third, _ := usecases.project_models(s, project, engine, second.signature)
	testing.expect(t, third.same)
}

@(private = "file")
locked_settings: string

@(test)
only_props_are_wanted_breakable :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	rows := []domain.Project_Model_Row {
		{name = "gun", kind = .Weapon, bones = .No, uses = 9},
		{name = "door", kind = .Other_Rig, bones = .Yes, uses = 9},
		{name = "crate", kind = .Prop, bones = .No},
		{name = "vase", kind = .Prop, bones = .No, marks = {.Breakable}},
	}
	spec := domain.Model_List_Spec{kinds = {.Prop, .Weapon, .Other_Rig}, missing = {.Breakable}}
	shown, _, total, working := domain.model_list(rows, spec, {needs_work = true})
	testing.expect_value(t, fmt.tprint(shown), "[2]")
	testing.expect_value(t, total, 4)
	testing.expect_value(t, working, 1)
}

@(test)
a_small_list_tells_the_same_names_apart :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	rows := []domain.Project_Model_Row {
		{name = "hero", folder = "models/characters/red"},
		{name = "Hero", folder = "models/characters/blue"},
		{name = "crate", folder = "models/props"},
		{name = "gun", folder = "weapons/gun"},
		{name = "gun", folder = "weapons/gun/old"},
	}
	notes, twice := domain.model_folder_notes(rows, {4, 0, 2, 1, 3})
	testing.expect_value(t, fmt.tprint(notes), `["gun/old", "red", "models/props", "blue", "gun"]`)
	testing.expect_value(t, fmt.tprint(twice), "[true, true, false, true, true]")
	// One that is not shown makes no other the same.
	notes, twice = domain.model_folder_notes(rows, {0})
	testing.expect_value(t, notes[0], "models/characters/red")
	testing.expect(t, !twice[0])
}

// What is changed by hand is asked about until it is in a file.
@(test)
changes_by_hand_are_kept_until_they_are_written :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Step :: struct {
		at:      domain.Hand_Edits_At,
		now:     string,
		changed: bool,
	}
	Case :: struct {
		name:  string,
		steps: []Step,
	}
	for c in ([]Case {
		{"nothing is open", {{{}, "", false}, {{}, "a", false}}},
		{"opened, changed and put back", {{{1, 0, 0, false}, "", false}, {{1, 0, 0, false}, "a", true}, {{1, 0, 0, false}, "", false}}},
		{"a write that went well", {{{1, 0, 0, false}, "", false}, {{1, 0, 0, false}, "a", true}, {{1, 2, 0, false}, "a", true}, {{1, 0, 2, false}, "a", false}}},
		// A failed one is no number.
		{"a write that failed", {{{1, 0, 0, false}, "", false}, {{1, 2, 0, false}, "a", true}, {{1, 0, 0, false}, "a", true}}},
		{"changed after a write", {{{1, 0, 0, false}, "", false}, {{1, 2, 0, false}, "a", true}, {{1, 0, 2, false}, "a", false}, {{1, 0, 2, false}, "b", true}}},
		{"the banner closed after that", {{{1, 0, 0, false}, "", false}, {{1, 2, 0, false}, "a", true}, {{1, 0, 2, false}, "a", false}, {{1, 0, 2, false}, "b", true}, {{1, 0, 0, false}, "b", true}}},
		{"changed while it was written", {{{1, 0, 0, false}, "", false}, {{1, 2, 0, false}, "a", true}, {{1, 2, 0, false}, "b", true}, {{1, 0, 2, false}, "b", true}, {{1, 0, 2, false}, "a", false}}},
		{"a failed write after a good one", {{{1, 0, 0, false}, "", false}, {{1, 2, 0, false}, "a", true}, {{1, 0, 2, false}, "a", false}, {{1, 3, 0, false}, "b", true}, {{1, 0, 0, false}, "b", true}}},
		{"another model", {{{1, 0, 0, false}, "", false}, {{1, 0, 0, false}, "a", true}, {{4, 0, 0, false}, "", false}}},
		{"another with settings of its own", {{{1, 0, 0, false}, "", false}, {{1, 0, 0, false}, "a", true}, {{4, 0, 0, false}, "own", false}, {{4, 0, 0, false}, "", true}}},
		{"another that has the very same in its file", {{{1, 0, 0, false}, "", false}, {{1, 0, 0, false}, "a", true}, {{4, 0, 0, false}, "a", false}}},
		{"the same one read again, its changes kept", {{{1, 0, 0, false}, "", false}, {{1, 0, 0, false}, "a", true}, {{4, 0, 0, true}, "a", true}, {{4, 0, 0, true}, "", false}}},
		{"the same one read again, told otherwise", {{{1, 0, 0, false}, "", false}, {{1, 0, 0, false}, "a b", true}, {{4, 0, 0, true}, "b a", true}}},
		{"the same one read again, unchanged", {{{1, 0, 0, false}, "", false}, {{4, 0, 0, true}, "other limits", false}}},
		{"opened during a write of the one before", {{{1, 0, 0, false}, "", false}, {{1, 2, 0, false}, "a", true}, {{4, 2, 0, false}, "", false}, {{4, 2, 0, false}, "b", true}, {{4, 0, 2, false}, "b", true}}},
	}) {
		edits: domain.Hand_Edits
		for step, i in c.steps {
			domain.hand_edits_watch(&edits, step.at, step.now)
			testing.expectf(t, domain.hand_edits_changed(edits, step.now) == step.changed, "%s: step %d says %v", c.name, i, !step.changed)
		}
	}
	// Saved beside the model, as the Rigger's fixes are.
	edits: domain.Hand_Edits
	domain.hand_edits_watch(&edits, {opened = 1}, "")
	domain.hand_edits_watch(&edits, {opened = 1}, "a")
	domain.hand_edits_saved(&edits, "a")
	domain.hand_edits_watch(&edits, {opened = 1}, "a")
	testing.expect(t, !domain.hand_edits_changed(edits, "a"))
	testing.expect(t, domain.hand_edits_changed(edits, "b"))
}
