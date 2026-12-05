package unrealimport

import "core:math/linalg"

import "../../domain"
import "../../formats/unreal"
import "../../formats/vmdl"

// A skeletal mesh's physics asset as s&box physics (the Ragdoll tool's
// lists): each body's shapes on its bone, each constraint a joint with its
// limits, a hitbox for each body tagged as the Ragdoll tool tags the bone's
// part. Bone frames map as convert_skeleton maps them (mirrored, inches), so
// a point in a bone's frame maps as a position does.
//
// Unreal's constraint twists about its frame's X and swings about Z (swing1)
// and Y (swing2), symmetric about the frame; s&box's conical joint twists
// about its frame's Z inside one swing cone. The wider limited swing becomes
// the cone. A constraint with its twist and one swing locked is a hinge,
// written as the Ragdoll tool writes one: a cone with a little play whose
// twist runs about the hinge axis.
convert_physics :: proc(p: unreal.Physics_Asset, bones: []unreal.Mesh_Bone, allocator := context.allocator) -> (out: vmdl.Physics, skipped: int) {
	context.allocator = allocator
	reference := domain.ragdoll_reference_default()
	parent_of :: proc(bones: []unreal.Mesh_Bone, name: string) -> string {
		for b in bones {
			if b.name == name && b.parent >= 0 {
				return bones[b.parent].name
			}
		}
		return ""
	}
	known :: proc(bones: []unreal.Mesh_Bone, name: string) -> bool {
		for b in bones {
			if b.name == name {
				return true
			}
		}
		return false
	}
	shapes := make([dynamic]vmdl.Physics_Shape)
	hitboxes := make([dynamic]vmdl.Hitbox)
	for body in p.bodies {
		if !known(bones, body.bone) {
			skipped += 1
			continue
		}
		bone := vmdl.bone_name(body.bone)
		tags, _ := domain.ragdoll_named_part(reference, body.bone, parent_of(bones, body.bone))
		hitbox := false
		for s in convert_collision(body.shapes, context.temp_allocator) {
			out_shape := vmdl.Physics_Shape {
				bone = bone,
			}
			switch s.kind {
			case .Capsule:
				out_shape.class = .Capsule
				out_shape.radius, out_shape.point0, out_shape.point1 = s.radius, s.point0, s.point1
			case .Sphere:
				out_shape.class = .Sphere
				out_shape.radius, out_shape.point0, out_shape.point1 = s.radius, s.point0, s.point0
			case .Box:
				out_shape.class = .Box
				out_shape.origin = s.origin
				out_shape.angles = domain.qangle(linalg.quaternion_from_matrix3_f32(s.axes))
				out_shape.dimensions = s.dimensions
			case .Hull:
				out_shape.class = .Hull
				out_shape.points = make([][3]f32, len(s.points))
				copy(out_shape.points, s.points)
				out_shape.name = bone
			}
			append(&shapes, out_shape)
			if hitbox || s.kind == .Hull {
				continue
			}
			hitbox = true
			h := vmdl.Hitbox {
				name = bone,
				bone = bone,
				tags = tags,
			}
			if s.kind == .Box {
				// Along the box's longest side, as thick as its middle side.
				long := 0
				for k in 1 ..< 3 {
					if s.dimensions[k] > s.dimensions[long] {
						long = k
					}
				}
				half := s.dimensions * 0.5
				h.radius = min(half[(long + 1) % 3], half[(long + 2) % 3])
				axis := s.axes[long] * max(half[long] - h.radius, 0)
				h.point0, h.point1 = s.origin - axis, s.origin + axis
			} else {
				h.radius, h.point0, h.point1 = s.radius, s.point0, s.point1
			}
			append(&hitboxes, h)
		}
	}
	joints := make([dynamic]vmdl.Physics_Joint)
	for c in p.constraints {
		if !known(bones, c.child) || !known(bones, c.parent) {
			skipped += 1
			continue
		}
		_, friction := domain.ragdoll_named_part(reference, c.child, c.parent)
		f := c.parent_frame
		x := linalg.normalize0(to_sbox_direction(f.x))
		y := linalg.normalize0(to_sbox_direction(f.y))
		y = linalg.normalize0(y - linalg.dot(y, x) * x)
		// The frame's Z, mirrored: the mirror reverses a cross product.
		z := -linalg.cross(x, y)
		j := vmdl.Physics_Joint {
			parent    = vmdl.bone_name(c.parent),
			child     = vmdl.bone_name(c.child),
			origin    = to_sbox_position(f.position),
			collision = c.collision,
			friction  = friction,
			class     = .Conical,
		}
		locked :: proc(m: unreal.Constraint_Motion) -> bool {return m == .Locked}
		limit :: proc(m: unreal.Constraint_Motion, degrees: f32) -> f32 {return m == .Locked ? 0 : degrees}
		switch {
		case locked(c.twist_motion) && locked(c.swing1_motion) && locked(c.swing2_motion):
			j.class = .Weld
			j.angles = domain.qangle(frame_rotation(x, y))
		case locked(c.twist_motion) && locked(c.swing2_motion) != locked(c.swing1_motion):
			// A hinge about Z (swing1) or Y (swing2): the frame turned so
			// that axis is its Z, the limb (X) its X.
			hinge := locked(c.swing2_motion) ? z : y
			degrees := locked(c.swing2_motion) ? limit(c.swing1_motion, c.swing1) : limit(c.swing2_motion, c.swing2)
			free := locked(c.swing2_motion) ? c.swing1_motion == .Free : c.swing2_motion == .Free
			j.angles = domain.qangle(frame_rotation(x, linalg.cross(hinge, x)))
			j.swing_limited, j.swing = true, domain.RAGDOLL_HINGE_PLAY
			j.twist_limited, j.twist_min, j.twist_max = !free, -degrees, degrees
		case:
			// Twist about X: the frame turned so X is its Z.
			j.angles = domain.qangle(frame_rotation(z, y))
			swing_free := c.swing1_motion == .Free || c.swing2_motion == .Free
			j.swing_limited, j.swing = !swing_free, max(limit(c.swing1_motion, c.swing1), limit(c.swing2_motion, c.swing2))
			twist := limit(c.twist_motion, c.twist)
			j.twist_limited, j.twist_min, j.twist_max = c.twist_motion != .Free, -twist, twist
		}
		append(&joints, j)
	}
	return {shapes = shapes[:], joints = joints[:], hitboxes = hitboxes[:]}, skipped
}

// The rotation whose X axis is x and whose Y is y (square to x), right-handed.
@(private)
frame_rotation :: proc(x, y: [3]f32) -> quaternion128 {
	X := linalg.normalize0(x)
	Y := linalg.normalize0(y - linalg.dot(y, X) * X)
	Z := linalg.cross(X, Y)
	m := matrix[3, 3]f32{
		X.x, Y.x, Z.x,
		X.y, Y.y, Z.y,
		X.z, Y.z, Z.z,
	}
	return linalg.normalize(linalg.quaternion_from_matrix3_f32(m))
}
