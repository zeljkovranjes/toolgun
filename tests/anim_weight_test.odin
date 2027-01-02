package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/presenters"
import "../src/usecases"

@(private = "file")
Part :: struct {
	name:   string,
	parent: int,
	at:     [3]f32,
	// The box of skin round it, from its joint.
	low:    [3]f32,
	high:   [3]f32,
	kilos:  f32,
}

// A person of boxes, in metres, Y up and facing Z, its knees a little bent.
@(private = "file")
PERSON := []Part {
	{"Hips", -1, {0, .95, 0}, {-.16, -.08, -.1}, {.16, .1, .1}, 14},
	{"Spine", 0, {0, 1.1, 0}, {-.15, -.05, -.1}, {.15, .15, .1}, 12},
	{"Chest", 1, {0, 1.25, 0}, {-.17, 0, -.11}, {.17, .25, .11}, 16},
	{"Neck", 2, {0, 1.5, 0}, {-.05, 0, -.05}, {.05, .08, .05}, 1},
	{"Head", 3, {0, 1.58, 0}, {-.08, 0, -.09}, {.08, .24, .1}, 5},
	{"LeftUpLeg", 0, {.15, .9, 0}, {-.07, -.4, -.07}, {.07, 0, .07}, 7},
	{"LeftLeg", 5, {.15, .49, .05}, {-.05, -.4, -.05}, {.05, 0, .05}, 3},
	{"LeftFoot", 6, {.15, .08, 0}, {-.045, -.08, -.07}, {.045, .02, .13}, 1},
	{"LeftToeBase", 7, {.15, .02, .13}, {-.045, -.02, 0}, {.045, .02, .07}, .2},
	{"RightUpLeg", 0, {-.15, .9, 0}, {-.07, -.4, -.07}, {.07, 0, .07}, 7},
	{"RightLeg", 9, {-.15, .49, .05}, {-.05, -.4, -.05}, {.05, 0, .05}, 3},
	{"RightFoot", 10, {-.15, .08, 0}, {-.045, -.08, -.07}, {.045, .02, .13}, 1},
	{"RightToeBase", 11, {-.15, .02, .13}, {-.045, -.02, 0}, {.045, .02, .07}, .2},
	{"LeftArm", 2, {.24, 1.42, 0}, {-.04, -.28, -.04}, {.04, 0, .04}, 2},
	{"LeftForeArm", 13, {.27, 1.14, -.02}, {-.035, -.26, -.035}, {.035, 0, .035}, 1.2},
	{"LeftHand", 14, {.28, .88, 0}, {-.03, -.16, -.04}, {.03, 0, .04}, .4},
	{"RightArm", 2, {-.24, 1.42, 0}, {-.04, -.28, -.04}, {.04, 0, .04}, 2},
	{"RightForeArm", 16, {-.27, 1.14, -.02}, {-.035, -.26, -.035}, {.035, 0, .035}, 1.2},
	{"RightHand", 17, {-.28, .88, 0}, {-.03, -.16, -.04}, {.03, 0, .04}, .4},
}

@(private = "file")
made_body :: proc(parts: []Part, standing: bool) -> domain.Anim_Body {
	bones := make([]domain.Bone, len(parts))
	bodies := make([]domain.Ragdoll_Body, len(parts))
	mesh: domain.Mesh
	positions := make([dynamic][3]f32)
	joints := make([dynamic][4]u16)
	weights := make([dynamic][4]f32)
	for p, i in parts {
		at := p.at - (p.parent >= 0 ? parts[p.parent].at : 0)
		bones[i] = {name = p.name, parent = p.parent, rest = {translation = at, rotation = 1, scale = 1}}
		bodies[i] = {bone = i, name = p.name, mass = p.kilos}
		for c in 0 ..< 8 {
			append(&positions, p.at + [3]f32{c & 1 != 0 ? p.high.x : p.low.x, c & 2 != 0 ? p.high.y : p.low.y, c & 4 != 0 ? p.high.z : p.low.z})
			append(&joints, [4]u16{u16(i), 0, 0, 0})
			append(&weights, [4]f32{1, 0, 0, 0})
		}
	}
	mesh.positions, mesh.joints, mesh.weights = positions[:], joints[:], weights[:]
	skeleton := domain.Skeleton{bones = bones, up_axis = .Y, unit_meters = 1}
	profile := domain.Body_Profile{up = {0, 1, 0}, forward = {0, 0, 1}, left = {1, 0, 0}, height = 1, trunk = {{bones = {0}}}}
	if standing {
		mapping, _ := domain.detect_mapping(skeleton, nil)
		profile = domain.build_profile(skeleton, mapping)
	}
	return domain.anim_body(skeleton, {}, {mesh}, profile, 0, {bodies = bodies}, {})
}

