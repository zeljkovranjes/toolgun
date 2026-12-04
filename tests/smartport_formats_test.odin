package tests

// Compiled-resource parity with humanoid-retargeter's embedded
// ValveResourceFormat: the stock Citizen and Human decoded by toolgun against
// the C# library's dumps of the same files (fixtures smartport/reference, made
// by its Dump tool). Skipped without the s&box install or the dumps.

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/formats/kv3"
import "../src/formats/lz4"
import "../src/formats/resource"
import "../src/usecases"

SMARTPORT_REFERENCE :: "/tmp/toolgun-fixtures/smartport/reference/"

// The install's citizen addon folder, or "".
citizen_assets :: proc() -> string {
	s := adapters.os_services()
	for e in usecases.every_engine(s) {
		folder := join(e.path, "addons/citizen/Assets")
		if os.exists(join(folder, "models/citizen/citizen.vmdl_c")) {
			return folder
		}
	}
	return ""
}

@(private = "file")
json_number :: proc(v: json.Value) -> f64 {
	#partial switch n in v {
	case json.Float:
		return f64(n)
	case json.Integer:
		return f64(n)
	}
	return math.nan_f64()
}

@(private = "file")
json_member :: proc(v: json.Value, key: string) -> json.Value {
	o, ok := v.(json.Object)
	if !ok {
		return nil
	}
	return o[key]
}

@(private = "file")
json_items :: proc(v: json.Value) -> json.Array {
	a, _ := v.(json.Array)
	return a
}

@(private = "file")
close_to :: proc(a: f32, b: f64, tolerance: f64) -> bool {
	return abs(f64(a) - b) <= tolerance
}

