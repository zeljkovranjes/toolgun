package tests

// Calibration and the bake by the Arm Retargeter against
// sbox-humanoid-hand-retargeter itself (see arm_detect_test.odin for the
// harness): the same frames, distributions, wrist pairs, preserved tracks and
// notes, and baked poses within 0.01 cm and 0.001 rad, for weapon and body
// clips onto the s&box FPS arms and custom rigs, with each motion option.

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

import "../src/domain"

arm_close_q :: proc(a, b: quaternion128, tolerance: f32) -> bool {
	return domain.arm_angle_between_q(a, b) <= tolerance
}


// The first difference between a calibration and the library's, or "".
parity_profile_difference :: proc(p: domain.Hand_Profile, want: json.Object) -> string {
	notes := want["notes"].(json.Array)
	if len(notes) != len(p.notes) {
		return fmt.tprintf("notes %v, the library %v", p.notes, notes)
	}
	for n, i in p.notes {
		if n != notes[i].(json.String) {
			return fmt.tprintf("note %q, the library %q", n, notes[i])
		}
	}
	pairs := want["pairs"].(json.Array)
	if len(pairs) != len(p.pairs) {
		return fmt.tprintf("%d pairs, the library %d", len(p.pairs), len(pairs))
	}
	for pair, i in p.pairs {
		w := pairs[i].(json.Object)
		if pair.source != arm_int(w["source"]) || pair.target != arm_int(w["target"]) || pair.source_parent != arm_int(w["sourceParent"]) || pair.target_parent != arm_int(w["targetParent"]) ||
		   !arm_close_q(pair.source_frame, arm_quat(w["sourceFrame"]), 1e-4) || !arm_close_q(pair.target_frame, arm_quat(w["targetFrame"]), 1e-4) {
			return fmt.tprintf("pair %d: %v, the library %v", i, pair, w)
		}
	}
	distributions := want["distributions"].(json.Array)
	if len(distributions) != len(p.distributions) {
		return fmt.tprintf("%d distributions, the library %d", len(p.distributions), len(distributions))
	}
	for d, i in p.distributions {
		w := distributions[i].(json.Object)
		if d.source_wrist != arm_int(w["sourceWrist"]) || d.target_wrist != arm_int(w["targetWrist"]) || !arm_same_ints(d.source, arm_ints(w["source"])) ||
		   !arm_same_ints(d.target, arm_ints(w["target"])) || d.proximal_source_index != arm_int(w["proximal"]) {
			return fmt.tprintf("distribution %d: %v, the library %v", i, d, w)
		}
		weights := w["weights"].(json.Array)
		for x, k in d.weights {
			if abs(x - arm_num(weights[k])) > 1e-5 {
				return fmt.tprintf("distribution %d weight %d: %v, the library %v", i, k, x, weights[k])
			}
		}
		frames := w["sourceFrames"].(json.Array)
		for q, k in d.source_frames {
			if !arm_close_q(q, arm_quat(frames[k]), 1e-4) {
				return fmt.tprintf("distribution %d source frame %d differs", i, k)
			}
		}
		frames = w["targetFrames"].(json.Array)
		for q, k in d.target_frames {
			if !arm_close_q(q, arm_quat(frames[k]), 1e-4) {
				return fmt.tprintf("distribution %d target frame %d differs", i, k)
			}
		}
	}
	motion := want["wristMotion"].(json.Array)
	if len(motion) != len(p.wrist_motion) {
		return fmt.tprintf("%d wrist pairs, the library %d", len(p.wrist_motion), len(motion))
	}
	for m, i in p.wrist_motion {
		w := motion[i].(json.Object)
		if m.source != arm_int(w["source"]) || m.target != arm_int(w["target"]) || m.upper_arm != arm_int(w["upperArm"]) || m.forearm != arm_int(w["forearm"]) ||
		   m.source_forearm != arm_int(w["sourceForearm"]) || m.source_upper_arm != arm_int(w["sourceUpperArm"]) || m.has_twist_helpers != w["hasTwistHelpers"].(json.Boolean) ||
		   !arm_close_q(m.basis, arm_quat(w["basis"]), 1e-4) || abs(m.scale - arm_num(w["scale"])) > 1e-4 * max(1, abs(m.scale)) || !arm_close_v(m.bend_axis, arm_vec(w["bendAxis"]), 1e-4) ||
		   !arm_close_q(m.grip_rotation_offset, arm_quat(w["gripRotationOffset"]), 1e-4) || !arm_close_v(m.source_grip_local, arm_vec(w["sourceGripLocal"]), 1e-3) ||
		   !arm_close_v(m.target_grip_local, arm_vec(w["targetGripLocal"]), 1e-3) {
			return fmt.tprintf("wrist pair %d: %v, the library %v", i, m, w)
		}
	}
	preserved := want["preserved"].(json.Array)
	if len(preserved) != len(p.preserved) {
		return fmt.tprintf("%d preserved tracks, the library %d", len(p.preserved), len(preserved))
	}
	for pair, i in p.preserved {
		w := arm_ints(preserved[i])
		if pair[0] != w[0] || pair[1] != w[1] {
			return fmt.tprintf("preserved %d: %v, the library %v", i, pair, w)
		}
	}
	shoulders := want["fpsShoulders"].(json.Array)
	if len(shoulders) != len(p.fps_shoulders) {
		return fmt.tprintf("%d FPS shoulders, the library %d", len(p.fps_shoulders), len(shoulders))
	}
	for s, i in p.fps_shoulders {
		w := shoulders[i].(json.Object)
		if s.bone != arm_int(w["bone"]) || !arm_close_v(s.pos, arm_vec(w["pos"]), 1e-3) {
			return fmt.tprintf("FPS shoulder %d differs", i)
		}
	}
	return ""
}

