package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:testing"

import "../src/domain"

// An upright figure of boxes, 1.76 m tall at scale 1: a trunk, a head, two
// arms and two legs with feet, in centimetres, facing +X.
made_figure :: proc(scale: f32 = 1) -> domain.Anim_Body {
	Part :: struct {
		name, parent: string,
		at:           [3]f32,
		low, high:    [3]f32,
	}
	parts := make([dynamic]Part)
	append(&parts,
		Part{"Hips", "", {0, 0, 95}, {-9, -15, 86}, {9, 15, 108}},
		Part{"Spine", "Hips", {0, 0, 108}, {-8, -13, 108}, {8, 13, 124}},
		Part{"Chest", "Spine", {0, 0, 124}, {-10, -16, 124}, {10, 16, 147}},
		Part{"Neck", "Chest", {0, 0, 148}, {-4, -4, 147}, {4, 4, 157}},
		Part{"Head", "Neck", {0, 0, 157}, {-9, -8, 157}, {10, 8, 176}},
	)
	for side in ([2]string{"Left", "Right"}) {
		y := side == "Left" ? f32(1) : -1
		box :: proc(y, x0, x1, y0, y1, z0, z1: f32) -> ([3]f32, [3]f32) {
			return {x0, min(y * y0, y * y1), z0}, {x1, max(y * y0, y * y1), z1}
		}
		low, high := box(y, -4, 4, 19, 47, 139, 147)
		append(&parts, Part{fmt.aprintf("%sUpperArm", side), "Chest", {0, 19 * y, 143}, low, high})
		low, high = box(y, -3, 3, 47, 73, 140, 146)
		append(&parts, Part{fmt.aprintf("%sLowerArm", side), fmt.aprintf("%sUpperArm", side), {0, 47 * y, 143}, low, high})
		low, high = box(y, -4, 4, 73, 90, 141, 145)
		append(&parts, Part{fmt.aprintf("%sHand", side), fmt.aprintf("%sLowerArm", side), {0, 73 * y, 143}, low, high})
		low, high = box(y, -7, 7, 3, 16, 50, 90)
		append(&parts, Part{fmt.aprintf("%sUpperLeg", side), "Hips", {0, 9 * y, 92}, low, high})
		low, high = box(y, -5, 5, 4, 14, 9, 50)
		append(&parts, Part{fmt.aprintf("%sLowerLeg", side), fmt.aprintf("%sUpperLeg", side), {2, 9 * y, 50}, low, high})
		low, high = box(y, -6, 14, 5, 13, 0, 9)
		append(&parts, Part{fmt.aprintf("%sFoot", side), fmt.aprintf("%sLowerLeg", side), {0, 9 * y, 9}, low, high})
		low, high = box(y, 14, 20, 5, 13, 0, 5)
		append(&parts, Part{fmt.aprintf("%sToes", side), fmt.aprintf("%sFoot", side), {14, 9 * y, 3}, low, high})
	}
	bones := make([dynamic]domain.Bone)
	positions := make([dynamic][3]f32)
	joints := make([dynamic][4]u16)
	weights := make([dynamic][4]f32)
	indices := make([dynamic]u32)
	for part, i in parts {
		parent, above := -1, [3]f32{}
		for other, k in parts[:i] {
			if other.name == part.parent {
				parent, above = k, other.at
			}
		}
		append(&bones, domain.Bone{name = part.name, parent = parent, rest = {(part.at - above) * scale, 1, {1, 1, 1}}})
		// Each side in a grid, so that its middle is skin as well.
		for axis in 0 ..< 3 {
			for side in 0 ..< 2 {
				first := u32(len(positions))
				for a in 0 ..< 4 {
					for b in 0 ..< 4 {
						t := [3]f32{}
						t[axis], t[(axis + 1) % 3], t[(axis + 2) % 3] = f32(side), f32(a) / 3, f32(b) / 3
						append(&positions, (part.low + (part.high - part.low) * t) * scale)
						append(&joints, [4]u16{u16(i), 0, 0, 0})
						append(&weights, [4]f32{1, 0, 0, 0})
					}
				}
				for a in 0 ..< u32(3) {
					for b in 0 ..< u32(3) {
						k := first + a * 4 + b
						append(&indices, k, k + 4, k + 1, k + 1, k + 4, k + 5)
					}
				}
			}
		}
	}
	mesh := domain.Mesh{name = "skin", positions = positions[:], joints = joints[:], weights = weights[:], indices = indices[:]}
	mesh.parts = make([]domain.Mesh_Part, 1)
	mesh.parts[0] = {count = len(indices)}
	meshes := make([]domain.Mesh, 1)
	meshes[0] = mesh
	skeleton := domain.Skeleton{bones = bones[:], up_axis = .Z, unit_meters = .01, unit_stated = true}
	mapping, _ := domain.detect_mapping(skeleton, nil)
	return domain.anim_body(skeleton, {}, meshes, domain.build_profile(skeleton, mapping), 0, {}, {})
}

