package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/model"
import "../src/usecases"

// A body made for the checks: a box with legs in pairs, each of a thigh, a
// shin and a foot with skin, standing on the ground. Any number of pairs, any
// size and no names that say what it is.
made_body :: proc(pairs: int, scale: f32 = 1, arms := false) -> (skeleton: domain.Skeleton, meshes: []domain.Mesh) {
	bones := make([dynamic]domain.Bone)
	mesh := domain.Mesh{name = "skin"}
	positions := make([dynamic][3]f32)
	joints := make([dynamic][4]u16)
	weights := make([dynamic][4]f32)
	indices := make([dynamic]u32)
	box :: proc(positions: ^[dynamic][3]f32, joints: ^[dynamic][4]u16, weights: ^[dynamic][4]f32, indices: ^[dynamic]u32, bone: int, low, high: [3]f32) {
		first := u32(len(positions))
		for corner in 0 ..< 8 {
			append(positions, [3]f32{corner & 1 != 0 ? high.x : low.x, corner & 2 != 0 ? high.y : low.y, corner & 4 != 0 ? high.z : low.z})
			append(joints, [4]u16{u16(bone), 0, 0, 0})
			append(weights, [4]f32{1, 0, 0, 0})
		}
		for face in ([12][3]u32{{0, 2, 1}, {1, 2, 3}, {4, 5, 6}, {5, 7, 6}, {0, 1, 4}, {1, 5, 4}, {2, 6, 3}, {3, 6, 7}, {0, 4, 2}, {2, 4, 6}, {1, 3, 5}, {3, 7, 5}}) {
			append(indices, first + face.x, first + face.y, first + face.z)
		}
	}
	bone :: proc(bones: ^[dynamic]domain.Bone, name: string, parent: int, at, above: [3]f32) -> int {
		append(bones, domain.Bone{name = name, parent = parent, rest = {at - above, 1, {1, 1, 1}}})
		return len(bones) - 1
	}
	length := (f32(pairs) * 20 + 20) * scale
	high := 60 * scale
	body_at := [3]f32{0, 0, high}
	body := bone(&bones, "body", -1, body_at, {})
	box(&positions, &joints, &weights, &indices, body, {-length / 2, -8 * scale, high - 4 * scale}, {length / 2, 8 * scale, high + 14 * scale})
	front := [3]f32{length / 2, 0, high + 8 * scale}
	neck := bone(&bones, "neck", body, front, body_at)
	head_at := front + {14 * scale, 0, 8 * scale}
	head := bone(&bones, "head", neck, head_at, front)
	box(&positions, &joints, &weights, &indices, head, head_at - 6 * scale, head_at + 6 * scale)
	for k in 0 ..< pairs {
		x := pairs == 1 ? 0 : length / 2 - 10 * scale - f32(k) * (length - 20 * scale) / f32(pairs - 1)
		for side in ([2]f32{1, -1}) {
			tag := side > 0 ? "L" : "R"
			hip := [3]f32{x, side * 10 * scale, high}
			knee := [3]f32{x + 3 * scale, side * 16 * scale, high * .5}
			foot := [3]f32{x, side * 16 * scale, 5 * scale}
			thigh := bone(&bones, fmt.aprintf("thigh_%d_%s", k + 1, tag), body, hip, body_at)
			shin := bone(&bones, fmt.aprintf("shin_%d_%s", k + 1, tag), thigh, knee, hip)
			end := bone(&bones, fmt.aprintf("foot_%d_%s", k + 1, tag), shin, foot, knee)
			box(&positions, &joints, &weights, &indices, thigh, {x - 2 * scale, hip.y - 2 * scale, high * .5}, {x + 3 * scale, knee.y + 2 * scale, high})
			box(&positions, &joints, &weights, &indices, shin, {x - 2 * scale, foot.y - 2 * scale, 5 * scale}, {x + 2 * scale, foot.y + 2 * scale, high * .5})
			box(&positions, &joints, &weights, &indices, end, {x - 3 * scale, foot.y - 3 * scale, 0}, {x + 7 * scale, foot.y + 3 * scale, 5 * scale})
		}
	}
	mesh.positions, mesh.joints, mesh.weights, mesh.indices = positions[:], joints[:], weights[:], indices[:]
	mesh.parts = make(type_of(mesh.parts), 1)
	mesh.parts[0] = {count = len(indices)}
	skeleton = {bones = bones[:], up_axis = .Z, unit_meters = .01, unit_stated = true}
	meshes = make([]domain.Mesh, 1)
	meshes[0] = mesh
	return
}

