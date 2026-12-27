package hold

import "core:math"
import "core:slice"

import "../weapon"

// Someone else at the other end of the item.
Partner :: struct {
	motion: Motion,
	rig:    ^weapon.Character_Rig,
	// From the partner's space into the character's own, in every frame.
	place:  []XForm,
}

// The partner's side of a fit.
Partner_Result :: struct {
	motion:  Motion,
	changed: []bool,
	marks:   []Mark,
	// How much further apart the two would have to stand, in; below 0 closer.
	apart:   f32,
}

// A thing narrower than this is held at its sides, a wider one from below.
@(private = "file")
SIDES :: f32(24)
// Between someone's hips and the end of what they carry.
@(private = "file")
STAND :: f32(11)

// The item as two carry it: its length along the line between them.
@(private = "file")
turned :: proc "contextless" (item: ^Item) -> (middle, half: Vec3, turn: f32) {
	middle, half = (item.low + item.high) / 2, (item.high - item.low) / 2
	if half.y > half.x {
		return middle, {half.y, half.x, half.z}, math.PI / 2
	}
	return
}

// The hands of whoever stands at the near end and looks along the item, or,
// far, at the other one and looks back.
@(private)
end_hands :: proc(item: ^Item, rig: ^weapon.Character_Rig, far: bool) -> (hands: [Side]weapon.Hand_Pose) {
	middle, half, turn := turned(item)
	from := XForm{middle, weapon.axis_angle(weapon.UNIT_Z, turn + (far ? math.PI : 0))}
	for side in Side {
		r := side == .Left ? &rig.left : &rig.right
		out: f32 = side == .Left ? 1 : -1
		palm, normal, along: Vec3
		if half.y * 2 <= SIDES {
			palm = {-half.x + min(half.x * .5, 5), out * (half.y + r.hand_length * .07), -half.z * .4}
			normal, along = {0, -out, 0}, weapon.normalize(Vec3{1, 0, -.35})
		} else {
			// Under its edge, the arm hanging down to it: the fingers hook in
			// from outside, half down.
			palm = {-half.x - r.hand_length * .05, out * min(half.y * .6, 9), -half.z + 1}
			normal, along = weapon.normalize(Vec3{1, 0, .5}), weapon.normalize(Vec3{.5, 0, -1})
		}
		p := weapon.hand_pose_open(r, {})
		p.wrist.rot = weapon.q_normalize(weapon.q_mul(weapon.from_axes(along, normal), weapon.conj(weapon.from_axes(r.finger_direction, r.palm_normal))))
		p.wrist.pos = palm - weapon.rotate(p.wrist.rot, r.palm_center)
		p.wrist = weapon.compose(from, p.wrist)
		for kind in p.has {
			for &joint in p.flex[kind] {
				joint = kind == .Thumb ? .05 : half.y * 2 <= SIDES ? .15 : .75
			}
		}
		hands[side] = p
	}
	return
}

// Where the item is between the two in a frame: from the middle of one pair
// of hands to that of the other, and level across.
@(private)
between_two :: proc(item: ^Item, body: ^Body, other_body: ^Body, place: XForm, hands: ^Hands_At, i: int) -> XForm {
	f, g := &body.frames[i], &other_body.frames[i]
	near := (f.palm[.Left] + f.palm[.Right]) / 2
	far := weapon.transform_point(place, (g.palm[.Left] + g.palm[.Right]) / 2)
	// Who stands where counts for the direction, the hands for the height.
	line := weapon.transform_point(place, g.hips) - f.hips
	line.z = 0
	length := max(weapon.length(line), 1)
	line = line / length
	line.z = clamp((far.z - near.z) / length, -.35, .35)
	line = weapon.safe_normalize(line, f.forward)
	middle, half, turn := turned(item)
	x: XForm
	x.rot = weapon.q_normalize(weapon.q_mul(weapon.from_axes(line, weapon.cross(weapon.UNIT_Z, line)), weapon.axis_angle(weapon.UNIT_Z, -turn)))
	center := (f.hips + weapon.transform_point(place, g.hips)) / 2
	held := weapon.rotate(x.rot, (palm_on(body, hands, .Left) + palm_on(body, hands, .Right)) / 2 - middle)
	center.z = (near.z + far.z) / 2 - held.z + weapon.dot(line, held) * line.z
	// What is tall hangs low, or nobody would see over it: its top stays under
	// the shoulders, as far as arms and floor allow.
	shoulders := (f.shoulder[.Left].z + f.shoulder[.Right].z) / 2
	arm := weapon.distance(f.shoulder[.Left], f.elbow[.Left]) + weapon.distance(f.elbow[.Left], f.hand[.Left].pos)
	top := min(center.z + half.z, shoulders - 4)
	center.z = max(top - half.z, shoulders - arm * .93 - held.z, body.floor + half.z + 2)
	x.pos = center - weapon.rotate(x.rot, middle)
	return x
}

@(private)
fit_partner :: proc(item: ^Item, body, own_body: ^Body, partner: ^Partner, own: ^Result, weights: [][]f32, d: Document, allocator := context.allocator) -> (p: Partner_Result) {
	r: Result
	r.main, r.blocks = .Right, own.blocks
	r.item = make([]XForm, own.motion.frames, context.temp_allocator)
	for x, i in own.item {
		r.item[i] = weapon.compose(weapon.inverse(partner.place[i]), x)
	}
	r.motion = partner.motion
	r.motion.locals = slice.clone(partner.motion.locals, allocator)
	r.changed = make([]bool, len(partner.motion.skeleton.bones), allocator)
	hands := make([]Hands_At, own.motion.frames, context.temp_allocator)
	ends := end_hands(item, partner.rig, far = true)
	for &h in hands {
		h.pose = ends
	}
	// Only what is done together is theirs too.
	blocks := slice.clone(own.blocks, context.temp_allocator)
	for &b in blocks {
		b.kind = b.kind == .Both || b.kind == .Use ? .Both : .Free
	}
	r.blocks = blocks
	other := d
	other.actions, other.head = nil, 0
	goals := hand_goals(item, body, &r, hands, weights, other)
	reach_item(item, body, &r, hands, goals, weights, other)
	before := partner.motion
	p = {motion = r.motion, changed = r.changed, marks = check(&before, body, &r, goals, nil, allocator)}
	_, half, _ := turned(item)
	apart := make([dynamic]f32, context.temp_allocator)
	for &f, i in body.frames {
		if goals[.Left][i].weight > .99 {
			away := weapon.transform_point(partner.place[i], f.hips) - own_body.frames[i].hips
			away.z = 0
			append(&apart, half.x * 2 + STAND * 2 - weapon.length(away))
		}
	}
	if len(apart) > 0 {
		slice.sort(apart[:])
		p.apart = apart[len(apart) / 2]
	}
	return
}