// Where a figure's hips, feet and hands are at a moment. The feet and hands are
// where their soles and palms are.
Made_Pose :: struct {
	hips:  [3]f32,
	// Degrees the trunk leans forward.
	lean:  f32,
	feet:  [2][3]f32,
	hands: [2][3]f32,
}

// A clip of a figure made from such moments: left first.
made_clip :: proc(body: domain.Anim_Body, name: string, seconds, fps, scale: f32, pose: proc(t: f32) -> Made_Pose) -> domain.Clip {
	n := len(body.skeleton.bones)
	frames := int(math.round(seconds * fps)) + 1
	clip := domain.Clip {
		name = name, fps = fps, frames = frames, bone_count = n,
		translations = make([][3]f32, frames * n), rotations = make([]quaternion128, frames * n), scales = make([][3]f32, frames * n),
	}
	local := make([]domain.Transform, n)
	world := make([]domain.Transform, n)
	for f in 0 ..< frames {
		p := pose(f32(f) / fps)
		for b, i in body.skeleton.bones {
			local[i] = b.rest
		}
		local[0].translation = p.hips * scale
		local[0].rotation = linalg.quaternion_angle_axis_f32(p.lean * math.RAD_PER_DEG, [3]f32{0, 1, 0})
		// Knees and elbows bent the way they bend, for the solve to start from.
		bend :: proc(local: []domain.Transform, bone: int, degrees: f32, axis: [3]f32) {
			local[bone].rotation = linalg.quaternion_angle_axis_f32(degrees * math.RAD_PER_DEG, axis)
		}
		for foot in body.feet {
			bend(local, foot.chain[0], -40, {0, 1, 0})
			bend(local, foot.chain[1], 80, {0, 1, 0})
		}
		for hand in body.hands {
			side: f32 = hand.slot == "left" ? 1 : -1
			bend(local, hand.chain[len(hand.chain) - 3], 50 * side, {-1, 0, .3})
			bend(local, hand.chain[len(hand.chain) - 2], 70 * side, {0, 0, -1})
		}
		goals := make([dynamic]domain.Anim_Goal, context.temp_allocator)
		for foot in body.feet {
			side := foot.slot == "left" ? 0 : 1
			append(&goals, domain.Anim_Goal{chain = foot.chain, at = (p.feet[side] + {0, 0, 9}) * scale, rotation = 1, pole = {1, 0, 0}})
		}
		for hand in body.hands {
			side := hand.slot == "left" ? 0 : 1
			append(&goals, domain.Anim_Goal{chain = hand.chain, at = (p.hands[side] + {0, side == 0 ? -8 : 8, 2}) * scale, rotation = 1, pole = {0, side == 0 ? 1 : -1, -.5}})
		}
		domain.anim_hold(body.skeleton, local, world, goals[:])
		domain.anim_set_frame(&clip, f, local)
	}
	return clip
}

@(private = "file")
eased :: proc(x: f32) -> f32 {
	t := clamp(x, 0, 1)
	return t * t * (3 - 2 * t)
}

// Over a rail a metre high at x 0: hands on it from .3 to .72 s, off the floor
// from .45 to 1.35.
@(private = "file")
vault :: proc(t: f32) -> (p: Made_Pose) {
	s := clamp((t - .45) / .9, 0, 1)
	arc := math.sin(math.PI * s) * math.sin(math.PI * s)
	x := -35 + 95 * eased(s)
	p.hips = {x, 0, 90 + 30 * arc}
	p.lean = 20 * (1 - s) * eased(t / .3) + 45 * arc
	up := 116 * eased(s / .4) * (1 - eased((s - .68) / .32))
	for side in 0 ..< 2 {
		y := side == 0 ? f32(9) : -9
		p.feet[side] = {x - 35 * math.sin(math.PI * s), y, up}
		on := [3]f32{0, y * 2.5, 100}
		hang := [3]f32{x + 15, y * 3, p.hips.z + 2}
		p.hands[side] = linalg.lerp(hang, on, eased(t / .3) * (1 - eased((t - .72) / .25)))
	}
	return
}

