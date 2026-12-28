package tests

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain/weapon"
import "../src/formats/kv3"
import "../src/formats/vmdl"
import "../src/usecases"

@(private = "file")
SBOX :: "/home/chomnr/.local/share/Steam/steamapps/common/sbox"
@(private = "file")
STOCK_ZIP :: "/tmp/toolgun-fixtures/weapons/stock/weapon_importer_stock_animations.zip"
@(private = "file")
CC0 :: "/tmp/toolgun-fixtures/weapons/cc0/"

// The node of an AnimGraph1 graph with this id.
@(private = "file")
graph_node :: proc(doc: ^kv3.Document, id: i64) -> ^kv3.Node {
	for &n in kv3.member(kv3.member(&doc.root, "m_nodeManager"), "m_nodes").items {
		if kv3.integer_of(kv3.member(&n, "key"), "m_id") == id {
			return kv3.member(&n, "value")
		}
	}
	return nil
}

@(private = "file")
input_id :: proc(n: ^kv3.Node, key: string) -> i64 {
	return kv3.integer_of(kv3.member(kv3.member(n, key), "m_nodeID"), "m_id", -1)
}

// The Citizen's own graph with a weapon's layer: its root plays the layer
// only for the weapon's holdtype (every other holdtype is the graph's pose as
// it was), the layer ends on the hands' IK, and the graph keeps every
// parameter the stock helper sets.
@(test)
the_character_graph_plays_the_layer_only_for_the_weapons_holdtype :: proc(t: ^testing.T) {
	path := SBOX + "/addons/citizen/Assets/models/citizen/citizen.vanmgrph"
	data, read_error := os.read_entire_file(path, context.temp_allocator)
	if read_error != nil {
		return
	}
	defer free_all(context.temp_allocator)
	original, _ := kv3.parse_document(string(data), context.temp_allocator)
	text, error := vmdl.overlay_character_graph1(string(data), {hold_type = 6, idle = "wi_melee_2h_idle", actions = {{"Attack", "b_attack", {"wi_melee_2h_attack1", "wi_melee_2h_attack2"}, false}}}, context.temp_allocator)
	testing.expect_value(t, error, "")
	doc, parse_error := kv3.parse_document(text, context.temp_allocator)
	testing.expect_value(t, parse_error, "")
	params :: proc(d: ^kv3.Document) -> int {return len(kv3.member(kv3.member(&d.root, "m_pParameterList"), "m_Parameters").items)}
	testing.expect_value(t, params(&doc), params(&original))
	// Its preview wears clothes that are not all in the install.
	testing.expect(t, !strings.contains(text, "citizen_clothes"), "the graph keeps the preview's clothes")
	root: ^kv3.Node
	pose: i64 = -1
	for &n in kv3.member(kv3.member(&original.root, "m_nodeManager"), "m_nodes").items {
		if kv3.text_of(kv3.member(&n, "value"), "_class") == "CRootAnimNode" {
			pose = input_id(kv3.member(&n, "value"), "m_inputConnection")
		}
	}
	for &n in kv3.member(kv3.member(&doc.root, "m_nodeManager"), "m_nodes").items {
		if kv3.text_of(kv3.member(&n, "value"), "_class") == "CRootAnimNode" {
			root = kv3.member(&n, "value")
		}
	}
	selector := graph_node(&doc, input_id(root, "m_inputConnection"))
	if !testing.expect(t, selector != nil && kv3.text_of(selector, "_class") == "CSelectorAnimNode") {
		return
	}
	children := kv3.items_of(selector, "m_children")
	testing.expect_value(t, len(children), 9)
	for &c, i in children {
		id := kv3.integer_of(kv3.member(&c, "m_nodeID"), "m_id")
		if i == 6 {
			testing.expect(t, id != pose, "the weapon's holdtype plays the graph's pose")
			ik := graph_node(&doc, id)
			testing.expect(t, ik != nil && strings.has_prefix(kv3.text_of(ik, "m_sName"), "IK "), "the layer does not end on the hands' IK")
		} else {
			testing.expectf(t, id == pose, "holdtype %d plays node %d, not the graph's pose %d", i, id, pose)
		}
	}
	testing.expect(t, strings.contains(text, `m_sequenceName = "wi_melee_2h_attack2"`))
	testing.expect(t, strings.contains(text, "CChoiceAnimNode"))
}

