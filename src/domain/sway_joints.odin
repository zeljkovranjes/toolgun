package domain

import "core:math"
import "core:math/linalg"

import "../formats/model"
import "../formats/vmdl"

// What holds a swayed bone to the one before it. A soft weld springs it back to
// its pose; the other joints say which ways it may move, and a soft weld beside
// them adds the spring, or only slows the bone down when it is to hang loose.
//
// s&box shows only how a loose bone of a worn part turns, never that it moved
// away: a slider there does nothing, and shows only in a ragdoll. It cannot
// read a model with a Null joint in it at all (it throws on the whole model's
// physics), so Null is written as what it means: a body and no joint.
Sway_Joint :: enum u8 {
	Weld,
	Conical,
	Revolute,
	Spherical,
	Prismatic,
	Null,
}

SWAY_JOINT_WORDS := [Sway_Joint]string {
	.Weld      = "weld",
	.Conical   = "conical",
	.Revolute  = "revolute",
	.Spherical = "spherical",
	.Prismatic = "prismatic",
	.Null      = "null",
}

// Which way a hinge swings or a slider slides: across the body, the other way
// across the chain, or about (along) the bone itself.
Sway_Axis :: enum u8 {
	Side,
	Front,
	Bone,
	// A way of its own (Sway_Hold's way): across a flap's width where that is
	// neither of the body's.
	Width,
}

SWAY_AXIS_WORDS := [Sway_Axis]string {
	.Side  = "side",
	.Front = "front",
	.Bone  = "bone",
	.Width = "width",
}

Sway_Hold :: struct {
	joint: Sway_Joint,
	// No spring: the bone hangs and swings freely.
	loose: bool,
	axis:  Sway_Axis,
	// Conical: how far it may lean from its pose, and turn about itself.
	swing: f32,
	twist: f32,
	// Revolute (degrees) and prismatic (centimetres): how far either way.
	low:   f32,
	high:  f32,
	// The way it opens on the axis Width, in the model.
	way:   [3]f32,
}

SWAY_HOLDS := [Sway_Joint]Sway_Hold {
	.Weld      = {},
	.Conical   = {joint = .Conical, swing = 30, twist = 10},
	.Revolute  = {joint = .Revolute, low = -45, high = 45},
	.Spherical = {joint = .Spherical, loose = true},
	.Prismatic = {joint = .Prismatic, axis = .Bone, low = -3, high = 3},
	.Null      = {joint = .Null, loose = true},
}

SWAY_SWING_RANGE :: [2]f32{1, 120}
SWAY_TWIST_RANGE :: [2]f32{0, 170}
SWAY_HINGE_RANGE :: 170
SWAY_SLIDE_RANGE :: 50

// The weld that only slows a loose bone down: too weak to pull it back, its
// damping this many times the chain's. Every spring is stiffer than that.
@(private = "file")
SWAY_LOOSE_FREQUENCY :: 0.25
@(private = "file")
SWAY_LOOSE_DAMPING :: 40

// The linear spring of the weld beside another joint, which already holds the
// bone in its place: next to nothing. Two joints holding the same point work
// against each other, and a chain of 20 bones flies apart.
@(private = "file")
SWAY_BESIDE_FREQUENCY :: 1

// A line closer than this to one of the body's own (the cosine of 5 degrees)
// is that one.
@(private)
SWAY_NEAR_AXIS :: 0.9962

// How strongly the air slows a chain's bodies at damping 1. Without it nothing
// slows a chain's swing as a whole and it never comes to rest; much more has
// it stream out flat behind a runner.
@(private)
SWAY_DRAG :: 2.5

@(private = "file")
SWAY_CM_PER_INCH :: 2.54

// The furthest a hinge or a slider may be set to go either way.
sway_reach :: proc(joint: Sway_Joint) -> f32 {
	return joint == .Prismatic ? SWAY_SLIDE_RANGE : SWAY_HINGE_RANGE
}

// Whether the chain's stiffness does anything.
sway_springs :: proc(h: Sway_Hold) -> bool {
	return !h.loose
}

// The directions a chain can move in: across the body and the other way
// across the chain, with what each is called.
Sway_Way :: enum u8 {
	Side_To_Side,
	Forward_And_Back,
	Up_And_Down,
	Bone,
	Width,
}

