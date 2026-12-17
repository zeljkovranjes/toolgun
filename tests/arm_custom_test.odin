package tests

// The Arm Retargeter on content s&box does not ship (fixtures in
// /tmp/toolgun-fixtures/armret/custom, sources in armret/SOURCES.md):
// bitkiln's PSX pistol, a gun animated on its own FPS arms (an FBX turned for
// Unity, its origin the eye, the gun a mesh of its own beside the arms), and
// Drillimpact's PSX arms, FPS arms with their own skeleton in metres whose
// upper arm is 8 cm longer than the forearm.

import "core:encoding/json"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

@(private = "file")
PISTOL :: "/tmp/toolgun-fixtures/armret/custom/bitkiln_pistol/pistol.fbx"
@(private = "file")
PSX_ARMS :: "/tmp/toolgun-fixtures/armret/custom/drillimpact_arms/arms_rig.fbx"
@(private = "file")
MP5 :: "/tmp/toolgun-fixtures/armret/mp5_bind/Assets/weapons/mp5/v_mp5.vmdl"
@(private = "file")
WRAD_ARMS :: "/tmp/toolgun-fixtures/armret/custom/wrad_arms/arms.fbx"
@(private = "file")
PARA_ARMS :: "/tmp/toolgun-fixtures/armret/custom/para_arms/fps_arms_rig.fbx"
@(private = "file")
FANIX_ARMS :: "/tmp/toolgun-fixtures/armret/custom/fanix_arms/PSX_FPS_Unarmed.fbx"

// A clip of a source baked onto a target with the default options.
@(private = "file")
custom_bake :: proc(t: ^testing.T, source_path, target_path, clip_name: string) -> (source: usecases.Arm_Source, target: usecases.Arm_Target, baked: usecases.Arm_Baked, ok: bool) {
	s := adapters.os_services()
	e, target_error: string
	source, e = usecases.arm_open_source(s, source_path)
	target, target_error = usecases.arm_open_target(s, target_path)
	if !testing.expect_value(t, e, "") || !testing.expect_value(t, target_error, "") {
		return
	}
	clip := -1
	for c, i in source.clips {
		if c.name == clip_name {
			clip = i
		}
	}
	profile, calibrate_error := usecases.arm_calibrate(source, target)
	if !testing.expectf(t, clip >= 0, "no clip %s", clip_name) || !testing.expect_value(t, calibrate_error, "") {
		return
	}
	bake_error: string
	baked, bake_error = usecases.arm_bake(s, source, clip, target, &profile, usecases.arm_default_request().motion)
	ok = testing.expect_value(t, bake_error, "")
	return
}

// The elbow's inner angle in degrees, the wrist given as a position.
@(private = "file")
elbow_fold :: proc(world: []domain.Arm_XForm, h: domain.Hand_Rig, wrist: [3]f32) -> f32 {
	elbow := world[h.forearm].pos
	return domain.arm_angle_between(world[h.upper_arm].pos - elbow, wrist - elbow) * 180 / math.PI
}

// A rotation's twist about an axis, in degrees.
@(private = "file")
twist_about :: proc(q: quaternion128, axis: [3]f32) -> f32 {
	_, t := domain.arm_swing_twist(q, axis)
	angle := 2 * math.atan2(domain.arm_dot({t.x, t.y, t.z}, axis), t.w)
	if angle > math.PI {
		angle -= 2 * math.PI
	} else if angle < -math.PI {
		angle += 2 * math.PI
	}
	return angle * 180 / math.PI
}

// A child bone's twist about the forearm against where the forearm's rest
// relation carries it.
@(private = "file")
twist_on_forearm :: proc(rig: domain.Arm_Skeleton, world: []domain.Arm_XForm, forearm, bone: int, axis: [3]f32) -> f32 {
	relaxed := domain.arm_normalize_q(world[forearm].rot * domain.arm_conj(rig.rest_world[forearm].rot) * rig.rest_world[bone].rot)
	return twist_about(domain.arm_normalize_q(world[bone].rot * domain.arm_conj(relaxed)), axis)
}