// With a melee weapon's clips the support hand is put on the handle in the
// hold only: the stock two-handed swings let go of it, and forced on there
// it folded the Citizen's left arm into its back.
@(test)
a_melee_swing_lets_go_of_the_support_hand :: proc(t: ^testing.T) {
	path := SBOX + "/addons/citizen/Assets/models/citizen/citizen.vanmgrph"
	data, read_error := os.read_entire_file(path, context.temp_allocator)
	if read_error != nil {
		return
	}
	defer free_all(context.temp_allocator)
	actions := []vmdl.Overlay_Action{{"Attack", "b_attack", []string{"wi_melee_2h_attack1"}, false}, {"Fire", "b_reload", []string{"wi_fire"}, true}}
	text, error := vmdl.overlay_character_graph1(string(data), {hold_type = 6, idle = "wi_melee_2h_idle", actions = actions, left_attachment = "wi_hand_L"}, context.temp_allocator)
	testing.expect_value(t, error, "")
	doc, _ := kv3.parse_document(text, context.temp_allocator)
	// Each left-hand IK on the attachment and the sequence it is solved over.
	solved_over := make(map[string]bool, 4, context.temp_allocator)
	count := 0
	for &n in kv3.member(kv3.member(&doc.root, "m_nodeManager"), "m_nodes").items {
		v := kv3.member(&n, "value")
		if kv3.text_of(v, "_class") != "CTwoBoneIKAnimNode" || kv3.text_of(v, "m_ikChainName") != "left_arm_IK" {
			continue
		}
		count += 1
		testing.expect_value(t, kv3.text_of(v, "m_attachmentName"), "wi_hand_L")
		input := graph_node(&doc, input_id(v, "m_inputConnection"))
		if input != nil {
			solved_over[strings.clone(kv3.text_of(input, "m_sequenceName"), context.temp_allocator)] = true
		}
	}
	testing.expect_value(t, count, 2)
	testing.expect(t, solved_over["wi_melee_2h_idle"], "the hold has no support hand")
	testing.expect(t, solved_over["wi_fire"], "the two-handed action has no support hand")
	testing.expect(t, !solved_over["wi_melee_2h_attack1"], "the swing forces the support hand on")
}

