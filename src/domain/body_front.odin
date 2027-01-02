package domain

import "core:fmt"
import "core:math/linalg"

import "../formats/model"

// How far apart parts have to be to tell a direction, as a share of the body's
// height: a toe from its foot, a left limb from the right one, and the head of a
// body that lies along the ground from its tail or hips.
@(private = "file")
FRONT_TOE :: f32(.02)
@(private = "file")
FRONT_SIDES :: f32(.04)
@(private = "file")
FRONT_LONG :: f32(.35)

// Which way a body faces as it stands at rest, as an axis of its file, by the
// parts of it that have a front: toes before their feet, left limbs on the left
// by their names, a jaw before the head, and a head before the tail. clear is
// false where fewer than two of them say so or where they differ: then only the
// file knows.
body_front :: proc(skeleton: Skeleton) -> (front: [3]f32, clear: bool) {
	if len(skeleton.bones) == 0 || model.deformation_cloud(skeleton) {
		return
	}
	rig := analyze(skeleton, context.temp_allocator)
	cnames := creature_analyze_skeleton(skeleton)
	flat :: proc(rig: Rig, v: [3]f32) -> [3]f32 {
		return v - rig.up * linalg.dot(v, rig.up)
	}
	toes, left: [3]f32
	// Places and how many: head, jaw, and what is at the far end from a head.
	head, jaw, rear: [4]f32
	put :: proc(sum: ^[4]f32, p: [3]f32) {
		sum^ += {p.x, p.y, p.z, 1}
	}
	Limb :: struct {
		words:  string,
		number: int,
		tier:   Creature_Tier,
	}
	lefts := make(map[Limb][3]f32, 16, context.temp_allocator)
	for name, i in rig.names {
		if name.helper {
			continue
		}
		at, parent := rig.position[i], skeleton.bones[i].parent
		if name.kind == .Toe && parent >= 0 {
			toes += flat(rig, at - rig.position[parent])
		}
		#partial switch cnames[i].part {
		case .Head:
			put(&head, at)
		case .Jaw:
			put(&jaw, at)
		case .Hips, .Tail:
			put(&rear, at)
		case .Arm, .Leg, .Wing:
			if name.side == .Left {
				lefts[{name.words, name.number, cnames[i].tier}] = at
			}
		}
	}
	for name, i in rig.names {
		if name.side == .Right && !name.helper {
			if at, paired := lefts[{name.words, name.number, cnames[i].tier}]; paired {
				left += flat(rig, at - rig.position[i])
			}
		}
	}

	votes := make([dynamic][3]f32, 0, 4, context.temp_allocator)
	vote :: proc(votes: ^[dynamic][3]f32, v: [3]f32, least: f32) {
		if linalg.length(v) > least {
			append(votes, linalg.normalize(v))
		}
	}
	vote(&votes, toes, FRONT_TOE * rig.height)
	vote(&votes, linalg.cross(left, rig.up), FRONT_SIDES * rig.height)
	if head.w > 0 {
		middle := head.xyz / head.w
		if jaw.w > 0 {
			vote(&votes, flat(rig, jaw.xyz / jaw.w - middle), FRONT_TOE * rig.height)
		}
		if rear.w > 0 {
			vote(&votes, flat(rig, middle - rear.xyz / rear.w), FRONT_LONG * rig.height)
		}
	}
	if len(votes) < 2 {
		return
	}
	for v in votes {
		front += v
	}
	axis := 0
	for k in 1 ..< 3 {
		axis = abs(front[k]) > abs(front[axis]) ? k : axis
	}
	way: [3]f32
	way[axis] = front[axis] < 0 ? -1 : 1
	for v in votes {
		if linalg.dot(v, way) < .7 {
			return 0, false
		}
	}
	return way, true
}

// A direction of a file, as its maker would say it.
axis_name :: proc(axis: [3]f32, allocator := context.allocator) -> string {
	names := [3]string{"X", "Y", "Z"}
	for v, k in axis {
		if v != 0 {
			return fmt.aprintf("%s%s", v < 0 ? "-" : "+", names[k], allocator = allocator)
		}
	}
	return ""
}
