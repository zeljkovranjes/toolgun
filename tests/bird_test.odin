package tests

import "core:fmt"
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
import "../src/usecases"

// A wading bird of ellipsoids, in centimetres: a level body, a bent neck, a skull
// with a long beak, a short tail, and legs that go forward to the knee and back to
// the hock.
@(private = "file")
KNEE :: [3]f32{15, 92, 9}
@(private = "file")
HOCK :: [3]f32{15, 47, -12}
@(private = "file")
SKULL :: [3]f32{0, 206, 50}

@(private = "file")
wader :: proc() -> ^domain.Rig_Character {
	parts := make([dynamic][2][3]f32)
	rod :: proc(parts: ^[dynamic][2][3]f32, from, to: [3]f32, thick: f32) {
		steps := int(linalg.length(to - from) / (thick * .5)) + 1
		for k in 0 ..= steps {
			append(parts, [2][3]f32{linalg.lerp(from, to, f32(k) / f32(steps)), thick})
		}
	}
	append(&parts, [2][3]f32{{0, 128, -4}, {21, 22, 46}})
	rod(&parts, {0, 138, 32}, {0, 164, 54}, 7)
	rod(&parts, {0, 164, 54}, {0, 198, 46}, 6)
	append(&parts, [2][3]f32{SKULL, {10, 10, 13}})
	rod(&parts, {0, 205, 60}, {0, 198, 104}, 3)
	append(&parts, [2][3]f32{{0, 132, -68}, {10, 4, 30}})
	for side in ([2]f32{1, -1}) {
		out := [3]f32{side, 1, 1}
		rod(&parts, [3]f32{13, 118, -4} * out, KNEE * out, 8)
		rod(&parts, KNEE * out, HOCK * out, 5)
		rod(&parts, HOCK * out, [3]f32{15, 6, -4} * out, 4)
		append(&parts, [2][3]f32{[3]f32{15, 3, 8} * out, {7, 3, 20}})
	}
	return character_of(parts[:])
}

@(private = "file")
wader_rig :: proc(t: ^testing.T, kind: domain.Creature_Kind) -> ^domain.Rig_Wizard {
	c := wader()
	domain.rig_creature_orient(c, kind, .Auto)
	w := domain.rig_wizard_make(nil)
	testing.expect_value(t, domain.rig_creature_detect(w, c, kind), "")
	return w
}

// Its shape alone says that it is a bird, its legs bend where the mesh does, its
// head is in the skull and not in the beak, and its tail goes one way.
@(test)
bird_on_two_legs_bends_where_its_mesh_does :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for kind in ([2]domain.Creature_Kind{.Auto, .Bird}) {
		w := wader_rig(t, kind)
		if !testing.expect_value(t, w.creature, domain.Creature_Kind.Bird) {
			return
		}
		at :: proc(w: ^domain.Rig_Wizard, name: string) -> [3]f32 {
			p, _ := domain.rig_anatomy_find(w.anatomy, name)
			return p.position
		}
		near :: proc(t: ^testing.T, w: ^domain.Rig_Wizard, name: string, want: [3]f32, within: f32) {
			testing.expectf(t, domain.rig_anatomy_has(w.anatomy, name) && linalg.length(at(w, name) - want) < within, "%s is at %v, not near %v", name, at(w, name), want)
		}
		near(t, w, "head", SKULL, 14)
		for side, k in ([2]string{"L", "R"}) {
			out := [3]f32{k == 0 ? 1 : -1, 1, 1}
			near(t, w, fmt.tprintf("shin_%s", side), KNEE * out, 9)
			near(t, w, fmt.tprintf("hock_%s", side), HOCK * out, 9)
			near(t, w, fmt.tprintf("foot_%s", side), [3]f32{15, 7, -3} * out, 9)
			testing.expect(t, at(w, fmt.tprintf("toe_%s", side)).z > at(w, fmt.tprintf("foot_%s", side)).z + 4)
		}
		last := at(w, "pelvis")
		tails := 0
		for b in w.creature_bones {
			if strings.has_prefix(b.name, "tail") {
				testing.expectf(t, b.position.z < last.z, "%s turns back: %v after %v", b.name, b.position, last)
				last = b.position
				tails += 1
			}
		}
		testing.expect(t, tails > 0 && last.z < -50)
	}
}