// A clip at 30 frames a second: where the hips are off their rest, and how
// high the right foot is held. Both feet stand where they stand at rest.
@(private = "file")
made_clip :: proc(body: domain.Anim_Body, frames: int, name: string, pose: proc(seconds: f32) -> (hips: [3]f32, lift: f32)) -> domain.Clip {
	n := len(body.skeleton.bones)
	clip := domain.Clip {
		name         = name,
		fps          = 30,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n),
		rotations    = make([]quaternion128, frames * n),
		scales       = make([][3]f32, frames * n),
	}
	local, world, rest := make([]domain.Transform, n), make([]domain.Transform, n), make([]domain.Transform, n)
	for f in 0 ..< frames {
		for bone, i in body.skeleton.bones {
			local[i] = bone.rest
		}
		domain.anim_world(body.skeleton, local, rest)
		hips, lift := pose(f32(f) / 30)
		local[0].translation += hips
		goals: [2]domain.Anim_Goal
		for foot, i in body.feet {
			at := rest[foot.bone].translation
			if at.x < 0 {
				at.y += lift
			}
			goals[i] = {chain = foot.chain, at = at, rotation = 1, pole = {0, 0, 1}}
		}
		domain.anim_hold(body.skeleton, local, world, goals[:len(body.feet)])
		domain.anim_set_frame(&clip, f, local)
	}
	return clip
}

// What the fix may never do, whatever it was given.
@(private = "file")
expect_sound :: proc(t: ^testing.T, body: domain.Anim_Body, take: domain.Anim_Take, result: domain.Anim_Balanced, loc := #caller_location) -> domain.Anim_Take {
	made := domain.anim_take(body, result.clip, take.loops)
	n := len(body.skeleton.bones)
	worst: f32
	for touches, f in result.before.support {
		for touch in touches {
			worst = max(worst, linalg.length(made.world[f * n + touch.bone].translation - take.world[f * n + touch.bone].translation))
		}
	}
	testing.expectf(t, worst < .001 * body.size, "a standing foot moved %.2f mm", domain.anim_mm(body, worst), loc = loc)
	for f in domain.anim_check(body, made) {
		testing.expectf(t, f.kind != .Shake && f.kind != .Jolt && f.kind != .Seam, "%v of %s by %.1f mm at frame %.0f", f.kind, f.part, f.value, f.frame, loc = loc)
	}
	return made
}

@(private = "file")
has :: proc(found: []domain.Anim_Finding, kind: domain.Anim_Kind) -> bool {
	for f in found {
		if f.kind == kind {
			return true
		}
	}
	return false
}

@(private = "file")
made_arena :: proc(arena: ^virtual.Arena) -> (allocator: type_of(context.allocator)) {
	_ = virtual.arena_init_growing(arena)
	return virtual.arena_allocator(arena)
}

@(test)
anim_weight_figure_leaning_past_its_feet_is_found_and_brought_back :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = made_arena(&arena)
	context.temp_allocator = context.allocator
	body := made_body(PERSON, true)
	testing.expect_value(t, len(body.feet), 2)
	upright := domain.anim_take(body, made_clip(body, 60, "upright", proc(s: f32) -> ([3]f32, f32) {
		return {}, 0
	}), false)
	report := domain.anim_weight(body, upright)
	testing.expectf(t, len(report.findings) == 0 && report.lack_p95 < .02, "upright it lacks %.2f", report.lack_p95)
	leaning := domain.anim_take(body, made_clip(body, 60, "leaning", proc(s: f32) -> ([3]f32, f32) {
		return {0, -.08, .33}, 0
	}), false)
	result := domain.anim_balance(body, leaning, nil, {1})
	testing.expectf(t, has(result.before.findings, .Balance), "leaning it lacks %.2f and is not found", result.before.lack_p95)
	testing.expect(t, result.changed)
	testing.expectf(t, len(result.left) == 0 && result.after.lack_p95 < .05, "mended it lacks %.2f", result.after.lack_p95)
	testing.expect(t, result.shift[30].z < -.03)
	_ = expect_sound(t, body, leaning, result)
	// Half of the layer goes half of the way.
	half := domain.anim_balance(body, leaning, nil, {.5})
	testing.expectf(t, abs(half.moved - .5 * result.moved) < .02 * result.moved, "half moves %.3f of %.3f", half.moved, result.moved)
}