// A vault over a rail of 1 m goes over one of 1.2 and one of .7: the hands on
// it, the trunk as clear of it, the feet still on the floor.
@(test)
fit_takes_a_vault_to_another_rail :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	body := made_figure()
	testing.expect(t, len(body.feet) == 2 && len(body.hands) == 2, "a figure has two feet and two hands")
	take := domain.anim_take(body, made_clip(body, "vault", 1.8, 60, 1, vault), false)
	// The trunk's lowest skin over the rail.
	clear_of :: proc(body: domain.Anim_Body, take: domain.Anim_Take, rail: f32) -> f32 {
		low := max(f32)
		for f in 0 ..< take.clip.frames {
			for p, i in body.outline {
				at := take.skin[f * len(body.outline) + i]
				if p.bone <= 2 && abs(at.x) < 4 {
					low = min(low, at.z)
				}
			}
		}
		return low - rail
	}
	was := clear_of(body, take, 100)
	for rail in ([?]f32{1.2, .7, 1}) {
		r := domain.anim_fit(body, take, {{what = "hands", kind = .Rail, height = rail}})
		if !testing.expectf(t, r.problem == "" && len(r.short) == 0, "%v m: %s %v", rail, r.problem, r.short) {
			continue
		}
		again := domain.anim_take(body, r.clip, false)
		off, floor, moved: f32
		for hand in body.hands {
			for f in 20 ..= 39 {
				lowest := max(f32)
				for k in hand.soles {
					lowest = min(lowest, again.skin[f * len(body.outline) + k].z)
				}
				off = max(off, abs(lowest - rail * 100))
			}
		}
		for foot in body.feet {
			for f in 0 ..< again.clip.frames {
				if f > 26 && f < 82 {
					continue
				}
				_, height := domain.anim_lowest_sole(body, again, foot, f)
				floor = max(floor, abs(height))
				n := len(body.skeleton.bones)
				moved = max(moved, linalg.length(again.world[f * n + foot.bone].translation - take.world[f * n + foot.bone].translation))
			}
		}
		now := clear_of(body, again, rail * 100)
		fmt.printfln("vault to %.1f m: hands %.2f mm off, trunk clear by %.0f mm (%.0f before), feet %.2f mm off the floor and %.2f mm moved, body %.0f mm, new %d", rail, off * 10, now * 10, was * 10, floor * 10, moved * 10, r.body_moved, len(r.worse))
		testing.expectf(t, off < .5, "%v m: hands %v mm off the rail", rail, off * 10)
		testing.expectf(t, now > min(was, 1), "%v m: the trunk is %v mm clear of the rail, %v before", rail, now * 10, was * 10)
		testing.expectf(t, floor < .5 && moved < .5, "%v m: feet %v mm off the floor, %v mm moved", rail, floor * 10, moved * 10)
		for f in r.worse {
			testing.expectf(t, f.kind not_in bit_set[domain.Anim_Kind]{.Shake, .Jolt, .Slide}, "%v m: new %v of %s by %v mm at frame %v", rail, f.kind, f.part, f.value, f.frame)
		}
	}
	// A rail nobody reaches is said, with the limb and by how much.
	r := domain.anim_fit(body, take, {{what = "hands", kind = .Rail, height = 2.6}})
	testing.expect(t, len(r.short) > 0 && r.short[0].by > 50 && !domain.fit_good(r), "2.6 m is out of reach")
}

// Up a ladder with rungs every 30 cm, .6 m a second: each hand and foot goes
// two rungs at a time.
@(private = "file")
climb :: proc(t: f32) -> (p: Made_Pose) {
	p.hips = {0, 0, 150 + 60 * t}
	// How far a limb has come that lets go about the middle of each second and
	// a part.
	steps :: proc(t, at: f32) -> f32 {
		x := t - at + .175
		k := math.floor(x)
		return 60 * (k + eased((x - k) / .35))
	}
	lift :: proc(t, at: f32) -> f32 {
		x := t - at + .175
		s := clamp((x - math.floor(x)) / .35, 0, 1)
		return math.sin(math.PI * s) * math.sin(math.PI * s)
	}
	p.hands = {{34 - 8 * lift(t, .25), 20, 180 + steps(t, .25)}, {34 - 8 * lift(t, .75), -20, 210 + steps(t, .75)}}
	p.feet = {{24 - 10 * lift(t, .75), 12, 120 + steps(t, .75)}, {24 - 10 * lift(t, .25), -12, 90 + steps(t, .25)}}
	return
}