// The way a chain moves for an axis, and its direction in the model (towards
// the left, the front, up, or the chain's end). A tail that points back swings
// up and down where hair that hangs swings forward and back. width is the way
// of the axis Width.
sway_way :: proc(rig: Rig, along: [3]f32, axis: Sway_Axis, width: [3]f32 = {}) -> (way: Sway_Way, direction: [3]f32) {
	if axis == .Bone {
		return .Bone, along
	}
	if axis == .Width {
		return .Width, width
	}
	// The two the chain points along least, so they stay across each other
	// however it lies.
	side, front := Sway_Way.Side_To_Side, Sway_Way.Forward_And_Back
	sideways := abs(linalg.dot(along, rig.left)) > 0.7
	if sideways {
		side = .Forward_And_Back
	}
	if sideways || abs(linalg.dot(along, rig.up)) < abs(linalg.dot(along, rig.forward)) {
		front = .Up_And_Down
	}
	way = axis == .Side ? side : front
	#partial switch way {
	case .Side_To_Side:
		direction = rig.left
	case .Forward_And_Back:
		direction = rig.forward
	case .Up_And_Down:
		direction = rig.up
	}
	return
}

// The way a chain points: its first stretch.
sway_along :: proc(c: Sway_Chain, position: [][3]f32) -> [3]f32 {
	if len(c.bones) > 1 {
		if way := position[c.bones[1]] - position[c.bones[0]]; linalg.length(way) > 1e-6 {
			return linalg.normalize(way)
		}
	}
	return linalg.length(c.tip_way) > 1e-6 ? linalg.normalize(c.tip_way) : {0, 0, -1}
}

// The line a joint's frame has its Z axis on, in the model: what a hinge turns
// about (a positive angle moves the bone's end towards the way's direction),
// what a slider slides along, and for a cone the bone itself.
sway_joint_line :: proc(rig: Rig, h: Sway_Hold, chain_along, bone_along: [3]f32) -> [3]f32 {
	if h.joint == .Conical || h.axis == .Bone {
		return bone_along
	}
	_, direction := sway_way(rig, chain_along, h.axis, h.way)
	if h.joint == .Prismatic {
		return direction
	}
	line := linalg.cross(chain_along, direction)
	return linalg.length(line) > 1e-4 ? linalg.normalize(line) : bone_along
}

// Has a chain's hinge or slider move another way. Its limits stay on their
// sides: where the new way points against the old one they change places.
sway_turn_axis :: proc(c: ^Sway_Chain, skeleton: Skeleton, axis: Sway_Axis) {
	h := &c.hold
	rig := analyze(skeleton, context.temp_allocator)
	along := sway_along(c^, rig.position)
	_, before := sway_way(rig, along, h.axis, h.way)
	h.axis, h.way = axis, axis == .Width ? c.out : {}
	if _, after := sway_way(rig, along, h.axis, h.way); linalg.dot(before, after) < -1e-4 {
		h.low, h.high = -h.high, -h.low
	}
}

// How fast a spring's end moves a step later: pulled to where the animation has
// it and slowed against the animation's own speed there (carried). pace is in
// radians a second. The slowing is worked out from the speed it leaves, so that
// no stiffness and damping throw the end about.
sway_spring_speed :: proc(at, speed, goal, carried: [3]f32, pace, damping, step: f32) -> [3]f32 {
	slowed := 2 * damping * pace * step
	return (speed + (goal - at) * pace * pace * step + carried * slowed) / (1 + slowed)
}

// A bone's joints: the one that limits it, if any, and the weld beside it.
// parent is the body it hangs from, bone_along the bone's own way, strength
// what sway_strength says of it.
@(private)
sway_bone_joints :: proc(out: ^[dynamic]vmdl.Physics_Joint, rig: Rig, c: Sway_Chain, base: vmdl.Physics_Joint, parent: Transform, chain_along, bone_along: [3]f32, taper, strength, scale: f32) {
	h := c.hold
	if h.joint == .Null {
		return
	}
	if h.joint != .Weld {
		j := base
		line := model.rotate(linalg.quaternion_inverse(parent.rotation), sway_joint_line(rig, h, chain_along, bone_along))
		j.angles = qangle(sway_turn_z_to(line))
		switch h.joint {
		case .Conical:
			j.class = .Conical
			j.swing_limited, j.swing = true, h.swing
			j.twist_limited, j.twist_min, j.twist_max = true, -h.twist, h.twist
		case .Revolute:
			j.class = .Revolute
			j.limited, j.min_angle, j.max_angle = true, h.low, h.high
		case .Spherical:
			j.class = .Spherical
		case .Prismatic:
			j.class = .Prismatic
			j.limited, j.min_offset, j.max_offset = true, h.low / SWAY_CM_PER_INCH, h.high / SWAY_CM_PER_INCH
		case .Weld, .Null:
		}
		append(out, j)
	}
	frequency, damping := c.settings.stiffness * taper * strength * scale, c.settings.damping * taper * strength
	if h.joint == .Prismatic {
		frequency, damping = c.settings.stiffness * taper, c.settings.damping
	}
	if h.loose {
		frequency, damping = SWAY_LOOSE_FREQUENCY, c.settings.damping * SWAY_LOOSE_DAMPING
	}
	w := base
	w.class, w.soft = .Weld, true
	w.linear_frequency, w.linear_damping = vmdl.SWAY_LINEAR_FREQUENCY, vmdl.SWAY_LINEAR_DAMPING
	w.angular_frequency, w.angular_damping = frequency, damping
	if h.joint != .Weld {
		w.linear_frequency = SWAY_BESIDE_FREQUENCY
	}
	if h.joint == .Prismatic {
		// The spring is along the slide; the bone keeps its pose otherwise.
		w.linear_frequency, w.linear_damping = frequency, damping
		w.angular_frequency, w.angular_damping = vmdl.SWAY_STIFF_FREQUENCY, vmdl.SWAY_STIFF_DAMPING
	}
	append(out, w)
}