@(private = "file")
Parity_Result :: struct {
	frames:      int,
	worst_pos:   f32,
	worst_angle: f32,
}

// One case: a source skeleton and clip, a target skeleton, motion options.
@(private = "file")
run_case :: proc(t: ^testing.T, name: string, input, want: json.Object) -> (result: Parity_Result) {
	source_node := input["source"].(json.Object)
	target_node := input["target"].(json.Object)
	source := parity_skeleton(source_node["bones"].(json.Array))
	target := parity_skeleton(target_node["bones"].(json.Array))
	source_map := domain.detect_hands(source)
	target_map := domain.detect_hands(target)
	if d := parity_mapping_difference(source_map, want["sourceMapping"].(json.Object)); d != "" {
		log.errorf("%s source mapping: %s", name, d)
		return
	}
	if d := parity_mapping_difference(target_map, want["targetMapping"].(json.Object)); d != "" {
		log.errorf("%s target mapping: %s", name, d)
		return
	}
	eyes := want["eyes"].(json.Object)
	testing.expectf(t, arm_close_v(domain.eye_position(source, source_map), arm_vec(eyes["source"]), 1e-3), "%s: source eye differs", name)
	testing.expectf(t, arm_close_v(domain.eye_position(target, target_map), arm_vec(eyes["target"]), 1e-3), "%s: target eye differs", name)
	fit := domain.fit_target(target, target_map)
	want_fit := want["fit"].(json.Object)
	testing.expectf(t, abs(fit.scale - arm_num(want_fit["scale"])) < 1e-6 && fit.turn_around == want_fit["turnAround"].(json.Boolean), "%s: target fit %v, the library %v", name, fit, want_fit)
	calibration := want["calibration"].(json.Object)
	palms :: proc(node: json.Object) -> (out: domain.Palm_Frames) {
		given, has := node["palms"].(json.Object)
		if !has {
			return
		}
		for side in domain.Hand_Side {
			if q, ok := given[domain.HAND_SIDE_NAMES[side]].(json.Array); ok {
				out[side] = arm_quat(q)
			}
		}
		return
	}
	profile, issues := domain.calibrate_hands(source, source_map, target, target_map, palms(source_node), palms(target_node))
	if want_issues, refused := calibration["issues"].(json.Array); refused {
		testing.expectf(t, len(issues) == len(want_issues), "%s: %d calibration issues, the library %d", name, len(issues), len(want_issues))
		for issue, i in issues {
			if i < len(want_issues) {
				testing.expectf(t, issue.message == want_issues[i].(json.Object)["message"].(json.String), "%s: issue %q, the library %v", name, issue.message, want_issues[i])
			}
		}
		return
	}
	if !testing.expectf(t, len(issues) == 0, "%s: calibration refused: %v", name, issues) {
		return
	}
	if d := parity_profile_difference(profile, calibration); d != "" {
		log.errorf("%s calibration: %s", name, d)
		return
	}
	clip_node, has_clip := source_node["clip"].(json.Object)
	if !has_clip {
		return
	}
	axes := arm_ints(source_node["axes"])
	motion := input["motion"].(json.Object)
	options := domain.Hand_Motion_Options {
		transfer_wrist_position = motion["transferWristPosition"].(json.Boolean),
		scale_wrist_travel      = motion["scaleWristTravel"].(json.Boolean),
		solve_arm_ik            = motion["solveArmIk"].(json.Boolean),
		preserve_weapon_grip    = motion["preserveWeaponGrip"].(json.Boolean),
	}
	if o, given := motion["weaponSpaceOffset"].(json.Array); given {
		options.weapon_space_offset = arm_vec(o)
	}
	if q, given := motion["wristTravelBasis"].(json.Array); given {
		options.wrist_travel_basis = arm_quat(q)
	}
	options, _ = domain.bake_options({source, source_map, {axes[0], axes[1], axes[2], axes[3]}, source_node["isModel"].(json.Boolean)}, target, target_map, options)
	// The library keeps a full-body source's weapon space at its rest eye;
	// toolgun carries it with the head (arm_body_weapon_space_follows_the_eye).
	// The library's solve is compared with the eye held at rest.
	options.carried_eye = nil
	want_options := want["bakeOptions"].(json.Object)
	offset, has_offset := options.weapon_space_offset.?
	_, want_offset := want_options["weaponSpaceOffset"].(json.Array)
	testing.expectf(t, has_offset == want_offset && (!has_offset || arm_close_v(offset, arm_vec(want_options["weaponSpaceOffset"]), 1e-3)), "%s: weapon offset %v, the library %v", name, options.weapon_space_offset, want_options["weaponSpaceOffset"])
	frames := clip_node["frames"].(json.Array)
	clip := domain.Arm_Clip {
		name    = clip_node["name"].(json.String),
		fps     = arm_num(clip_node["fps"]),
		looping = clip_node["looping"].(json.Boolean),
		frames  = len(frames),
		locals  = parity_frames(frames, len(source.bones)),
	}
	baked, bake_error := domain.bake_clip(&profile, clip, options)
	if want_error, failed := want["bakeError"].(json.String); failed {
		testing.expectf(t, bake_error == want_error, "%s: bake error %q, the library %q", name, bake_error, want_error)
		return
	}
	if !testing.expectf(t, bake_error == "", "%s: %s", name, bake_error) {
		return
	}
	expected := parity_frames(want["frames"].(json.Array), len(target.bones))
	result.frames = clip.frames
	for x, i in baked.locals {
		e := expected[i]
		d := x.pos - e.pos
		result.worst_pos = max(result.worst_pos, math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z))
		result.worst_angle = max(result.worst_angle, domain.arm_angle_between_q(x.rot, e.rot))
	}
	testing.expectf(t, result.worst_pos <= 0.01 && result.worst_angle <= 0.001, "%s: baked frames differ by up to %.5f cm, %.6f rad", name, result.worst_pos, result.worst_angle)
	return
}


