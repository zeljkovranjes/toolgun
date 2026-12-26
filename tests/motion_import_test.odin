package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/domain/motion"
import "../src/formats/bvh"
import "../src/jsondoc"
import "../src/usecases"

@(private = "file")
value_at :: proc(object: jsondoc.Object, key: string, index: int) -> f32 {
	list, _ := jsondoc.get(object, key)
	n, _ := (list.(jsondoc.Array) or_else nil)[index].(jsondoc.Number)
	v, _ := strconv.parse_f32(string(n))
	return v
}

@(test)
a_soma_clip_is_written_as_motionbricks_reads_it :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton := motion.soma_skeleton()
	count := len(skeleton.bones)
	clip := domain.Clip{fps = 30, frames = 2, bone_count = count}
	clip.translations = make([][3]f32, 2 * count)
	clip.rotations = make([]quaternion128, 2 * count)
	for f in 0 ..< 2 {
		for bone, i in skeleton.bones {
			clip.translations[f * count + i], clip.rotations[f * count + i] = bone.rest.translation, bone.rest.rotation
		}
	}
	// A step of one metre forward (+Z in the skeleton's space), from a place off the origin.
	clip.translations[0] += {3, 0, 5}
	clip.translations[count] += {3, 0, 6}
	arm := domain.find_bone(skeleton, "LeftForeArm")
	clip.rotations[count + arm] = linalg.quaternion_angle_axis_f32(1, {0, 0, 1}) * clip.rotations[count + arm]

	value, error, ok := jsondoc.parse(motion.clip_write(clip, `a "clip"`))
	testing.expectf(t, ok, "not JSON: %s", error)
	object, _ := value.(jsondoc.Object)
	// The hips first, then only what moves.
	joints, _ := jsondoc.get(object, "joints")
	names, _ := joints.(jsondoc.Array)
	testing.expect_value(t, len(names), 2)
	testing.expect_value(t, names[0].(string) or_else "", "Hips")
	testing.expect_value(t, names[1].(string) or_else "", "LeftForeArm")
	// Over the origin at the start, at the hips' height, and forward is -Y.
	testing.expect_value(t, [2]f32{value_at(object, "root_positions", 0), value_at(object, "root_positions", 1)}, [2]f32{0, 0})
	testing.expect(t, math.abs(value_at(object, "root_positions", 2) - 1.012) < 0.001)
	testing.expect(t, math.abs(value_at(object, "root_positions", 4) + 1) < 0.001)
	// Rotations stay unit length within what MotionBricks accepts.
	for i in 0 ..< 4 {
		length: f32
		for k in 0 ..< 4 {
			v := value_at(object, "rotations", i * 4 + k)
			length += v * v
		}
		testing.expect(t, math.abs(math.sqrt(length) - 1) < 1e-3)
	}
}

@(test)
every_role_has_its_soma_joint :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	mapping := motion.soma_mapping()
	used: map[int]domain.Role
	for role in domain.Role {
		bone := mapping.bones[role]
		testing.expectf(t, bone >= 0, "%v has no joint", role)
		other, taken := used[bone]
		testing.expectf(t, !taken, "%v and %v share a joint", role, other)
		used[bone] = role
	}
}

// Through files on this system, as the window and the command line do it.
@(test)
a_persons_motion_file_becomes_a_clip :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	skeleton := motion.soma_skeleton()
	count := len(skeleton.bones)
	FRAMES :: 31
	clip := domain.Clip{name = "wave", fps = 60, frames = FRAMES, bone_count = count}
	clip.translations = make([][3]f32, FRAMES * count)
	clip.rotations = make([]quaternion128, FRAMES * count)
	clip.scales = make([][3]f32, FRAMES * count)
	for &scale in clip.scales {
		scale = 1
	}
	arm := domain.find_bone(skeleton, "LeftForeArm")
	for f in 0 ..< FRAMES {
		for bone, i in skeleton.bones {
			clip.translations[f * count + i], clip.rotations[f * count + i] = bone.rest.translation, bone.rest.rotation
		}
		clip.rotations[f * count + arm] = linalg.quaternion_angle_axis_f32(f32(f) / 30, {0, 0, 1}) * clip.rotations[f * count + arm]
	}
	from := fmt.aprintf("%s/a person.bvh", folder)
	testing.expect(t, os.write_entire_file(from, bvh.write(skeleton, clip)) == nil)
	clips := fmt.aprintf("%s/motions/clips", folder)
	to := usecases.motion_clip_free_path(s, clips, from, "")
	testing.expect(t, strings.has_suffix(to, "/a_person.clip.json"), to)
	made, error := usecases.motion_clip_import(s, {path = from, to = to})
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	testing.expect(t, math.abs(made.seconds - 0.5) < 0.02)
	data, read_error := os.read_entire_file(to, context.allocator)
	testing.expect(t, read_error == nil)
	value, _, ok := jsondoc.parse(string(data))
	testing.expect(t, ok)
	object, _ := value.(jsondoc.Object)
	joints, _ := jsondoc.get(object, "joints")
	names, _ := joints.(jsondoc.Array)
	moves := false
	for name in names {
		moves ||= (name.(string) or_else "") == "LeftForeArm"
	}
	testing.expect(t, moves)
	_, again := usecases.motion_clip_import(s, {path = from, to = to})
	testing.expect(t, strings.has_suffix(again, " already exists."), again)

	// Another file of the same name is another clip; the first stays as it was.
	clip.frames = 16
	other := fmt.aprintf("%s/other", folder)
	testing.expect(t, os.make_directory(other) == nil)
	namesake := fmt.aprintf("%s/a person.bvh", other)
	testing.expect(t, os.write_entire_file(namesake, bvh.write(skeleton, clip)) == nil)
	second := usecases.motion_clip_free_path(s, clips, namesake, "")
	testing.expect(t, strings.has_suffix(second, "/a_person_2.clip.json"), second)
	made, error = usecases.motion_clip_import(s, {path = namesake, to = second})
	testing.expect(t, error == "", error)
	testing.expect(t, math.abs(made.seconds - 0.25) < 0.02)
	kept, kept_error := os.read_entire_file(to, context.allocator)
	testing.expect(t, kept_error == nil && string(kept) == string(data))
	third := usecases.motion_clip_free_path(s, clips, namesake, "")
	testing.expect(t, strings.has_suffix(third, "/a_person_3.clip.json"), third)
}
