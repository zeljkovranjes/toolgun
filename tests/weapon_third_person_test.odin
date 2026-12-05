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
	text, error := vmdl.overlay_character_graph1(string(data), {hold_type = 6, idle = "wi_melee_2h_idle", actions = {{"Attack", "b_attack", {"wi_melee_2h_attack1", "wi_melee_2h_attack2"}}}}, context.temp_allocator)
	testing.expect_value(t, error, "")
	doc, parse_error := kv3.parse_document(text, context.temp_allocator)
	testing.expect_value(t, parse_error, "")
	params :: proc(d: ^kv3.Document) -> int {return len(kv3.member(kv3.member(&d.root, "m_pParameterList"), "m_Parameters").items)}
	testing.expect_value(t, params(&doc), params(&original))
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

// The stock animations unpack into the project (nothing outside
// Assets/weapon_importer/stock), a two-handed melee weapon picks their style
// and the bake writes a character model and graph that play them.
@(test)
a_melee_weapon_bakes_a_character_playing_the_stock_animations :: proc(t: ^testing.T) {
	archive, zip_error := os.read_entire_file(STOCK_ZIP, context.temp_allocator)
	if zip_error != nil || !os.exists(SBOX + "/addons/citizen/Assets/models/citizen/citizen.vanmgrph") {
		return
	}
	project :: "/tmp/toolgun-weapon-stock-test"
	_ = os.make_directory_all(project + "/Assets")
	defer os.remove_all(project)
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	s := adapters.os_services()
	sequences, unpack_error := usecases.weapon_stock_unpack(s, project + "/Assets", archive, allocator)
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