// A viewmodel made to hang under the camera has its eye at its origin, its
// shoulders below: the weapon space goes there, not above the shoulders,
// which put the gun 13 cm behind and below where the pistol was held.
@(test)
arm_viewmodel_file_sees_from_its_origin :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	source, e := usecases.arm_open_source(adapters.os_services(), PISTOL)
	if !testing.expect_value(t, e, "") {
		return
	}
	right, found := domain.hand_of(source.mapping, .Right)
	if !testing.expect(t, found) {
		return
	}
	shoulder := source.rig.rest_world[right.upper_arm].pos
	testing.expectf(t, shoulder.z < -20, "the right shoulder sits at %v, not below the eye", shoulder)
	eye := domain.source_eye({source.rig, source.mapping, source.axes, source.is_model})
	testing.expectf(t, domain.arm_length(eye) < 0.01, "the eye is at %v, not the origin", eye)
}

// The pistol converted onto the PSX arms is a weapon: an owner rendering the
// gun alone (not the pistol's own arms), playing a generated graph with the
// pack's Draw as the deploy, seen from the file's origin.
@(test)
arm_custom_gun_becomes_a_weapon_on_custom_arms :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	assets := join(folder, "Assets")
	_ = os.make_directory_all(assets)
	s := adapters.os_services()
	request := usecases.arm_default_request()
	request.target = PSX_ARMS
	request.assets = assets
	request.output_model = "models/custom/pistol_psx.vmdl"
	request.sources = {{path = PISTOL}}
	result, failure := usecases.arm_convert(s, request)
	if !testing.expectf(t, failure.code == "", "%v", failure.message) || !testing.expect_value(t, len(result.bundles), 1) {
		return
	}
	b := result.bundles[0]
	testing.expect_value(t, b.kind, usecases.Arm_Bundle_Kind.Generated_Graph)
	for action in ([]string{"Idle", "Fire", "Reload", "ReloadEmpty", "Deploy", "Holster"}) {
		testing.expectf(t, slice.contains(b.actions, action), "no %s in %v", action, b.actions)
	}
	testing.expectf(t, domain.arm_length(b.view_origin) < 0.01, "view origin %v", b.view_origin)
	owner := read_text(join(assets, b.model))
	mesh := b.model[:strings.last_index_byte(b.model, '/')]
	testing.expectf(t, strings.contains(owner, strings.concatenate({mesh, "/weapon_mesh.dmx"})), "the owner renders no weapon mesh:\n%s", owner)

	// The gun's vertices only, each on a bone of the gun.
	pistol, e := usecases.retarget_open(s, PISTOL, images = false)
	written, written_error := usecases.retarget_open(s, join(assets, mesh, "weapon_mesh.dmx"), images = false)
	if !testing.expect_value(t, e, "") || !testing.expect_value(t, written_error, "") {
		return
	}
	gun := -1
	for m, i in pistol.meshes {
		if m.name == "Pistol" {
			gun = i
		}
	}
	if !testing.expect(t, gun >= 0) {
		return
	}
	vertices := 0
	for m in written.meshes {
		vertices += len(m.positions)
		for joints, v in m.joints {
			for j, k in joints {
				if m.weights[v][k] > 0 {
					name := written.skeleton.bones[j].name
					testing.expectf(t, slice.contains([]string{"Weapon", "Slide", "Mag", "Trigger", "Hammer", "Muzzle", "Eject"}, name), "a weapon vertex on %s", name)
				}
			}
		}
	}
	testing.expect_value(t, vertices, len(pistol.meshes[gun].positions))
}