// Calibration and the baked clips, case by case.
@(test)
arm_calibration_and_bake_match_the_library :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := PARITY + "cases"
	entries, err := os.read_all_directory_by_path(folder, context.allocator)
	if err != nil {
		log.infof("skipped: no %s", folder)
		return
	}
	checked := 0
	for e in entries {
		if !strings.has_suffix(e.name, ".case.json") {
			continue
		}
		input, ok := arm_read_json(e.fullpath)
		want, has_want := arm_read_json(strings.concatenate({strings.trim_suffix(e.fullpath, ".case.json"), ".expected.json"}))
		if !testing.expectf(t, ok && has_want, "%s: unreadable", e.name) {
			continue
		}
		r := run_case(t, filepath.stem(e.name), input, want)
		log.infof("%s: %d frames, worst %.6f cm, %.7f rad", e.name, r.frames, r.worst_pos, r.worst_angle)
		checked += 1
	}
	testing.expect(t, checked > 0)
}

// The eye (the FPS view origin) on every reference skeleton.
@(test)
arm_eyes_match_the_library :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := PARITY + "detect"
	entries, err := os.read_all_directory_by_path(folder, context.allocator)
	if err != nil {
		log.infof("skipped: no %s", folder)
		return
	}
	for e in entries {
		if !strings.has_suffix(e.name, ".skeleton.json") {
			continue
		}
		input, ok := arm_read_json(e.fullpath)
		want, has_want := arm_read_json(strings.concatenate({strings.trim_suffix(e.fullpath, ".skeleton.json"), ".expected.json"}))
		if !testing.expectf(t, ok && has_want, "%s: unreadable", e.name) {
			continue
		}
		rig := parity_skeleton(input["bones"].(json.Array))
		testing.expectf(t, arm_close_v(domain.eye_position(rig, domain.detect_hands(rig)), arm_vec(want["eye"]), 1e-3), "%s: eye differs", e.name)
	}
}