@(private = "file")
climb_in_place :: proc(t: f32) -> (p: Made_Pose) {
	p = climb(t)
	for at in ([?]^[3]f32{&p.hips, &p.hands[0], &p.hands[1], &p.feet[0], &p.feet[1]}) {
		at.z -= 60 * t
	}
	return
}

@(test)
fit_takes_a_climb_to_other_rungs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	body := made_figure()
	for in_place in ([?]bool{false, true}) {
		clip := made_clip(body, "climb", 3, 60, 1, in_place ? climb_in_place : climb)
		take := domain.anim_take(body, clip, in_place)
		take.loops = in_place
		r := domain.anim_fit(body, take, {{what = "hands", kind = .Rung, height = .25}, {what = "feet", kind = .Rung, height = .25}})
		if !testing.expectf(t, r.problem == "" && len(r.short) == 0, "in place %v: %s %v", in_place, r.problem, r.short) {
			continue
		}
		again := domain.anim_take(body, r.clip, in_place)
		moved := 0
		off, slid: f32
		for hold in r.holds {
			moved += int(hold.moved)
			testing.expectf(t, abs(hold.to / .25 - math.round(hold.to / .25)) < .001, "%s holds at %v m, no rung", hold.limb, hold.to)
			slid = max(slid, hold.slid - hold.slid_before)
			// Measured by itself: the lowest skin of the hand or foot, on a
			// ladder that goes as fast as said.
			ends := slice.concatenate([][]domain.Anim_Foot{body.feet, body.hands})
			for end, i in ends {
				if fmt.tprintf("%s-%s", i < len(body.feet) ? "foot" : "hand", end.slot) != hold.limb {
					continue
				}
				for f in hold.first + 2 ..= hold.last - 2 {
					low := max(f32)
					for k in end.soles {
						low = min(low, again.skin[f * len(body.outline) + k].z)
					}
					off = max(off, abs(low + r.ladder_now * 100 * f32(f) / 60 - hold.to * 100))
				}
			}
		}
		fmt.printfln("climb (in place %v): %d holds on rungs of .25 m, %.2f mm off, %.2f mm more slip, ladder %.3f to %.3f m/s, new %d", in_place, moved, off * 10, slid, r.ladder, r.ladder_now, len(r.worse))
		testing.expectf(t, moved >= 10, "%d holds found", moved)
		testing.expectf(t, off < .5 && slid < 2, "in place %v: %v mm off the rungs, %v mm more slip", in_place, off * 10, slid)
		if in_place {
			testing.expectf(t, abs(r.ladder - .6) < .01 && abs(r.ladder_now * 3 / .25 - math.round(r.ladder_now * 3 / .25)) < .05, "the ladder goes %v, now %v m/s", r.ladder, r.ladder_now)
		}
		for f in r.worse {
			testing.expectf(t, f.kind not_in bit_set[domain.Anim_Kind]{.Shake, .Jolt, .Slide, .Seam}, "in place %v: new %v of %s by %v mm at frame %v", in_place, f.kind, f.part, f.value, f.frame)
		}
	}
}

@(test)
fit_reads_contacts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c, error := domain.fit_contact_from("hands=rail@1.2")
	testing.expect(t, error == "" && c.kind == .Rail && c.height == 1.2 && c.from == nil)
	c, error = domain.fit_contact_from("feet=rung@30cm+15cm")
	testing.expect(t, error == "" && c.kind == .Rung && abs(c.height - .3) < 1e-6 && abs(c.first - .15) < 1e-6)
	c, error = domain.fit_contact_from("hand-left=ledge@1:40in")
	testing.expect(t, error == "" && c.from == 1 && abs(c.height - 1.016) < 1e-5)
	for bad in ([?]string{"hands", "hands=rail", "hands=wall@1", "hands=rail@high", "feet=rung@0", "=rail@1", "feet=floor@nan", "hands=rail@inf", "hands=rail@1:-infcm", "feet=rung@.3+nan", "hands=rail@1e39"}) {
		_, error = domain.fit_contact_from(bad)
		testing.expectf(t, error != "", "%s is no contact", bad)
	}
}