// The MP5 onto the PSX arms. Its holster brings the right grip within 8 cm
// of the shoulder, nearer than the PSX arm can fold (its upper arm 32 cm, its
// forearm 24): the shoulder goes where the MP5's own is against the grip,
// neither segment stretching (it also follows the grip down as the gun
// leaves the view).
@(test)
arm_custom_arms_reach_a_grip_at_the_shoulder :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	source, e := usecases.arm_open_source(s, MP5)
	target, target_error := usecases.arm_open_target(s, PSX_ARMS)
	if !testing.expect_value(t, e, "") || !testing.expect_value(t, target_error, "") {
		return
	}
	clip := -1
	for c, i in source.clips {
		if c.name == "Holster_Slide" {
			clip = i
		}
	}
	profile, calibrate_error := usecases.arm_calibrate(source, target)
	if !testing.expect(t, clip >= 0) || !testing.expect_value(t, calibrate_error, "") {
		return
	}
	baked, bake_error := usecases.arm_bake(s, source, clip, target, &profile, usecases.arm_default_request().motion)
	if !testing.expect_value(t, bake_error, "") {
		return
	}
	rig := target.rig
	// Each upper arm and forearm points along its X, as s&box's arms do:
	// the MP5 graph's two-bone IK twisted the Blender bones (along +Y) through
	// their sleeves.
	for h in target.mapping.hands {
		for child in ([]int{h.forearm, h.wrist}) {
			along := domain.arm_normalize(rig.bones[child].rest.pos)
			testing.expectf(t, along.x > 0.999, "%s lies along %v of its parent", rig.bones[child].name, along)
		}
	}
	n := len(rig.bones)
	for f in 0 ..< baked.baked.frames {
		locals := baked.baked.locals[f * n:(f + 1) * n]
		for h in target.mapping.hands {
			for bone in ([]int{h.forearm, h.wrist}) {
				testing.expectf(t, math.abs(domain.arm_length(locals[bone].pos) - domain.arm_length(rig.bones[bone].rest.pos)) < 0.01, "frame %d: %s stretched", f, rig.bones[bone].name)
			}
		}
	}
}

// The elbow folds as the source's does. The pistol pack's shoulders sit
// 27 cm under its eye, the PSX arms' 13 cm: kept where they were, the grip
// came 12 cm nearer the shoulder and folded the elbow to 39 degrees against
// the pack's 61, pinching its skin. s&box's own weapon clips move the
// clavicles back the same way (the USP's right one 24 cm).
@(test)
arm_custom_elbow_folds_as_the_source_does :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	source, target, baked, ok := custom_bake(t, PISTOL, PSX_ARMS, "Idle")
	if !ok {
		return
	}
	nt, ns := len(target.rig.bones), len(source.rig.bones)
	tw := make([]domain.Arm_XForm, nt)
	sw := make([]domain.Arm_XForm, ns)
	for f in 0 ..< baked.baked.frames {
		domain.arm_to_world(target.rig, baked.baked.locals[f * nt:(f + 1) * nt], tw)
		domain.arm_to_world(source.rig, baked.original.locals[f * ns:(f + 1) * ns], sw)
		for h in target.mapping.hands {
			sh, _ := domain.hand_of(source.mapping, h.side)
			folded, wanted := elbow_fold(tw, h, tw[h.wrist].pos), elbow_fold(sw, sh, sw[sh.wrist].pos)
			if !testing.expectf(t, math.abs(folded - wanted) < 4, "frame %d %v: the elbow folds to %.0f degrees, the source's to %.0f", f, h.side, folded, wanted) {
				return
			}
		}
	}
}

// A digit's bend at its middle joint (PIP), in degrees.
@(private = "file")
middle_bend :: proc(world: []domain.Arm_XForm, h: domain.Hand_Rig, role: domain.Digit_Role) -> (bend: f32, ok: bool) {
	for d in h.digits {
		if d.role != role || len(d.segments) < 3 {
			continue
		}
		b, c, e := world[d.segments[0]].pos, world[d.segments[1]].pos, world[d.segments[2]].pos
		return domain.arm_angle_between(c - b, e - c) * 180 / math.PI, true
	}
	return
}