@(test)
anim_weight_pose_nothing_could_hold_is_said_and_left :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = made_arena(&arena)
	context.temp_allocator = context.allocator
	body := made_body(PERSON, true)
	take := domain.anim_take(body, made_clip(body, 60, "lying on air", proc(s: f32) -> ([3]f32, f32) {
		return {0, -.4, .65}, 0
	}), false)
	result := domain.anim_balance(body, take, nil, {1})
	testing.expect(t, !result.changed)
	testing.expectf(t, result.given_up == 60, "given up %d, it lacked %.2f and lacks %.2f, pressed %.3f inside, moved %v", result.given_up, result.before.lack_p95, result.after.lack_p95, result.before.inside[30], result.shift[30])
	testing.expect(t, has(result.left, .Balance))
	testing.expect(t, raw_data(result.clip.rotations) == raw_data(take.clip.rotations))
}

// A crate on the ground for half a second, then thrown so that it is down
// again after another 0.8 s; or carried along the same way by nothing.
@(private = "file")
crate :: proc(body: domain.Anim_Body, fall: f32) -> domain.Anim_Take {
	clip := made_clip(body, 40, "crate", proc(s: f32) -> ([3]f32, f32) {
		return {}, 0
	})
	for f in 0 ..< 40 {
		s := clamp(f32(f) / 30 - .5, 0, .8)
		clip.translations[f].y += fall * .5 * s * (.8 - s)
		clip.translations[f].z += 1.5 * s
	}
	return domain.anim_take(body, clip, false)
}

@(test)
anim_weight_thrown_crate_falls_and_floating_one_does_not :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = made_arena(&arena)
	context.temp_allocator = context.allocator
	body := made_body({{"Crate", -1, {0, .5, 0}, -.5, .5, 20}}, false)
	thrown := domain.anim_weight(body, crate(body, domain.ANIM_GRAVITY))
	testing.expect_value(t, len(thrown.flights), 1)
	if len(thrown.flights) == 1 {
		testing.expectf(t, thrown.flights[0].off < .2, "the thrown one is %.2f m/s2 off", thrown.flights[0].off)
	}
	testing.expect(t, !has(thrown.findings, .Fall))
	floating := domain.anim_weight(body, crate(body, 2))
	testing.expect(t, has(floating.findings, .Fall))
	if len(floating.flights) == 1 {
		testing.expectf(t, abs(floating.flights[0].off - 7.81) < .2, "the floating one is %.2f m/s2 off", floating.flights[0].off)
	}
}

// The right foot goes up after a second and comes down after three, and the
// body does not care.
@(private = "file")
lifts_a_leg :: proc(s: f32) -> ([3]f32, f32) {
	up := math.smoothstep(f32(1), f32(1.4), s) - math.smoothstep(f32(2.6), f32(3), s)
	return {0, -.03, 0}, .25 * up
}

@(test)
anim_weight_moves_over_the_foot_that_stays_before_the_other_lifts :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = made_arena(&arena)
	context.temp_allocator = context.allocator
	body := made_body(PERSON, true)
	take := domain.anim_take(body, made_clip(body, 121, "lifts a leg", lifts_a_leg), true)
	result := domain.anim_balance(body, take, nil, {1})
	testing.expect(t, has(result.before.findings, .Balance))
	testing.expectf(t, result.changed && len(result.left) == 0 && result.after.lack_p95 < .08, "mended it lacks %.2f", result.after.lack_p95)
	made := expect_sound(t, body, take, result)
	// The first frame on the left foot alone, and a moment before it.
	alone := -1
	for touches, f in result.after.support {
		one := true
		for touch in touches {
			one &&= touch.at.x > 0
		}
		if one {
			alone = f
			break
		}
	}
	testing.expectf(t, alone > 25 && alone < 45, "it stands alone from frame %d", alone)
	if alone > 3 {
		testing.expectf(t, result.after.inside[alone] > -.005, "as the foot leaves the weight is %.0f mm outside", -result.after.inside[alone] * 1000)
// The left foot's inner edge is at 0.105.
		for f in alone - 2 ..= alone {
			testing.expectf(t, result.after.pressed[f].x > .09, "%d frames before the foot leaves the weight is at %.3f", alone - f, result.after.pressed[f].x)
		}
		testing.expectf(t, result.shift[alone].x > .03, "as it leaves the body has moved by %.3f", result.shift[alone].x)
	}
	// It is a loop, and goes on as one.
	n := len(body.skeleton.bones)
	for b in 0 ..< n {
		gap := linalg.length(made.world[120 * n + b].translation - made.world[b].translation)
		testing.expectf(t, gap < 1e-4, "%s is %.2f mm from where the loop begins", body.skeleton.bones[b].name, gap * 1000)
	}
	before, after := result.shift[1] - result.shift[0], result.shift[120] - result.shift[119]
	testing.expectf(t, linalg.length(after - before) < .002, "the loop turns by %.2f mm a frame at its seam", linalg.length(after - before) * 1000)
}