@(private = "file")
compare_model :: proc(t: ^testing.T, file, reference: string) {
	data, read_error := os.read_entire_file(file, context.allocator)
	if read_error != nil {
		return
	}
	text, json_error := os.read_entire_file(reference, context.allocator)
	if json_error != nil {
		return
	}
	expected, parse_error := json.parse(text, .JSON5, true)
	if !testing.expect_value(t, parse_error, json.Error.None) {
		return
	}
	m, error := resource.read_model(data)
	if !testing.expectf(t, error == "", "%s: %s", file, error) {
		return
	}
	testing.expect_value(t, m.name, json_member(expected, "name").(json.String))

	bones := json_items(json_member(expected, "bones"))
	if !testing.expect_value(t, len(m.bones), len(bones)) {
		return
	}
	for b, i in m.bones {
		e := bones[i]
		testing.expect_value(t, b.name, json_member(e, "name").(json.String))
		parent := b.parent >= 0 ? m.bones[b.parent].name : ""
		testing.expect_value(t, parent, json_member(e, "parent").(json.String))
		p := json_items(json_member(e, "position"))
		q := json_items(json_member(e, "rotation"))
		for k in 0 ..< 3 {
			testing.expectf(t, close_to(b.position[k], json_number(p[k]), 1e-6), "%s position", b.name)
		}
		r := [4]f32{b.rotation.x, b.rotation.y, b.rotation.z, b.rotation.w}
		for k in 0 ..< 4 {
			testing.expectf(t, close_to(r[k], json_number(q[k]), 1e-6), "%s rotation", b.name)
		}
	}

	attachments := json_items(json_member(expected, "attachments"))
	if testing.expect_value(t, len(m.attachments), len(attachments)) {
		for a, i in m.attachments {
			testing.expect_value(t, a.name, json_member(attachments[i], "name").(json.String))
			testing.expect_value(t, a.ignore_rotation, json_member(attachments[i], "ignore_rotation").(json.Boolean))
			influences := json_items(json_member(attachments[i], "influences"))
			if testing.expect_value(t, len(a.influences), len(influences)) {
				for inf, k in a.influences {
					testing.expect_value(t, inf.bone, json_member(influences[k], "bone").(json.String))
					offset := json_items(json_member(influences[k], "offset"))
					for c in 0 ..< 3 {
						testing.expect(t, close_to(inf.offset[c], json_number(offset[c]), 1e-5))
					}
				}
			}
		}
	}
	flex := json_items(json_member(expected, "flex"))
	if testing.expect_value(t, len(m.flex), len(flex)) {
		for f, i in m.flex {
			testing.expect_value(t, f, flex[i].(json.String))
		}
	}

	animations := json_items(json_member(expected, "animations"))
	if !testing.expect_value(t, len(m.animations), len(animations)) {
		return
	}
	decoded_clips := 0
	for a, i in m.animations {
		e := animations[i]
		testing.expect_value(t, a.name, json_member(e, "name").(json.String))
		testing.expect(t, close_to(a.fps, json_number(json_member(e, "fps")), 1e-4))
		testing.expect_value(t, f64(a.frames), json_number(json_member(e, "frames")))
		testing.expect_value(t, a.looping, json_member(e, "looping").(json.Boolean))
		testing.expect_value(t, a.delta, json_member(e, "delta").(json.Boolean))
		testing.expect_value(t, a.hidden, json_member(e, "hidden").(json.Boolean))
		testing.expect_value(t, f64(len(a.movements)), json_number(json_member(e, "movements")))
		events := json_items(json_member(e, "events"))
		if testing.expect_value(t, len(a.events), len(events)) {
			for ev, k in a.events {
				testing.expect_value(t, fmt.tprintf("%s@%d", ev.name, ev.frame), events[k].(json.String))
			}
		}
		decoded := json_items(json_member(e, "decoded"))
		if len(decoded) == 0 {
			continue
		}
		decoded_clips += 1
		testing.expect_value(t, len(decoded), a.frames)
		frame := resource.frame_make(m.bones, len(m.flex))
		worst: f64
		for f in 0 ..< min(len(decoded), a.frames) {
			resource.frame_clear(&frame, m.bones)
			resource.decode_frame(a, f, &frame)
			p := json_items(json_member(decoded[f], "p"))
			q := json_items(json_member(decoded[f], "q"))
			for b in 0 ..< len(m.bones) {
				pb := json_items(p[b])
				qb := json_items(q[b])
				for c in 0 ..< 3 {
					worst = max(worst, abs(f64(frame.positions[b][c]) - json_number(pb[c])))
				}
				r := [4]f32{frame.rotations[b].x, frame.rotations[b].y, frame.rotations[b].z, frame.rotations[b].w}
				for c in 0 ..< 4 {
					worst = max(worst, abs(f64(r[c]) - json_number(qb[c])))
				}
			}
		}
		testing.expectf(t, worst < 1e-5, "%s: decoded frames differ by %v", a.name, worst)
		motion := json_items(json_member(e, "motion"))
		for f in 0 ..< len(motion) {
			position, angle := resource.movement_at(a, f32(f) / max(a.fps, 1))
			m4 := json_items(motion[f])
			for c in 0 ..< 3 {
				testing.expectf(t, close_to(position[c], json_number(m4[c]), 1e-3), "%s motion %d", a.name, f)
			}
			testing.expectf(t, close_to(angle, json_number(m4[3]), 1e-3), "%s motion angle %d", a.name, f)
		}
	}
	testing.expect(t, decoded_clips > 0)
	// The recovered ModelDoc equals the library's, but for the mesh, body
	// group, physics and hitbox lists toolgun leaves out (Smart Port takes
	// those from the target).
	recovered := resource.recover_model(&m)
	mine, mine_error := kv3.parse_document(kv3.write_document(recovered.vmdl, .Six_Decimals))
	testing.expect_value(t, mine_error, "")
	theirs, theirs_error := kv3.parse_document(json_member(expected, "vmdl").(json.String))
	testing.expect_value(t, theirs_error, "")
	nodes := kv3.member(kv3.member(&theirs.root, "rootNode"), "children")
	#reverse for &node, i in nodes.items {
		switch kv3.text_of(&node, "_class") {
		case "RenderMeshList", "BodyGroupList", "MaterialGroupList", "PhysicsShapeList", "HitboxSetList":
			ordered_remove(&nodes.items, i)
		}
	}
	difference := first_difference(&mine.root, &theirs.root, "")
	testing.expectf(t, difference == "", "%s recovers differently at %s", file, difference)
	testing.expect_value(t, mine.header, theirs.header)
}

// Where two trees first differ, as a path; "" when they agree (doubles to
// 1e-4: the library rounds its float32 values before writing six decimals).
first_difference :: proc(a, b: ^kv3.Node, path: string) -> string {
	if a.kind != b.kind {
		return fmt.tprintf("%s (%v / %v)", path, a.kind, b.kind)
	}
	#partial switch a.kind {
	case .Object:
		if len(a.members) != len(b.members) {
			return fmt.tprintf("%s: %d / %d members", path, len(a.members), len(b.members))
		}
		for i in 0 ..< len(a.members) {
			if a.members[i].key != b.members[i].key {
				return fmt.tprintf("%s: key %s / %s", path, a.members[i].key, b.members[i].key)
			}
			if d := first_difference(&a.members[i].value, &b.members[i].value, fmt.tprintf("%s.%s", path, a.members[i].key)); d != "" {
				return d
			}
		}
	case .Array:
		if len(a.items) != len(b.items) {
			return fmt.tprintf("%s: %d / %d items", path, len(a.items), len(b.items))
		}
		for i in 0 ..< len(a.items) {
			if d := first_difference(&a.items[i], &b.items[i], fmt.tprintf("%s[%d]", path, i)); d != "" {
				return d
			}
		}
	case .Double:
		if abs(a.double - b.double) > 1e-4 {
			return fmt.tprintf("%s: %v / %v", path, a.double, b.double)
		}
	case:
		if !kv3.deep_equal(a, b) {
			return fmt.tprintf("%s: %v / %v", path, a.kind, a.text)
		}
	}
	return ""
}