// A launcher's b_attack (what the helper sets) starts the layer's damped
// gesture and no longer reaches the graph's own whole one, and the support
// hand is solved on the body model's attachment after the firing hand, so
// it rides the firing hand in the same pose.
@(test)
a_launcher_fires_a_damped_gesture_and_the_support_hand_rides_the_firing_hand :: proc(t: ^testing.T) {
	path := SBOX + "/addons/citizen/Assets/models/citizen/citizen.vanmgrph"
	data, read_error := os.read_entire_file(path, context.temp_allocator)
	if read_error != nil {
		return
	}
	defer free_all(context.temp_allocator)
	original, _ := kv3.parse_document(string(data), context.temp_allocator)
	text, error := vmdl.overlay_character_graph1(string(data), {hold_type = 7, left_attachment = "wi_hand_L", attack_delta = "RPG_2H_Attack_Standing_01_delta", attack_weight = 0.25}, context.temp_allocator)
	testing.expect_value(t, error, "")
	doc, parse_error := kv3.parse_document(text, context.temp_allocator)
	testing.expect_value(t, parse_error, "")
	param_id :: proc(d: ^kv3.Document, name: string) -> (id: i64, count: int) {
		for &p in kv3.member(kv3.member(&d.root, "m_pParameterList"), "m_Parameters").items {
			if kv3.text_of(&p, "m_name") == name {
				id = kv3.integer_of(kv3.member(&p, "m_id"), "m_id", -1)
				count += 1
			}
		}
		return
	}
	own, _ := param_id(&original, "b_attack")
	attack, attacks := param_id(&doc, "b_attack")
	renamed, _ := param_id(&doc, "wi_character_attack")
	testing.expect_value(t, attacks, 1)
	testing.expect_value(t, renamed, own)
	testing.expect(t, attack != own, "b_attack still starts the graph's own gesture")
	// The gesture machine starts on the new b_attack.
	started := false
	for &n in kv3.member(kv3.member(&doc.root, "m_nodeManager"), "m_nodes").items {
		v := kv3.member(&n, "value")
		if kv3.text_of(v, "m_sName") != "Weapon attack gesture" {
			continue
		}
		for &s in kv3.items_of(v, "m_states") {
			for &tr in kv3.items_of(&s, "m_transitions") {
				for &c in kv3.items_of(&tr, "m_conditions") {
					started ||= kv3.integer_of(kv3.member(&c, "m_paramID"), "m_id", -1) == attack
				}
			}
		}
	}
	testing.expect(t, started, "no gesture starts on b_attack")
	// Root, holdtype selector, the support hand's IK on its attachment, fed by the firing hand's.
	root: ^kv3.Node
	for &n in kv3.member(kv3.member(&doc.root, "m_nodeManager"), "m_nodes").items {
		if kv3.text_of(kv3.member(&n, "value"), "_class") == "CRootAnimNode" {
			root = kv3.member(&n, "value")
		}
	}
	selector := graph_node(&doc, input_id(root, "m_inputConnection"))
	children := kv3.items_of(selector, "m_children")
	if !testing.expect(t, len(children) > 7) {
		return
	}
	left_on := graph_node(&doc, kv3.integer_of(kv3.member(&children[7], "m_nodeID"), "m_id"))
	testing.expect_value(t, kv3.text_of(left_on, "m_sName"), "IK left hand on")
	left_ik := graph_node(&doc, kv3.integer_of(kv3.member(&kv3.items_of(left_on, "m_children")[1], "m_nodeID"), "m_id"))
	testing.expect_value(t, kv3.text_of(left_ik, "m_targetType"), "IkTarget_Attachment")
	testing.expect_value(t, kv3.text_of(left_ik, "m_attachmentName"), "wi_hand_L")
	testing.expect_value(t, kv3.text_of(graph_node(&doc, input_id(left_ik, "m_inputConnection")), "m_sName"), "IK right hand on")
}

// The stock animations unpack into the project (nothing outside
// Assets/weapon_importer/stock), a two-handed melee weapon picks their style
// and the bake writes a character model and graph that play them.
@(test)
a_melee_weapon_bakes_a_character_playing_the_stock_animations :: proc(t: ^testing.T) {
	archive, zip_error := os.read_entire_file(STOCK_ZIP, context.temp_allocator)
	if zip_error != nil || !os.exists(SBOX + "/addons/citizen/Assets/models/citizen/citizen.vanmgrph") {
		return
	}
	project := temp_folder(t)
	assets := strings.concatenate({project, "/Assets"}, context.temp_allocator)
	_ = os.make_directory_all(assets)
	defer os.remove_all(project)
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	s := adapters.os_services()
	sequences, unpack_error := usecases.weapon_stock_unpack(s, assets, archive, allocator)
	testing.expect_value(t, unpack_error, "")
	testing.expect(t, len(sequences) >= 40, "the stock model lists its sequences")
	session, error := usecases.weapon_open(s, {path = CC0 + "Sledgehammer/SledgeHammer.fbx", project = project}, allocator)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, session.setup.stock_style, weapon.Stock_Style.Melee2H)
	idle := session.setup.third_person[.Idle]
	testing.expect_value(t, idle.sequence, "wi_melee_2h_idle")
	bake, bake_error := usecases.weapon_bake(s, session, {project = project, dry_run = true, engine = SBOX}, allocator)
	testing.expect_value(t, bake_error, "")
	testing.expect_value(t, bake.body, "weapons/sledgehammer/sledgehammer_citizen_body.vmdl")
	free_all(context.temp_allocator)
}
