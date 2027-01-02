package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:testing"

import "../src/domain"

// Two figures that face each other and shake hands for two seconds: A's right
// hand in B's left, at the height of their hips.
@(private = "file")
shakes :: proc(t: f32, side: int) -> (p: Made_Pose) {
	sway := 2 * math.sin(t * math.PI)
	p.hips = {sway, 0, 92}
	p.feet = {{0, 9, 0}, {0, -9, 0}}
	p.hands = {{6, 30, 80}, {6, -30, 80}}
	p.hands[side] = {30, side == 0 ? 12 : -12, 105 + 5 * math.sin(t * 2 * math.PI)}
	return
}

@(private = "file")
shakes_right :: proc(t: f32) -> Made_Pose {return shakes(t, 1)}
@(private = "file")
shakes_left :: proc(t: f32) -> Made_Pose {return shakes(t, 0)}

@(private = "file")
pair_of :: proc(t: ^testing.T, scale, apart: f32, a, b: proc(t: f32) -> Made_Pose, said: []domain.Pair_Said, seconds := [2]f32{2, 2}, loops := false) -> (pair: domain.Pair, ok: bool) {
	bodies := [domain.Duo_Side]domain.Anim_Body{.A = made_figure(), .B = made_figure(scale)}
	takes := [domain.Duo_Side]domain.Anim_Take {
		.A = domain.anim_take(bodies[.A], made_clip(bodies[.A], "a", seconds[0], 60, 1, a), loops),
		.B = domain.anim_take(bodies[.B], made_clip(bodies[.B], "b", seconds[1], 60, scale, b), false),
	}
	error: string
	pair, error = domain.pair_make(bodies, takes, {apart / 100, 0, 0, 180}, said)
	return pair, testing.expectf(t, error == "", "%s", error)
}

@(private = "file")
no_new_faults :: proc(t: ^testing.T, r: domain.Pair_Mended) {
	for found, side in r.worse {
		for f in found {
			testing.expectf(t, f.severity != .Fault, "%v: new %v of %s by %v mm at frame %v", side, f.kind, f.part, f.value, f.frame)
		}
	}
}

// Hands that met between two of a size meet between two of different sizes.
@(test)
duo_mends_held_hands_of_other_sizes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for scale in ([?]f32{1, .8, 1.25}) {
		pair, ok := pair_of(t, scale, 30 + 30 * scale + 1, shakes_right, shakes_left, {{side = .A, what = "hand-right", on = "hand-left"}})
		if !ok {
			continue
		}
		pair.limits.off = .01
		r := domain.pair_mend(pair)
		for f in r.after {
			testing.expectf(t, false, "%v: %v of %v %s and %s by %v mm (most %v) is left", scale, f.kind, f.side, f.part, f.other, f.value, f.limit)
		}
		worst: f32
		for f in r.before {
			worst = max(worst, f.kind == .Off ? f.value : 0)
		}
		// Measured by itself: the hands' middles are no further apart than the
		// two hands are long.
		far: f32
		for f in 0 ..< pair.frames {
			at: [domain.Duo_Side][3]f32
			for side in domain.Duo_Side {
				body := pair.sides[side].body
				take := domain.anim_take(body, r.clips[side], false)
				hand := body.hands[body.hands[0].slot == (side == .A ? "right" : "left") ? 0 : 1]
				for k in hand.soles {
					at[side] += take.skin[f * len(body.outline) + k] / f32(len(hand.soles))
				}
				if f % 30 != 0 {
					break
				}
			}
			if f % 30 == 0 {
				b := at[.B]
				b = {30 + 30 * scale + 1 - b.x, -b.y, b.z}
				far = max(far, linalg.length(at[.A] - b))
			}
		}
		fmt.printfln("held hands at %v: %.0f mm off before, %d left after, hands' middles %.0f mm apart, bodies moved %.0f and %.0f mm, feet %.2f and %.2f mm", scale, worst, len(r.after), far * 10, r.moved[.A], r.moved[.B], r.feet[.A], r.feet[.B])
		testing.expectf(t, far < 12 * max(scale, 1), "%v: the hands are %v mm apart", scale, far * 10)
		testing.expectf(t, r.feet[.A] < 1 && r.feet[.B] < 1, "%v: feet moved %v", scale, r.feet)
		no_new_faults(t, r)
	}
}