// A full-body source kneels through Mixamo's Reload (its eye 160 cm up at
// rest, 90-97 cm in the clip): the weapon space follows the eye, so the
// wrists hold the source's place before its eye and the Human arms bend,
// where the library's rest-eye space pulls them 80-120 cm under the camera
// and holds both at full reach (157 degrees) on every frame. The left hand
// still reaches to the belt beyond the FPS arm, whose shoulder sits 8 cm
// under the camera where the body's sits 16 cm under its eye.
@(test)
arm_body_weapon_space_follows_the_eye :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	input, ok := arm_read_json(PARITY + "cases/mixamo_reload__human_arms.case.json")
	if !ok {
		log.infof("skipped: no Mixamo Reload case")
		return
	}
	source_node := input["source"].(json.Object)
	source := parity_skeleton(source_node["bones"].(json.Array))
	target := parity_skeleton(input["target"].(json.Object)["bones"].(json.Array))
	source_map, target_map := domain.detect_hands(source), domain.detect_hands(target)
	profile, issues := domain.calibrate_hands(source, source_map, target, target_map, {}, {})
	if !testing.expectf(t, len(issues) == 0, "calibration refused: %v", issues) {
		return
	}
	axes := arm_ints(source_node["axes"])
	options, _ := domain.bake_options({source, source_map, {axes[0], axes[1], axes[2], axes[3]}, false}, target, target_map, domain.HAND_MOTION_DEFAULTS)
	eye, carried := options.carried_eye.?
	if !testing.expect(t, carried, "a full-body source carries its eye") {
		return
	}
	testing.expect(t, source.bones[eye.bone].name == "mixamorig:Head")
	frames := source_node["clip"].(json.Object)["frames"].(json.Array)
	clip := domain.Arm_Clip{fps = 30, frames = len(frames), locals = parity_frames(frames, len(source.bones))}
	baked, bake_error := domain.bake_clip(&profile, clip, options)
	if !testing.expectf(t, bake_error == "", "bake: %s", bake_error) {
		return
	}
	target_eye := domain.eye_position(target, target_map)
	offsets := domain.weapon_offsets(source, clip, options)
	sw := make([]domain.Arm_XForm, len(source.bones))
	tw := make([]domain.Arm_XForm, len(target.bones))
	straight: [domain.Hand_Side]int
	worst_drop: f32
	for f in 0 ..< clip.frames {
		domain.arm_to_world(source, domain.arm_clip_frame(clip, len(source.bones), f), sw)
		domain.arm_to_world(target, domain.arm_clip_frame(baked, len(target.bones), f), tw)
		for h in target_map.hands {
			a, b, c := tw[h.upper_arm].pos, tw[h.forearm].pos, tw[h.wrist].pos
			u, v := linalg.normalize(a - b), linalg.normalize(c - b)
			if math.acos(clamp(linalg.dot(u, v), -1, 1)) * 180 / math.PI > 150 {
				straight[h.side] += 1
			}
			worst_drop = max(worst_drop, target_eye.z - c.z)
			// The source's wrist, carried into the weapon space, is where
			// the grip holds the target's within a palm's width.
			if sh, found := domain.hand_of(source_map, h.side); found {
				testing.expectf(t, linalg.length(sw[sh.wrist].pos + offsets[f] - c) < 12, "frame %d: %v wrist %v cm from the source's", f, h.side, linalg.length(sw[sh.wrist].pos + offsets[f] - c))
			}
		}
	}
	log.infof("Mixamo Reload on the carried eye: %v of %d frames with an elbow past 150 degrees, wrists at most %.1f cm under the eye", straight, clip.frames, worst_drop)
	testing.expectf(t, straight[.Right] == 0 && straight[.Left] * 2 < clip.frames, "elbows past 150 degrees on %v of %d frames", straight, clip.frames)
	testing.expectf(t, worst_drop < 62, "a wrist falls %.1f cm under the eye", worst_drop)
}