@(test)
anim_weight_in_one_hand_leans_the_body_the_other_way :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = made_arena(&arena)
	context.temp_allocator = context.allocator
	body := made_body(PERSON, true)
	take := domain.anim_take(body, made_clip(body, 121, "carries", lifts_a_leg), true)
	left := -1
	for hand in body.hands {
		if body.skeleton.bones[hand.bone].name == "LeftHand" {
			left = hand.bone
		}
	}
	testing.expect(t, left >= 0)
	// On the left foot with the load in the left hand the body has to be
	// farther to the right than without it.
	free := domain.anim_balance(body, take, nil, {1})
	load := domain.Anim_Load{left, domain.anim_palm(body, left), body.kilos / 2}
	loaded := domain.anim_balance(body, take, {load}, {1})
	testing.expect(t, abs(loaded.after.kilos - body.kilos * 1.5) < .01)
	testing.expectf(t, loaded.shift[60].x < free.shift[60].x - .03, "with the load at %.3f, without at %.3f", loaded.shift[60].x, free.shift[60].x)
	testing.expectf(t, loaded.after.lack_p95 < .1, "with the load it lacks %.2f", loaded.after.lack_p95)
	_ = expect_sound(t, body, take, loaded)
}

// A hop that hangs: up by 0.25 m and down again in a second, as if weightless.
@(private = "file")
hops :: proc(body: domain.Anim_Body) -> domain.Anim_Take {
	n := len(body.skeleton.bones)
	clip := made_clip(body, 75, "hop", proc(s: f32) -> ([3]f32, f32) {
		return {0, -.06, 0}, 0
	})
	for f in 0 ..< 75 {
		// Everything goes up, the feet with it, at 2.5 m/s2.
		s := clamp(f32(f) / 30 - 1, 0, .5)
		clip.translations[f * n].y += 2.5 * .5 * s * (.5 - s) * 2
	}
	return domain.anim_take(body, clip, false)
}

@(test)
anim_weight_hop_goes_down_before_it_leaps :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = made_arena(&arena)
	context.temp_allocator = context.allocator
	body := made_body(PERSON, true)
	take := hops(body)
	result := domain.anim_balance(body, take, nil, {1})
	testing.expect(t, has(result.before.findings, .Fall))
	testing.expect(t, result.changed)
	testing.expect(t, !has(result.left, .Fall))
	lowest: f32
	for s in result.shift[15:31] {
		lowest = min(lowest, s.y)
	}
	testing.expectf(t, lowest < -.02, "before the leap it goes down by %.0f mm", -lowest * 1000)
	_ = expect_sound(t, body, take, result)
}

@(private = "file", thread_local)
lean: f32