// The fingers bend as the source's do against the palm. The pistol pack's
// hands rest with straight fingers, s&box's FPS arms (and WRAD's and para's)
// with theirs bent 10 to 30 degrees a joint: carried as motion from rest,
// the Human arms' index curled 34 degrees past the pack's around the grip
// and came out through the far side of the gun.
@(test)
arm_custom_fingers_bend_as_the_source_does :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	source, e := usecases.arm_open_source(s, PISTOL)
	if !testing.expect_value(t, e, "") {
		return
	}
	clip := -1
	for c, i in source.clips {
		if c.name == "Reload" {
			clip = i
		}
	}
	human, read := arm_read_json(PARITY + "detect/human_arms.skeleton.json")
	if !testing.expect(t, read && clip >= 0) {
		return
	}
	targets := make([dynamic]usecases.Arm_Target)
	human_rig := parity_skeleton(human["bones"].(json.Array))
	append(&targets, usecases.Arm_Target{path = "human_arms", kind = .Model, rig = human_rig, mapping = domain.detect_hands(human_rig)})
	for path in ([]string{WRAD_ARMS, PARA_ARMS}) {
		target, target_error := usecases.arm_open_target(s, path)
		if !testing.expect_value(t, target_error, "") {
			return
		}
		append(&targets, target)
	}
	for &target in targets {
		profile, calibrate_error := usecases.arm_calibrate(source, target)
		if !testing.expect_value(t, calibrate_error, "") {
			return
		}
		// Without the weapon: its contact pass may straighten a finger the
		// source bends into the gun.
		original, load_error := usecases.arm_load_clip(s, source, clip, 30)
		if !testing.expect_value(t, load_error, "") {
			return
		}
		options, _ := domain.bake_options({source.rig, source.mapping, source.axes, source.is_model}, target.rig, target.mapping, usecases.arm_default_request().motion)
		options.bake_twist_bones = target.kind == .Fbx
		baked, bake_error := domain.bake_clip(&profile, original, options)
		if !testing.expect_value(t, bake_error, "") {
			return
		}
		nt, ns := len(target.rig.bones), len(source.rig.bones)
		tw := make([]domain.Arm_XForm, nt)
		sw := make([]domain.Arm_XForm, ns)
		for f in 0 ..< baked.frames {
			domain.arm_to_world(target.rig, baked.locals[f * nt:(f + 1) * nt], tw)
			domain.arm_to_world(source.rig, original.locals[f * ns:(f + 1) * ns], sw)
			for h in target.mapping.hands {
				sh, _ := domain.hand_of(source.mapping, h.side)
				for role in ([]domain.Digit_Role{.Index, .Middle, .Ring}) {
					bend, has := middle_bend(tw, h, role)
					want, has_source := middle_bend(sw, sh, role)
					if !has || !has_source {
						continue
					}
					if !testing.expectf(t, math.abs(bend - want) < 6, "%s frame %d %v %v: the middle joint bends %.0f degrees, the source's %.0f", filepath.base(target.path), f, h.side, role, bend, want) {
						return
					}
				}
			}
		}
	}
}

// The pistol's Idle and Reload onto the Human arms: the index, resting along
// the frame above the trigger, came out through the gun's left wall in
// every Idle frame. The bake turns each digit out of the weapon, never deeper.
@(test)
arm_custom_fingers_stay_out_of_the_gun :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	source, e := usecases.arm_open_source(s, PISTOL)
	human, read := arm_read_json(PARITY + "detect/human_arms.skeleton.json")
	if !testing.expect_value(t, e, "") || !testing.expect(t, read) {
		return
	}
	rig := parity_skeleton(human["bones"].(json.Array))
	target := usecases.Arm_Target{path = "human_arms", kind = .Model, rig = rig, mapping = domain.detect_hands(rig)}
	profile, calibrate_error := usecases.arm_calibrate(source, target)
	weapon := usecases.arm_weapon_shape(&source)
	if !testing.expect_value(t, calibrate_error, "") || !testing.expect(t, len(weapon.triangles) > 0) {
		return
	}
	for c, i in source.clips {
		if c.name != "Idle" && c.name != "Reload" {
			continue
		}
		clip, load_error := usecases.arm_load_clip(s, source, i, 30)
		if !testing.expect_value(t, load_error, "") {
			return
		}
		options, _ := domain.bake_options({source.rig, source.mapping, source.axes, source.is_model}, target.rig, target.mapping, usecases.arm_default_request().motion)
		contact: domain.Contact_Report
		_, bake_error := domain.bake_clip(&profile, clip, options, weapon = &weapon, contact = &contact)
		testing.expect_value(t, bake_error, "")
		testing.expectf(t, contact.before > 1, "%s: the fingers were %.2f cm into the gun before the pass", c.name, contact.before)
		for d in contact.digits {
			name := rig.bones[d.bone].name
			testing.expectf(t, d.after <= d.before + 0.05, "%s %s: %.2f cm into the gun, %.2f before the pass", c.name, name, d.after, d.before)
			if c.name == "Idle" && strings.contains(name, "index") {
				testing.expectf(t, d.after <= 0.25, "%s %s: %.2f cm into the gun, %.2f before the pass", c.name, name, d.after, d.before)
			}
		}
	}
}