// A bone goes between a bone and its child, and nothing else in the tree moves.
@(test)
creature_bone_goes_between_two :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	w := wader_rig(t, .Bird)
	parents :: proc(w: ^domain.Rig_Wizard) -> map[string]string {
		out := make(map[string]string)
		for b in w.creature_bones {
			out[b.name] = b.parent >= 0 ? w.creature_bones[b.parent].name : ""
		}
		return out
	}
	before := parents(w)
	_, error := domain.rig_creature_insert_bone(w, "shin_L", "toe_L", "extra")
	testing.expectf(t, error != "" && len(w.creature_bones) == len(before), "a bone went between two that are not joined: %s", error)
	_, error = domain.rig_creature_insert_bone(w, "shin_L", "hock_L", "extra")
	testing.expect_value(t, error, "")
	after := parents(w)
	testing.expect_value(t, len(after), len(before) + 1)
	for name, parent in after {
		switch name {
		case "extra":
			testing.expect_value(t, parent, "shin_L")
		case "hock_L":
			testing.expect_value(t, parent, "extra")
		case:
			testing.expectf(t, before[name] == parent, "%s hangs from %s, not %s", name, parent, before[name])
		}
	}
	from, _ := domain.rig_anatomy_find(w.anatomy, "shin_L")
	to, _ := domain.rig_anatomy_find(w.anatomy, "hock_L")
	middle, _ := domain.rig_anatomy_find(w.anatomy, "extra")
	testing.expect(t, linalg.length(middle.position - (from.position + to.position) / 2) < .01)
}

// A body of boxes on named bones, Z up in inches: two legs, a neck of three bones
// as long as asked, and arms or wings.
@(private = "file")
standing_body :: proc(neck: f32, limb: [2]string) -> (skeleton: domain.Skeleton, mesh: domain.Mesh) {
	bones := make([dynamic]domain.Bone)
	places := make([dynamic][3]f32)
	positions := make([dynamic][3]f32)
	joints := make([dynamic][4]u16)
	weights := make([dynamic][4]f32)
	indices := make([dynamic]u32)
	Out :: struct {
		bones:     ^[dynamic]domain.Bone,
		places, positions: ^[dynamic][3]f32,
		joints:    ^[dynamic][4]u16,
		weights:   ^[dynamic][4]f32,
		indices:   ^[dynamic]u32,
	}
	out := Out{&bones, &places, &positions, &joints, &weights, &indices}
	// A bone and its skin: a box from it to where it ends.
	add :: proc(out: Out, name: string, parent: int, at, end: [3]f32, thick: f32) -> int {
		append(out.bones, domain.Bone{name = name, parent = parent, rest = {parent >= 0 ? at - out.places[parent] : at, 1, {1, 1, 1}}})
		append(out.places, at)
		id := len(out.bones) - 1
		low, high := linalg.min(at, end) - thick, linalg.max(at, end) + thick
		first := u32(len(out.positions))
		for corner in 0 ..< 8 {
			append(out.positions, [3]f32{corner & 1 != 0 ? high.x : low.x, corner & 2 != 0 ? high.y : low.y, corner & 4 != 0 ? high.z : low.z})
			append(out.joints, [4]u16{u16(id), 0, 0, 0})
			append(out.weights, [4]f32{1, 0, 0, 0})
		}
		for face in ([12][3]u32{{0, 2, 1}, {1, 2, 3}, {4, 5, 6}, {5, 7, 6}, {0, 1, 4}, {1, 5, 4}, {2, 6, 3}, {3, 6, 7}, {0, 4, 2}, {2, 4, 6}, {1, 3, 5}, {3, 7, 5}}) {
			append(out.indices, first + face.x, first + face.y, first + face.z)
		}
		return id
	}
	pelvis := add(out, "pelvis", -1, {0, 0, 38}, {0, 0, 42}, 5)
	spine := add(out, "spine_01", pelvis, {0, 0, 44}, {0, 0, 48}, 5)
	chest := add(out, "chest", spine, {0, 0, 50}, {0, 0, 56}, 5)
	parent := chest
	for k in 0 ..< 3 {
		at := [3]f32{0, 0, 60 + neck * f32(k) / 3}
		parent = add(out, fmt.aprintf("neck_%02d", k + 1), parent, at, at + {0, 0, neck / 3}, 1.5)
	}
	add(out, "head", parent, {0, 0, 60 + neck}, {3, 0, 65 + neck}, 3)
	for side in ([2]f32{1, -1}) {
		tag := side > 0 ? "L" : "R"
		thigh := add(out, fmt.aprintf("thigh_%s", tag), pelvis, {0, side * 4, 36}, {1, side * 4, 20}, 2)
		shin := add(out, fmt.aprintf("calf_%s", tag), thigh, {1, side * 4, 19}, {0, side * 4, 4}, 1.5)
		add(out, fmt.aprintf("foot_%s", tag), shin, {0, side * 4, 3}, {6, side * 4, 2}, 1.5)
		upper := add(out, fmt.aprintf("%s_%s", limb[0], tag), chest, {0, side * 7, 56}, {0, side * 16, 54}, 1.5)
		lower := add(out, fmt.aprintf("%s_%s", limb[1], tag), upper, {0, side * 17, 54}, {0, side * 27, 52}, 1.5)
		add(out, fmt.aprintf("hand_%s", tag), lower, {0, side * 28, 52}, {0, side * 32, 52}, 1)
	}
	mesh = {positions = positions[:], joints = joints[:], weights = weights[:], indices = indices[:], normals = make([][3]f32, len(positions)), parts = make([]domain.Mesh_Part, 1)}
	slice.fill(mesh.normals, [3]f32{0, 0, 1})
	mesh.parts[0].count = len(indices)
	return {bones = bones[:], up_axis = .Z, unit_meters = domain.INCH_METERS}, mesh
}