made_anim_body :: proc(pairs: int, scale: f32 = 1, contract := domain.Anim_Contract{}) -> domain.Anim_Body {
	skeleton, meshes := made_body(pairs, scale)
	mapping, _ := domain.detect_mapping(skeleton, nil)
	profile := domain.build_profile(skeleton, mapping)
	// The legs by name, so that a test of the check is not one of the finding.
	feet := make([dynamic]string)
	for b in skeleton.bones {
		if len(b.name) > 4 && b.name[:4] == "foot" {
			append(&feet, b.name)
		}
	}
	contract := contract
	contract.feet = feet[:]
	return domain.anim_body(skeleton, {}, meshes, profile, 0, {}, contract)
}

// Two seconds of standing still with a body that sways a little and comes
// round.
made_sway :: proc(body: domain.Anim_Body, fps: f32 = 30) -> domain.Clip {
	n := len(body.skeleton.bones)
	frames := int(2 * fps) + 1
	clip := domain.Clip {
		name = "sway", fps = fps, frames = frames, bone_count = n,
		translations = make([][3]f32, frames * n), rotations = make([]quaternion128, frames * n), scales = make([][3]f32, frames * n),
	}
	local := make([]domain.Transform, n)
	world := make([]domain.Transform, n)
	rest := make([]domain.Transform, n)
	model.rest_world(body.skeleton, rest)
	for f in 0 ..< frames {
		for b, i in body.skeleton.bones {
			local[i] = b.rest
		}
		turn := 2 * math.PI * f32(f) / f32(frames - 1)
		local[0].translation += [3]f32{0, math.sin(turn), -math.abs(1 - math.cos(turn)) * .5 - 1} * .02 * body.size
		goals := make([dynamic]domain.Anim_Goal, context.temp_allocator)
		for foot in body.feet {
			append(&goals, domain.Anim_Goal{chain = foot.chain, at = rest[foot.bone].translation, rotation = rest[foot.bone].rotation, pole = {1, 0, 0}})
		}
		domain.anim_hold(body.skeleton, local, world, goals[:])
		domain.anim_set_frame(&clip, f, local)
	}
	return clip
}

// Every made fault is found, and none without it, whatever the body's size
// and number of legs.
@(test)
anim_check_finds_made_faults :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for pairs in ([?]int{1, 2, 3, 4}) {
		for scale in ([?]f32{.05, 1, 20}) {
			body := made_anim_body(pairs, scale)
			testing.expectf(t, len(body.feet) == pairs * 2, "%d pairs: %d feet", pairs, len(body.feet))
			take := domain.anim_take(body, made_sway(body), true)
			for f in domain.anim_check(body, take) {
				testing.expectf(t, false, "%d pairs at %v: %v of %s by %v mm (most %v) in a good clip", pairs, scale, f.kind, f.part, f.value, f.limit)
			}
			proofs := domain.anim_proofs()
			domain.anim_prove(body, take, domain.anim_check(body, take), proofs)
			for p in proofs {
				if p.kind == .Through && !p.tried {
					continue
				}
				testing.expectf(t, p.tried && p.found, "%d pairs at %v: a made %v was tried %v, found %v", pairs, scale, p.kind, p.tried, p.found)
			}
		}
	}
}