// WRAD's arms (wriks, CC0): shoulder > bicep > forearm > wrist, two forearm
// twist bones nothing drives once imported, an IK target and pole beside the
// arm. The bicep is the upper arm; the elbow stays a hinge however far the
// pistol pack rolls its forearm (125 degrees); the hand carries that twist
// and the twist bones take their share of it along the forearm.
@(test)
arm_custom_wrad_arms_keep_the_elbow_a_hinge :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	_, target, baked, ok := custom_bake(t, PISTOL, WRAD_ARMS, "Idle")
	if !ok {
		return
	}
	rig := target.rig
	right, found := domain.hand_of(target.mapping, .Right)
	if !testing.expect(t, found) || !testing.expect(t, !target.mapping.needs_review) {
		return
	}
	name :: proc(rig: domain.Arm_Skeleton, b: int) -> string {return b >= 0 ? rig.bones[b].name : "-"}
	testing.expect_value(t, name(rig, right.clavicle), "shoulder.r")
	testing.expect_value(t, name(rig, right.upper_arm), "bicep.r")
	testing.expect_value(t, name(rig, right.forearm), "forearm.r")
	testing.expect_value(t, name(rig, right.wrist), "wrist.r")
	twist0, twist1 := -1, -1
	for b, i in rig.bones {
		if b.name == "forearm.Twist0.r" {twist0 = i}
		if b.name == "forearm.Twist1.r" {twist1 = i}
	}
	if !testing.expect(t, twist0 >= 0 && twist1 >= 0) {
		return
	}
	n := len(rig.bones)
	world := make([]domain.Arm_XForm, n)
	turned: f32 = 0
	for f in 0 ..< baked.baked.frames {
		domain.arm_to_world(rig, baked.baked.locals[f * n:(f + 1) * n], world)
		axis := domain.arm_normalize(world[right.wrist].pos - world[right.forearm].pos)
		// The forearm against the hinge: the upper arm's rest relation, swung
		// onto the forearm's direction.
		hinge := domain.arm_normalize_q(world[right.upper_arm].rot * domain.arm_conj(rig.rest_world[right.upper_arm].rot) * rig.rest_world[right.forearm].rot)
		along := domain.arm_rotate(domain.arm_conj(rig.rest_world[right.forearm].rot), rig.rest_world[right.wrist].pos - rig.rest_world[right.forearm].pos)
		hinge = domain.arm_normalize_q(domain.arm_from_to(domain.arm_rotate(hinge, along), axis) * hinge)
		roll := twist_about(domain.arm_normalize_q(world[right.forearm].rot * domain.arm_conj(hinge)), axis)
		hand := twist_on_forearm(rig, world, right.forearm, right.wrist, axis)
		if !testing.expectf(t, math.abs(roll) < 0.5, "frame %d: the forearm rolls %.1f degrees at the elbow", f, roll) {
			return
		}
		// Twist0 spans the forearm's first half, Twist1 its second.
		for share in ([][2]f32{{f32(twist0), 0.25}, {f32(twist1), 0.75}}) {
			got := twist_on_forearm(rig, world, right.forearm, int(share[0]), axis)
			if !testing.expectf(t, math.abs(got - hand * share[1]) < 2, "frame %d: %s twists %.1f degrees of the hand's %.1f", f, rig.bones[int(share[0])].name, got, hand) {
				return
			}
		}
		turned = max(turned, math.abs(hand))
	}
	testing.expectf(t, turned > 30, "the hand twists %.0f degrees at most", turned)
}

// A custom-hands target's rig is its own: none of it lies in temporary
// memory, which the window's jobs free between them. The Drillimpact arms,
// turned to point along X, kept their turned bones there, and the preview
// hung walking parents read from freed memory.
@(test)
arm_custom_target_rig_outlives_temporary_memory :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	backing := make([]byte, 256 << 20)
	temporary: mem.Arena
	mem.arena_init(&temporary, backing)
	target: usecases.Arm_Target
	e: string
	{
		context.temp_allocator = mem.arena_allocator(&temporary)
		target, e = usecases.arm_open_target(adapters.os_services(), PSX_ARMS)
	}
	if !testing.expect_value(t, e, "") || !testing.expect(t, len(target.turns) > 0, "the arms were not turned") {
		return
	}
	slice.fill(backing[:temporary.peak_used], 0xAA)
	for b, i in target.rig.bones {
		if !testing.expectf(t, b.parent >= -1 && b.parent < i, "bone %d's parent reads %d", i, b.parent) {
			break
		}
	}
}

