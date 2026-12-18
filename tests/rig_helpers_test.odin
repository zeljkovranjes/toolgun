package tests

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

// Citizen's right elbow helper hangs from a twist bone. On a 90 degree
// bend it must turn by 45 degrees, not follow the forearm all the way.
@(test)
rig_elbow_helper_follows_half_the_bend_through_twist_parent :: proc(t: ^testing.T) {
	ref: domain.Rig_Reference_Armature
	profile := domain.Rig_Profile{reference = &ref}
	rig := domain.Rig_Generated{
		profile = &profile,
		bones = {
			{role = "UpperArm.R", parent = -1, rotation = 1},
			{role = "LowerArm.R", parent = 0, rotation = 1},
			{role = "Reference:arm_lower_R_twist0", parent = 1, rotation = 1},
			{role = "Reference:arm_elbow_helper_R", name = "arm_elbow_helper_R", parent = 2, rotation = 1, deform = true},
			{role = "Reference:sleeve_helper", name = "sleeve_helper", parent = 2, rotation = 1, deform = true},
		},
	}
	tx := domain.rig_deformation_pose_transforms(&rig, {role = "LowerArm.R", degrees = 90, axis = {0, 0, 1}}, context.temp_allocator)
	outer := domain.rig_rotate(tx.rotations[3], {1, 0, 0})
	testing.expect(t, domain.rig_distance(outer, {.707107, .707107, 0}) < .0001)
	testing.expect(t, domain.rig_distance(domain.rig_rotate(tx.rotations[4], {1, 0, 0}), {0, 1, 0}) < .0001)
}

// A limb bone and the bone its segment ends at.
@(private = "file")
LIMBS :: [?][2]string{{"UpperArm.L", "LowerArm.L"}, {"UpperArm.R", "LowerArm.R"}, {"LowerArm.L", "Hand.L"}, {"LowerArm.R", "Hand.R"}, {"UpperLeg.L", "LowerLeg.L"}, {"UpperLeg.R", "LowerLeg.R"}, {"LowerLeg.L", "Foot.L"}, {"LowerLeg.R", "Foot.R"}}

@(private = "file")
role_index :: proc(bones: []domain.Rig_Bone, role: string) -> int {
	for b, i in bones {
		if b.role == role {
			return i
		}
	}
	return -1
}

// The distance of each twist bone from its limb's segment, worst first.
@(private = "file")
worst_twist :: proc(bones: []domain.Rig_Bone) -> (name: string, distance: f32, count: int) {
	for limb in LIMBS {
		start, end := role_index(bones, limb[0]), role_index(bones, limb[1])
		if start < 0 || end < 0 {
			continue
		}
		for b in bones {
			if b.parent != start || !strings.contains(b.name, "twist") {
				continue
			}
			count += 1
			d := domain.rig_distance(b.position, domain.rig_closest_on_segment(b.position, bones[start].position, bones[end].position))
			if d > distance {
				name, distance = b.name, d
			}
		}
	}
	return
}

// The references' twist bones rest on their limbs, where the stock skin was
// bound: the female _REF.fbx binds parts of its mesh moved off the origin,
// which once put her bones' rest far from their bind (a forearm twist above
// the head, the thigh twists on the other leg).
@(test)
rig_reference_twist_bones_lie_on_their_limbs :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	engine := engine_with_citizen(s)
	if engine == "" {
		return
	}
	for kind in ([?]domain.Rig_Profile_Kind{.Human_Female, .Human_Male, .Citizen}) {
		profile, error := usecases.rig_load_profile(s, kind, engine)
		if !testing.expectf(t, error == "", "%v: %s", kind, error) {
			continue
		}
		name, distance, count := worst_twist(profile.reference.bones)
		testing.expectf(t, count >= 8, "%v: only %d twist bones on the limbs", kind, count)
		testing.expectf(t, distance < 1, "%v: %s rests %.1f cm off its limb", kind, name, distance)
	}
}

// Michelle with Human Female (the rig the s&box editor showed twisted): her
// twist bones lie on her limbs, the rig passes, and a twist moved out of the
// arm is an error the validator reports, though no stress pose turns it.
@(test)
rig_fitted_helpers_stay_inside_their_limbs :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	path := "/tmp/toolgun-fixtures/rigger/non_dense/stripped/Michelle.glb"
	engine := engine_with_citizen(s)
	if engine == "" || !os.exists(path) {
		return
	}
	domain.rig_cpu_count = os.get_processor_core_count()
	result, error := usecases.rig_run(s, {path = path, profile = .Human_Female, fingers = {.L = -1, .R = -1}, engine_path = engine})
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	defer usecases.rig_close_character(result.wizard.character)
	w := result.wizard
	name, distance, _ := worst_twist(w.rig.bones)
	testing.expectf(t, distance < 2, "%s sits %.1f cm off its limb", name, distance)
	for issue in w.rig.report.issues {
		testing.expectf(t, !issue.error, "%s: %s", issue.code, issue.message)
	}

	moved := new_clone(w.rig^)
	moved.bones = make([]domain.Rig_Bone, len(w.rig.bones))
	copy(moved.bones, w.rig.bones)
	twist := -1
	for b, i in moved.bones {
		if b.name == "arm_upper_R_twist1" {
			twist = i
		}
	}
	if !testing.expect(t, twist >= 0 && moved.bones[twist].deform, "no deforming arm_upper_R_twist1") {
		return
	}
	moved.bones[twist].position.y -= 12
	report := domain.rig_validator_validate(w.character, moved)
	found := false
	for issue in report.issues {
		found ||= issue.code == "helper-placement" && issue.error && issue.role == moved.bones[twist].role
	}
	testing.expect(t, found, "a twist 12 cm under the arm passed validation")
}
