package tests

// Detection by the Arm Retargeter against sbox-humanoid-hand-retargeter
// itself: its pure core, run on the VM by a dump harness
// (~/.cache/armret/parity/ArmDump), wrote what it detects for every skeleton
// its own FBX importer read (the s&box FPS arms, weapons and the fixture
// corpus). toolgun's port must give the same hands, candidates and
// issues, word for word. Skips without the fixtures.

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/domain"

PARITY :: "/tmp/toolgun-fixtures/armret/parity/"

arm_num :: proc(v: json.Value) -> f32 {
	#partial switch n in v {
	case json.Float:
		return f32(n)
	case json.Integer:
		return f32(n)
	}
	return 0
}

arm_int :: proc(v: json.Value) -> int {
	#partial switch n in v {
	case json.Float:
		return int(n)
	case json.Integer:
		return int(n)
	}
	return 0
}

arm_vec :: proc(v: json.Value) -> [3]f32 {
	a := v.(json.Array)
	return {arm_num(a[0]), arm_num(a[1]), arm_num(a[2])}
}

arm_quat :: proc(v: json.Value) -> quaternion128 {
	a := v.(json.Array)
	return domain.arm_q(arm_num(a[0]), arm_num(a[1]), arm_num(a[2]), arm_num(a[3]))
}

parity_skeleton :: proc(bones: json.Array) -> domain.Arm_Skeleton {
	out := make([]domain.Arm_Bone, len(bones))
	for b, i in bones {
		o := b.(json.Object)
		out[i] = {strings.clone(o["name"].(json.String)), arm_int(o["parent"]), {arm_vec(o["pos"]), arm_quat(o["rot"])}}
	}
	return domain.arm_skeleton_from(out)
}

parity_frames :: proc(frames: json.Array, bones: int) -> []domain.Arm_XForm {
	out := make([]domain.Arm_XForm, len(frames) * bones)
	for f, k in frames {
		a := f.(json.Array)
		for i in 0 ..< bones {
			at := i * 7
			out[k * bones + i] = {{arm_num(a[at]), arm_num(a[at + 1]), arm_num(a[at + 2])}, domain.arm_q(arm_num(a[at + 3]), arm_num(a[at + 4]), arm_num(a[at + 5]), arm_num(a[at + 6]))}
		}
	}
	return out
}

arm_side_text :: proc(s: Maybe(domain.Hand_Side)) -> string {
	if v, ok := s.?; ok {
		return domain.HAND_SIDE_NAMES[v]
	}
	return ""
}

arm_json_side :: proc(v: json.Value) -> string {
	s, _ := v.(json.String)
	return s
}

arm_ints :: proc(v: json.Value) -> []int {
	a := v.(json.Array)
	out := make([]int, len(a))
	for x, i in a {
		out[i] = arm_int(x)
	}
	return out
}

arm_same_ints :: proc(a, b: []int) -> bool {
	if len(a) != len(b) {
		return false
	}
	for x, i in a {
		if x != b[i] {
			return false
		}
	}
	return true
}

// The first difference between a mapping and the library's, or "".
parity_mapping_difference :: proc(m: domain.Hand_Mapping, want: json.Object) -> string {
	hands := want["hands"].(json.Array)
	if len(hands) != len(m.hands) {
		return fmt.tprintf("%d hands, the library %d", len(m.hands), len(hands))
	}
	for h, i in m.hands {
		w := hands[i].(json.Object)
		if domain.HAND_SIDE_NAMES[h.side] != w["side"].(json.String) || h.wrist != arm_int(w["wrist"]) || h.clavicle != arm_int(w["clavicle"]) ||
		   h.upper_arm != arm_int(w["upperArm"]) || h.forearm != arm_int(w["forearm"]) || !arm_same_ints(h.helpers, arm_ints(w["helpers"])) {
			return fmt.tprintf("hand %d: %v, the library %v", i, h, w)
		}
		digits := w["digits"].(json.Array)
		if len(digits) != len(h.digits) {
			return fmt.tprintf("hand %d: %d digits, the library %d", i, len(h.digits), len(digits))
		}
		for d, k in h.digits {
			wd := digits[k].(json.Object)
			if domain.DIGIT_ROLE_NAMES[d.role] != wd["role"].(json.String) || d.extra_slot != wd["extraSlot"].(json.String) ||
			   !arm_same_ints(d.segments, arm_ints(wd["segments"])) || d.metacarpal != arm_int(wd["metacarpal"]) || d.tip != arm_int(wd["tip"]) {
				return fmt.tprintf("hand %d digit %d: %v, the library %v", i, k, d, wd)
			}
		}
	}
	candidates := want["candidates"].(json.Array)
	if len(candidates) != len(m.candidates) {
		return fmt.tprintf("%d candidates, the library %d", len(m.candidates), len(candidates))
	}
	for c, i in m.candidates {
		w := candidates[i].(json.Object)
		if arm_side_text(c.side) != arm_json_side(w["side"]) || c.role != w["role"].(json.String) || !arm_same_ints(c.bones, arm_ints(w["bones"])) ||
		   abs(c.confidence - arm_num(w["confidence"])) > 1e-6 || c.reason != w["reason"].(json.String) || c.selected != w["selected"].(json.Boolean) {
			return fmt.tprintf("candidate %d: %v, the library %v", i, c, w)
		}
	}
	issues := want["issues"].(json.Array)
	if len(issues) != len(m.issues) {
		return fmt.tprintf("%d issues, the library %d", len(m.issues), len(issues))
	}
	for issue, i in m.issues {
		w := issues[i].(json.Object)
		if issue.code != w["code"].(json.String) || issue.message != w["message"].(json.String) || arm_side_text(issue.side) != arm_json_side(w["side"]) || issue.bone != arm_int(w["bone"]) {
			return fmt.tprintf("issue %d: %v, the library %v", i, issue, w)
		}
	}
	if m.needs_review != want["needsReview"].(json.Boolean) {
		return "needs review differs"
	}
	return ""
}


arm_close_v :: proc(a, b: [3]f32, tolerance: f32) -> bool {
	d := a - b
	return math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z) <= tolerance
}

arm_read_json :: proc(path: string) -> (value: json.Object, ok: bool) {
	data, read_error := os.read_entire_file(path, context.allocator)
	if read_error != nil {
		return
	}
	parsed, err := json.parse(data, .JSON, true)
	if err != nil {
		return
	}
	return parsed.(json.Object)
}

// Detection on every reference skeleton: the hands, every candidate and
// issue.
@(test)
arm_detection_matches_the_library :: proc(t: ^testing.T) {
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
	checked := 0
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
		mapping := domain.detect_hands(rig)
		if d := parity_mapping_difference(mapping, want["mapping"].(json.Object)); d != "" {
			log.errorf("%s: %s", e.name, d)
		}
		checked += 1
	}
	log.infof("%d skeletons checked against the library", checked)
	testing.expect(t, checked > 0)
}