// A limb thrown once and back is a fault, a punch that stays out is not.
@(test)
anim_check_tells_a_kick_from_a_punch :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	body := made_anim_body(2)
	neck := domain.find_bone(body.skeleton, "neck")
	worst :: proc(body: domain.Anim_Body, clip: domain.Clip) -> (severity: domain.Anim_Severity, found: bool) {
		for f in domain.anim_check(body, domain.anim_take(body, clip, true)) {
			if f.kind == .Jolt || f.kind == .Shake {
				severity, found = max(severity, f.severity), true
			}
		}
		return
	}
	turn := linalg.quaternion_angle_axis_f32(1.2, [3]f32{0, 0, 1})
	// The body carries everything: it is the one that is thrown.
	kick := made_sway(body)
	kick.rotations[30 * kick.bone_count] = turn
	severity, found := worst(body, kick)
	testing.expect(t, found && severity == .Fault, "a kick of the body is a fault")
	// What hangs at the end may be thrown about more: a warning.
	nod := made_sway(body)
	nod.rotations[30 * nod.bone_count + neck] = turn
	severity, found = worst(body, nod)
	testing.expect(t, found && severity == .Warning, "a kick of the neck is a warning")
	punch := made_sway(body)
	for f in 30 ..< punch.frames {
		punch.rotations[f * punch.bone_count] = turn
	}
	severity, found = worst(body, punch)
	testing.expect(t, !found || severity == .Warning, "a move that stays is no fault")
}

// A foot that turns where it stands twists and does not slide.
@(test)
anim_check_tells_a_turn_from_a_slide :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	body := made_anim_body(1)
	clip := made_sway(body)
	foot := body.feet[0].bone
	for f in 0 ..< clip.frames {
		angle := .9 * f32(f) / f32(clip.frames - 1)
		clip.rotations[f * clip.bone_count + foot] *= linalg.quaternion_angle_axis_f32(angle, [3]f32{0, 0, 1})
	}
	twists := false
	for f in domain.anim_check(body, domain.anim_take(body, clip, false)) {
		testing.expectf(t, f.kind != .Slide, "%s slides by %v mm", f.part, f.value)
		twists ||= f.kind == .Twist
	}
	testing.expect(t, twists, "the turn is told")
}

// What a clip may do is its contract's to say, and a limit of the user's own
// is meant as it is said.
@(test)
anim_contract_reads_and_rules :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	contract, error := usecases.anim_contract_read(`{"feet": ["a"], "weight_kg": 12.5, "inside": [["tail", "trunk"]], "limits": {"slide_mm": 4, "twist_deg": 20},
		"clips": {"roar": {"loops": false, "starts": "idle", "ends": "free", "ignore": ["shake"]}}}`)
	testing.expect_value(t, error, "")
	testing.expect(t, len(contract.feet) == 1 && contract.kilos == 12.5 && contract.inside[0][1] == "trunk")
	testing.expect(t, contract.limits.slide == 4 && contract.limits.twist == 20 && contract.limits.shake == 0)
	testing.expect(t, contract.clips[0].starts == "idle" && .Shake in contract.clips[0].ignore)
	_, error = usecases.anim_contract_read(`{"limits": {"slide": 4}}`)
	testing.expect(t, error != "", "a limit that is none is named")
	_, error = usecases.anim_contract_read(`{"clips": {"a": {"ignore": ["wobble"]}}}`)
	testing.expect(t, error != "")
}

// Good clips of public models have no faults.
@(test)
anim_check_passes_good_clips :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	for file in ([?]string{"threejs/gltf/Michelle.glb", "threejs/gltf/Xbot.glb", "threejs/gltf/Soldier.glb"}) {
		path := fmt.tprintf("/tmp/toolgun-fixtures/%s", file)
		if !os.exists(path) {
			continue
		}
		session, error := usecases.anim_open(s, path, nil, "", "")
		if !testing.expectf(t, error == "", "%s: %s", file, error) {
			continue
		}
		takes, _, take_error := usecases.anim_takes(s, session, nil)
		testing.expect_value(t, take_error, "")
		for take in takes {
			for f in domain.anim_check(session.body, take) {
				testing.expectf(t, f.severity != .Fault, "%s, %s: %v of %s by %v mm (most %v)", file, take.clip.name, f.kind, f.part, f.value, f.limit)
			}
		}
	}
}