// What a chain's first bone is held by, from the joints written for it.
// springs is false when the weld only slows it (stiffness is not known then).
@(private)
sway_read_hold :: proc(rig: Rig, joints: []vmdl.Physics_Joint, parent: Transform, chain_along, bone_along: [3]f32) -> (h: Sway_Hold, settings: Sway_Settings, springs: bool) {
	line: [3]f32
	weld: Maybe(vmdl.Physics_Joint)
	for j in joints {
		if j.class == .Weld {
			weld = j
			continue
		}
		line = model.rotate(parent.rotation, model.rotate(sway_angles_turn(j.angles), [3]f32{0, 0, 1}))
		#partial switch j.class {
		case .Conical:
			h = SWAY_HOLDS[.Conical]
			h.swing = j.swing_limited ? j.swing : SWAY_SWING_RANGE[1]
			h.twist = j.twist_limited ? max(-j.twist_min, j.twist_max) : SWAY_TWIST_RANGE[1]
		case .Revolute:
			h = SWAY_HOLDS[.Revolute]
			h.low, h.high = -SWAY_HINGE_RANGE, SWAY_HINGE_RANGE
			if j.limited {
				h.low, h.high = j.min_angle, j.max_angle
			}
		case .Spherical:
			h = SWAY_HOLDS[.Spherical]
		case .Prismatic:
			h = SWAY_HOLDS[.Prismatic]
			h.low, h.high = -SWAY_SLIDE_RANGE, SWAY_SLIDE_RANGE
			if j.limited {
				h.low, h.high = j.min_offset * SWAY_CM_PER_INCH, j.max_offset * SWAY_CM_PER_INCH
			}
		}
	}
	if h.joint == .Revolute || h.joint == .Prismatic {
		best, flipped := f32(-1), false
		for axis in ([3]Sway_Axis{.Side, .Front, .Bone}) {
			try := h
			try.axis = axis
			if near := linalg.dot(line, sway_joint_line(rig, try, chain_along, bone_along)); abs(near) > best {
				best, flipped = abs(near), near < 0
				h.axis = axis
			}
		}
		if best < SWAY_NEAR_AXIS {
			h.axis = .Width
			h.way = h.joint == .Prismatic ? line : linalg.normalize(linalg.cross(line, chain_along))
		} else if flipped {
			// The same line the other way round: what is back there is forth here.
			h.low, h.high = -h.high, -h.low
		}
	}
	settings.on = true
	w, has := weld.?
	if !has {
		h.loose = true
		return h, settings, false
	}
	settings.stiffness, settings.damping = w.angular_frequency, w.angular_damping
	if h.joint == .Prismatic {
		settings.stiffness, settings.damping = w.linear_frequency, w.linear_damping
	}
	if h.joint != .Weld && settings.stiffness <= SWAY_LOOSE_FREQUENCY * 1.01 {
		h.loose = true
		settings.damping /= SWAY_LOOSE_DAMPING
		return h, settings, false
	}
	h.loose = false
	return h, settings, true
}

// The shortest turn that brings the Z axis onto a line.
@(private = "file")
sway_turn_z_to :: proc(line: [3]f32) -> quaternion128 {
	if line.z < -0.99999 {
		return linalg.quaternion_angle_axis_f32(math.PI, {1, 0, 0})
	}
	return linalg.quaternion_between_two_vector3_f32({0, 0, 1}, line)
}

// qangle undone: ModelDoc's pitch, yaw and roll as a rotation.
@(private = "file")
sway_angles_turn :: proc(angles: [3]f32) -> quaternion128 {
	r := angles * math.RAD_PER_DEG
	return linalg.quaternion_angle_axis_f32(r.y, {0, 0, 1}) * linalg.quaternion_angle_axis_f32(r.x, {0, 1, 0}) * linalg.quaternion_angle_axis_f32(r.z, {1, 0, 0})
}