@(test)
smartport_decodes_the_citizen_as_the_library_does :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	assets := citizen_assets()
	if assets == "" || !os.exists(SMARTPORT_REFERENCE + "citizen.json") {
		return
	}
	compare_model(t, join(assets, "models/citizen/citizen.vmdl_c"), SMARTPORT_REFERENCE + "citizen.json")
	compare_model(t, join(assets, "models/citizen_human/human.vmdl_c"), SMARTPORT_REFERENCE + "human.json")
}

// Compiled graphs, AnimGraph2 skeletons, clips and graphs decode to the same
// tree the library writes as text.
@(test)
smartport_decodes_compiled_data_as_the_library_does :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	assets := citizen_assets()
	if assets == "" || !os.exists(SMARTPORT_REFERENCE + "citizen.vanmgrph.txt") {
		return
	}
	cases := [][2]string {
		{"models/citizen/citizen.vanmgrph_c", "citizen.vanmgrph.txt"},
		{"models/citizen_human/animgraphs/human.skel_c", "human.skel.txt"},
		{"models/citizen_human/animations/clips/aim.anim_c", "aim.anim.txt"},
		{"models/citizen_human/animgraphs/human.ag_c", "human.ag.txt"},
	}
	for c in cases {
		data, read_error := os.read_entire_file(join(assets, c[0]), context.allocator)
		if !testing.expect_value(t, read_error, nil) {
			continue
		}
		r, error := resource.read(data)
		if !testing.expectf(t, error == "", "%s: %s", c[0], error) {
			continue
		}
		text, text_error := resource.data_text(r)
		if !testing.expectf(t, text_error == "", "%s: %s", c[0], text_error) {
			continue
		}
		mine, mine_error := kv3.parse_document(text)
		testing.expectf(t, mine_error == "", "%s: %s", c[0], mine_error)
		theirs, theirs_error := kv3.parse_document(read_text(join(SMARTPORT_REFERENCE, c[1])))
		testing.expectf(t, theirs_error == "", "%s reference: %s", c[1], theirs_error)
		testing.expectf(t, kv3.deep_equal(&mine.root, &theirs.root), "%s decodes differently", c[0])
		testing.expect_value(t, mine.header, theirs.header)
	}
}

// KV3 text survives a write and a read; types (int, double), flags and
// blobs are kept.
@(test)
kv3_tree_round_trips :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	text := kv3.HEADER_GENERIC + `
{
	a = 1
	b = 1.0
	c = resource_name:"models/x.vmdl"
	d = #[ 00 FF 10 ]
	e = [ 0.00001, -2.5, 3 ]
	f = [ { g = "x\"y" }, ]
	h = """
two
lines
"""
}`
	doc, error := kv3.parse_document(text)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, kv3.member(&doc.root, "a").kind, kv3.Kind.Int)
	testing.expect_value(t, kv3.member(&doc.root, "b").kind, kv3.Kind.Double)
	testing.expect_value(t, kv3.member(&doc.root, "c").flag, kv3.Flag.Resource_Name)
	testing.expect_value(t, len(kv3.member(&doc.root, "d").blob), 3)
	testing.expect_value(t, kv3.text_of(&doc.root, "h"), "two\nlines")
	written := kv3.write_document(doc)
	testing.expect(t, !contains(written, "E-") && !contains(written, "e-"))
	again, again_error := kv3.parse_document(written)
	testing.expect_value(t, again_error, "")
	testing.expect(t, kv3.deep_equal(&doc.root, &again.root))
	testing.expect_value(t, kv3.member(&again.root, "c").flag, kv3.Flag.Resource_Name)
}

@(private = "file")
contains :: proc(s, sub: string) -> bool {
	for i := 0; i + len(sub) <= len(s); i += 1 {
		if s[i:][:len(sub)] == sub {
			return true
		}
	}
	return false
}

// A chained LZ4 frame reaches back into the frame before it.
@(test)
lz4_matches_reach_into_earlier_frames :: proc(t: ^testing.T) {
	out: [16]byte
	// "abcd" as literals.
	n, ok := lz4.decode([]byte{0x40, 'a', 'b', 'c', 'd'}, out[:4])
	testing.expect(t, ok && n == 4)
	// No literals, a match of 8 at distance 4: "abcdabcd".
	n, ok = lz4.decode([]byte{0x04, 0x04, 0x00, 0x00}, out[:12], 4)
	testing.expect(t, ok)
	testing.expect_value(t, n, 8)
	testing.expect_value(t, string(out[:12]), "abcdabcdabcd")
}