// para's FPS arms (OpenGameArt, CC0): each hand hangs under an IK control
// (hand.R.control), not under its forearm, which ends the arm chain; the
// model faces backwards. The hand moves under its forearm (so a weapon
// graph's IK bends the arm to it), stays at the end of its forearm, and the
// elbow folds as the source's.
@(test)
arm_custom_para_hands_under_ik_controls_stay_on_their_forearms :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	source, target, baked, ok := custom_bake(t, PISTOL, PARA_ARMS, "Reload")
	if !ok {
		return
	}
	rig := target.rig
	testing.expect(t, !target.mapping.needs_review)
	nt, ns := len(rig.bones), len(source.rig.bones)
	tw := make([]domain.Arm_XForm, nt)
	sw := make([]domain.Arm_XForm, ns)
	for h in target.mapping.hands {
		if !testing.expectf(t, h.upper_arm >= 0 && h.forearm >= 0 && h.clavicle >= 0, "%v arm unmapped: %v", h.side, h) {
			return
		}
		testing.expect(t, domain.arm_descends(rig, h.wrist, h.forearm))
	}
	for f in 0 ..< baked.baked.frames {
		domain.arm_to_world(rig, baked.baked.locals[f * nt:(f + 1) * nt], tw)
		domain.arm_to_world(source.rig, baked.original.locals[f * ns:(f + 1) * ns], sw)
		for h in target.mapping.hands {
			sh, _ := domain.hand_of(source.mapping, h.side)
			local := domain.arm_rotate(domain.arm_conj(rig.rest_world[h.forearm].rot), rig.rest_world[h.wrist].pos - rig.rest_world[h.forearm].pos)
			end := tw[h.forearm].pos + domain.arm_rotate(tw[h.forearm].rot, local)
			if !testing.expectf(t, domain.arm_distance(end, tw[h.wrist].pos) < 0.05, "frame %d %v: the hand is %.2f cm off its forearm", f, h.side, domain.arm_distance(end, tw[h.wrist].pos)) {
				return
			}
			folded, wanted := elbow_fold(tw, h, end), elbow_fold(sw, sh, sw[sh.wrist].pos)
			if !testing.expectf(t, math.abs(folded - wanted) < 4, "frame %d %v: the elbow folds to %.0f degrees, the source's to %.0f", f, h.side, folded, wanted) {
				return
			}
		}
	}
}

// Fanix's PSX arms (free sample): the camera is the root, the four fingers
// one mitten (fingers > tips), and item_L, a bone holding a magazine in the
// left hand, sits beside the fingers. The mitten is the middle finger, the
// item no digit, and the MP5 bakes onto the arms with nothing to review.
@(test)
arm_custom_fanix_arms_map_the_mitten_and_skip_the_item :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	_, target, _, ok := custom_bake(t, MP5, FANIX_ARMS, "Holster_Slide")
	if !ok {
		return
	}
	rig := target.rig
	testing.expect(t, !target.mapping.needs_review)
	for h in target.mapping.hands {
		roles := make([dynamic]string)
		for d in h.digits {
			testing.expect(t, d.role != .Extra)
			for b in d.segments {
				testing.expectf(t, rig.bones[b].name != "item_L", "item_L is a segment of the %v", d.role)
			}
			if d.role == .Middle {
				testing.expect_value(t, rig.bones[d.segments[0]].name, h.side == .Left ? "fingers_L" : "fingers_R")
			}
			append(&roles, domain.DIGIT_ROLE_NAMES[d.role])
		}
		testing.expectf(t, slice.contains(roles[:], "Middle") && slice.contains(roles[:], "Index") && slice.contains(roles[:], "Thumb"), "%v digits %v", h.side, roles[:])
	}
}