// A bone that is turned over from one frame to the next is a fault whatever the
// frame rate, also when it comes back at once or the next bone turns back what
// it did; a quick move, a spin and the other sign of the same turn are none.
@(test)
anim_check_finds_a_bone_turned_over :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	body := made_anim_body(2)
	shin := domain.find_bone(body.skeleton, "shin_1_L")
	foot := domain.find_bone(body.skeleton, "foot_1_L")
	neck := domain.find_bone(body.skeleton, "neck")
	flips :: proc(body: domain.Anim_Body, clip: domain.Clip) -> (count: int, part: string, severity: domain.Anim_Severity) {
		for f in domain.anim_check(body, domain.anim_take(body, clip, false)) {
			if f.kind == .Flip {
				count, part, severity = count + 1, f.part, f.severity
			}
		}
		return
	}
	turned :: proc(clip: ^domain.Clip, bone, from, to: int, degrees: f32, axis: [3]f32) {
		for f in from ..< to {
			q := &clip.rotations[f * clip.bone_count + bone]
			q^ = q^ * linalg.quaternion_angle_axis_f32(math.to_radians(degrees), linalg.normalize(axis))
		}
	}
	for fps in ([?]f32{24, 30, 60, 120}) {
		plain := made_sway(body, fps)
		count, part, severity := flips(body, plain)
		testing.expectf(t, count == 0, "%v fps: %s", fps, part)
		for f in 20 ..< plain.frames {
			for b in 0 ..< plain.bone_count {
				plain.rotations[f * plain.bone_count + b] *= f % 2 == 0 ? -1 : 1
			}
		}
		count, part, _ = flips(body, plain)
		testing.expectf(t, count == 0, "%v fps, other signs: %s", fps, part)

		// The shin about its own length, and the foot back: at the frames nothing
		// is to be seen of it.
		along := body.skeleton.bones[foot].rest.translation
		for last in ([2]int{made_sway(body, fps).frames, 21}) {
			over := made_sway(body, fps)
			turned(&over, shin, 20, last, 180, along)
			for f in 20 ..< last {
				q := &over.rotations[f * over.bone_count + foot]
				q^ = linalg.quaternion_angle_axis_f32(math.PI, linalg.normalize(along)) * q^
			}
			count, part, severity = flips(body, over)
			testing.expectf(t, count >= 1 && count <= 2 && part == "shin_1_L" && severity == .Warning, "%v fps to %d: %d of %s, %v", fps, last, count, part, severity)
		}
		// One that carries more, across: no jolt is told besides.
		over := made_sway(body, fps)
		turned(&over, domain.find_bone(body.skeleton, "thigh_1_L"), 20, over.frames, 175, {0, 1, 0})
		count, part, severity = flips(body, over)
		testing.expectf(t, count == 1 && part == "thigh_1_L" && severity == .Fault, "%v fps: %d of %s, %v", fps, count, part, severity)
		for f in domain.anim_check(body, domain.anim_take(body, over, false)) {
			testing.expectf(t, f.part != "thigh_1_L" || f.kind == .Flip, "%v fps: %v too", fps, f.kind)
		}

		// A whip of the head, at most 140 degrees in a thirtieth of a second, and a
		// body that spins on.
		whip, spin := made_sway(body, fps), made_sway(body, fps)
		for f in 0 ..< whip.frames {
			s := f32(f) / fps
			turned(&whip, neck, f, f + 1, 190 * math.smoothstep(f32(.5), .56, s), {0, 1, 0})
			turned(&spin, 0, f, f + 1, math.mod(s * 30 * 160, 360), {0, 0, 1})
		}
		count, part, _ = flips(body, whip)
		testing.expectf(t, count == 0, "%v fps: a whip of the %s", fps, part)
		count, part, _ = flips(body, spin)
		testing.expectf(t, count == 0, "%v fps: a spin of the %s", fps, part)
	}
	// Scaled away, it has no turn.
	gone := made_sway(body)
	for f in 0 ..< 20 {
		gone.scales[f * gone.bone_count + shin] = .001
	}
	turned(&gone, shin, 20, gone.frames, 180, {1, 0, 0})
	count, _, severity := flips(body, gone)
	testing.expect_value(t, count, 0)
	// A limit of the user's own is meant.
	low := body
	low.contract.limits.flip = 60
	sharp := made_sway(body)
	turned(&sharp, neck, 20, sharp.frames, 90, {0, 1, 0})
	count, _, severity = flips(low, sharp)
	testing.expect(t, count == 1 && severity == .Fault)
	count, _, _ = flips(body, sharp)
	testing.expect_value(t, count, 0)
}