// A dead long neck hangs: each of its bones has a body, joined to the one before,
// whoever's neck it is. A bird is no person for holding its head up, and a person
// keeps the neck s&box gives it.
@(test)
ragdoll_long_necks_hang :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct {
		limb:     [2]string,
		neck:     f32,
		humanoid: bool,
		bodies:   int,
	}
	for c in ([3]Case{{{"wing_01", "wing_02"}, 30, false, 3}, {{"upperarm", "lowerarm"}, 30, true, 3}, {{"upperarm", "lowerarm"}, 4, true, 0}}) {
		skeleton, mesh := standing_body(c.neck, c.limb)
		mapping, _ := domain.detect_mapping(skeleton, nil)
		ragdoll, error := domain.ragdoll_build(skeleton, {mesh}, mapping, domain.ragdoll_reference_default(), {}, domain.INCH_METERS)
		testing.expect_value(t, error, "")
		testing.expectf(t, ragdoll.humanoid == c.humanoid, "%v: a person %v", c, ragdoll.humanoid)
		swing: f32
		hung := 0
		for j in ragdoll.joints {
			child, parent := ragdoll.bodies[j.child], ragdoll.bodies[j.parent]
			if child.part == .Neck {
				swing += j.swing
				hung += 1
				testing.expectf(t, j.kind == .Cone && (parent.name == "chest" || parent.part == .Neck), "%v: %s hangs from %s as %v", c, child.name, parent.name, j.kind)
			}
			if child.part == .Head && c.bodies > 0 {
				testing.expectf(t, parent.part == .Neck, "%v: the head hangs from %s", c, parent.name)
			}
		}
		testing.expectf(t, hung == c.bodies, "%v: %d bodies in the neck", c, hung)
		testing.expectf(t, hung == 0 || swing >= 90, "%v: its neck bends by %v", c, swing)
	}
}

// However often a model is worked on, every copy of it stays, also those of a
// clock that was ahead.
@(test)
backups_are_never_taken_away :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	root := temp_folder(t)
	defer os.remove_all(root)
	skeleton, mesh := standing_body(30, {"wing_01", "wing_02"})
	put_file(t, join(root, "game.sbproj"), "{}")
	model := join(root, "Assets", "models", "wader.vmdl")
	put_file(t, join(root, "Assets", "models", "wader.dmx"), string(dmx.write_model(skeleton, {mesh}, {"skin"}, "wader", .Text)))
	put_file(t, model, `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc29:version{3cec427c-1b0e-4d48-a90a-0436f33a6041} -->
{
	rootNode = 
	{
		_class = "RootNode"
		children = 
		[
			{
				_class = "RenderMeshList"
				children = 
				[
					{
						_class = "RenderMeshFile"
						name = "body"
						filename = "models/wader.dmx"
						import_scale = 1.0
					},
				]
			},
		]
		base_model_name = ""
	}
}
`)
	// One that only looks like a copy is somebody's own.
	own := join(root, "Assets", "models", "wader.vmdl.before-the-fight.bak")
	put_file(t, own, "mine")
	ahead := [3]string{"29990101-000000", "29990101-000001", "29990101-000002"}
	for stamp in ahead {
		put_file(t, join(root, "Assets", "models", strings.concatenate({"wader.vmdl.", stamp, ".bak"})), stamp)
	}
	texts := make([dynamic]string)
	for k in 0 ..< 7 {
		append(&texts, read_text(model))
		session, open_error := usecases.ragdoll_open(s, model, "")
		testing.expect_value(t, open_error, "")
		ragdoll, _, fit_error := usecases.ragdoll_fit(session, {total_mass = 50 + f32(k)})
		testing.expect_value(t, fit_error, "")
		_, error := usecases.ragdoll_write(s, session, ragdoll, {}, "")
		testing.expect_value(t, error, "")
	}
	kept := make([dynamic]string)
	files, _ := filepath.glob(join(root, "Assets", "models", "wader.vmdl.*.bak"), context.allocator)
	for file in files {
		if file != own {
			append(&kept, read_text(file))
		}
	}
	testing.expect_value(t, len(kept), len(texts) + len(ahead))
	for text, k in texts {
		testing.expectf(t, slice.contains(kept[:], text), "the copy made before run %d is gone", k + 1)
	}
	for stamp in ahead {
		testing.expectf(t, slice.contains(kept[:], stamp), "the copy of %s is gone", stamp)
	}
	testing.expect_value(t, read_text(own), "mine")
}