// Leaning into each other, head to head, and back.
@(private = "file")
leans :: proc(t: f32) -> (p: Made_Pose) {
	p = stands(t)
	p.lean = 15 * (1 - math.cos(t * math.PI))
	return
}

@(private = "file")
stands :: proc(t: f32) -> (p: Made_Pose) {
	p.hips = {2 * math.sin(t * math.PI), 0, 92}
	p.feet = {{0, 9, 0}, {0, -9, 0}}
	p.hands = {{4, 32, 78}, {4, -32, 78}}
	return
}

// A swing of the arm right through whoever stands in front.
@(private = "file")
swings :: proc(t: f32) -> (p: Made_Pose) {
	p = stands(t)
	s := clamp((t - .5) / 1, 0, 1)
	s = s * s * (3 - 2 * s)
	p.hands[1] = linalg.lerp([3]f32{4, -32, 78}, [3]f32{44, 0, 120}, math.sin(math.PI * s))
	return
}

// Bodies and arms that are in each other are found, with who and where, and
// come out with the feet where they stood.
@(test)
duo_parts_bodies_in_each_other :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct {
		name:  string,
		apart: f32,
		a:     proc(t: f32) -> Made_Pose,
		part:  string,
	}
	for c in ([?]Case{{"trunks", 45, leans, "trunk"}, {"an arm", 42, swings, "right arm"}}) {
		pair, ok := pair_of(t, 1, c.apart, c.a, c.part == "trunk" ? leans : stands, nil)
		if !ok {
			continue
		}
		r := domain.pair_mend(pair)
		found := false
		before, after: f32
		for f in r.before {
			found ||= f.kind == .Inside && (f.part == c.part || f.other == c.part)
			before = max(before, f.kind == .Inside ? f.value : 0)
		}
		for f in r.after {
			after = max(after, f.kind == .Inside ? f.value : 0)
			testing.expectf(t, false, "%s: %v of %v %s and %s by %v mm (most %v) is left", c.name, f.kind, f.side, f.part, f.other, f.value, f.limit)
		}
		fmt.printfln("%s in the other: %.0f mm before, %.0f over the limit after, %d touches, bodies moved %.0f and %.0f mm, feet %.2f and %.2f mm", c.name, before, after, len(pair.touches), r.moved[.A], r.moved[.B], r.feet[.A], r.feet[.B])
		testing.expectf(t, found, "%s: %s in the other is not found: %v", c.name, c.part, r.before)
		testing.expectf(t, r.feet[.A] < 1 && r.feet[.B] < 1, "%s: feet moved %v", c.name, r.feet)
		no_new_faults(t, r)
	}
	// Two who stand apart have nothing wrong.
	pair, ok := pair_of(t, 1, 100, stands, stands, nil)
	testing.expect(t, ok && len(domain.pair_check(pair, {.A = pair.sides[.A].take.clip, .B = pair.sides[.B].take.clip})) == 0, "two apart are fine")
}

// Of a long and a short clip the long one is mended as far as both go, and then
// goes back to how it was drawn, without a jump, to its own last frame.
@(test)
duo_keeps_the_end_of_the_longer_clip :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for loops in ([2]bool{false, true}) {
		pair, ok := pair_of(t, .8, 55, shakes_right, shakes_left, {{side = .A, what = "hand-right", on = "hand-left"}}, {4, 1}, loops)
		if !ok {
			continue
		}
		testing.expect_value(t, pair.frames, 61)
		pair.limits.off = .01
		r := domain.pair_mend(pair)
		testing.expect(t, r.changed && len(r.before) > 0 && len(r.after) == 0)
		testing.expect_value(t, r.clips[.A].frames, 241)
		testing.expect_value(t, r.clips[.B].frames, 61)
		no_new_faults(t, r)
		drawn := pair.sides[.A].take
		made := domain.anim_take(pair.sides[.A].body, r.clips[.A], loops)
		n := len(pair.sides[.A].body.skeleton.bones)
		moved, left: f32
		for f in 0 ..< 241 {
			for b in 0 ..< n {
				far := linalg.length(made.world[f * n + b].translation - drawn.world[f * n + b].translation)
				if f < 61 {
					moved = max(moved, far)
				} else if f > 120 && f < 200 {
					left = max(left, far)
				}
			}
		}
		testing.expectf(t, moved > .3 && left < .05, "loops %v: it moves by %.2f cm while both go and by %.2f cm long after", loops, moved, left)
	}
}