// Nothing wrong with a clip, nothing changed in it; and the poses that other
// clips join stay where they were while the rest is mended.
@(test)
anim_weight_leaves_what_is_right_and_what_is_joined :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = made_arena(&arena)
	context.temp_allocator = context.allocator
	body := made_body(PERSON, true)
	n := len(body.skeleton.bones)
	// Off its feet by less than is told.
	slight := 0
	for lean = .16; lean < .34; lean += .01 {
		take := domain.anim_take(body, made_clip(body, 60, "slight", proc(s: f32) -> ([3]f32, f32) {
			return {0, -.08, lean}, 0
		}), true)
		result := domain.anim_balance(body, take, nil, {1})
		if len(result.before.findings) == 0 {
			slight += int(result.before.lack_p95 > .02)
			testing.expectf(t, !result.changed && result.kept == .None && raw_data(result.clip.rotations) == raw_data(take.clip.rotations), "leaning by %.2f it lacks %.3f and is changed", lean, result.before.lack_p95)
		}
	}
	testing.expect(t, slight > 0, "none of them lacks anything")

	leaning := domain.anim_take(body, made_clip(body, 91, "leaning", proc(s: f32) -> ([3]f32, f32) {
		return {0, -.08, .33}, 0
	}), false)
	// It is said which way it falls, and that no slower move would hold it.
	for f in domain.anim_weight(body, leaning).findings {
		text := presenters.anim_finding_text(f, 30)
		testing.expectf(t, f.tips.ahead > 20 && abs(f.tips.left) < f.tips.ahead / 4 && f.tips.slower == 0, "%v", f.tips)
		testing.expectf(t, strings.contains(text, "falls forward") && strings.contains(text, "cm outside its") && strings.contains(text, "further back"), "%s", text)
	}
	for joined in ([][]int{{0, 90}, {45}}) {
		result := domain.anim_balance(body, leaning, nil, {1}, joined = joined)
		testing.expectf(t, result.changed, "joined at %v it stays as it is: %v", joined, result.kept)
		made := domain.anim_take(body, result.clip, false)
		for f in joined {
			for b in 0 ..< n {
				far := linalg.length(made.world[f * n + b].translation - leaning.world[f * n + b].translation)
				testing.expectf(t, far < .005 * body.size, "%s moved by %.1f mm on frame %d", body.skeleton.bones[b].name, domain.anim_mm(body, far), f)
			}
		}
	}
}

// A clip is mended only as far as it gets no fault it had not, whatever the
// fault; else it stays, and is told what it would have got.
@(test)
anim_weight_brings_no_new_fault :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = made_arena(&arena)
	context.temp_allocator = context.allocator
	look :: proc(t: ^testing.T, body: domain.Anim_Body, take: domain.Anim_Take, what: string) -> domain.Anim_Balanced {
		result := domain.anim_balance(body, take, nil, {1})
		if !result.changed {
			testing.expectf(t, raw_data(result.clip.rotations) == raw_data(take.clip.rotations), "%s: another clip though it is said to stay", what)
			testing.expectf(t, (result.kept == .Worse) == (len(result.worse) > 0), "%s: %v, %v", what, result.kept, result.worse)
			return result
		}
		made := domain.anim_take(body, result.clip, take.loops)
		made.loops, made.ground = take.loops, take.ground
		for f in domain.anim_new_findings(domain.anim_check(body, take), domain.anim_check(body, made)) {
			testing.expectf(t, false, "%s: %v of %s by %.1f mm at frame %.0f is new", what, f.kind, f.part, f.value, f.frame)
		}
		return result
	}
	// Who hops goes down before it, and with that what hangs from the hips; the
	// lower it hangs, the less of that there can be.
	told, mended := 0, 0
	for over in ([?]f32{.04, .05, .06, .08, .12, .2}) {
		parts := make([dynamic]Part)
		append(&parts, ..PERSON)
		append(&parts, Part{"Bell", 0, {0, .85, 0}, {-.02, over - .85, -.02}, {.02, over - .75, .02}, 1})
		body := made_body(parts[:], true)
		body.contract.limits.floor = .002
		take := hops(body)
		r := look(t, body, take, fmt.tprintf("a bell %.2f over the floor", over))
		told += int(r.kept == .Worse)
		mended += int(r.changed)
	}
	testing.expectf(t, told > 0 && mended > 0, "%d told, %d mended", told, mended)

	// Two public clips that got worse once: a paw under the floor and a leg in
	// the trunk.
	s := adapters.os_services()
	for c in ([?][2]string{{"quaternius/ultimateanimatedanimals/deer.glb", "Gallop"}, {"kaykit/knight.glb", "2H_Melee_Attack_Spinning"}}) {
		path := fmt.tprintf("/tmp/toolgun-fixtures/%s", c[0])
		if !os.exists(path) {
			continue
		}
		session, error := usecases.anim_open(s, path, nil, "", "")
		takes, _, _ := usecases.anim_takes(s, session, {c[1]})
		if testing.expectf(t, error == "" && len(takes) == 1, "%s: %s", path, error) {
			_ = look(t, session.body, takes[0], c[1])
		}
	}
}
