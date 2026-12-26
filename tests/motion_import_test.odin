package tests

import "core:math"
import "core:math/linalg"
import "core:strconv"
import "core:testing"

import "../src/domain"
import "../src/domain/motion"
import "../src/jsondoc"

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
