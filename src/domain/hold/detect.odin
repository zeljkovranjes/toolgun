package hold

import "core:math"

import "../weapon"

// Hands that close, inches beyond what the item allows, still hold it: whoever
// mimed holding something was not exact.
@(private)
HOLD_SLACK :: f32(7)
// Relative to each other, two hands on one item hardly move, inches a second.
@(private)
HOLD_SPEED :: f32(40)
@(private)
SHORTEST_BLOCK :: f32(.4)
@(private)
SHORTEST_USE :: f32(.7)
EASE_DEFAULT :: f32(.5)

// Whether the item can be used with both hands on it.
@(private)
span_of :: proc(item: ^Item, body: ^Body, main: Side) -> (low, high: f32) {
	a := weapon.transform_point(item.hands[.Main][main].wrist, body.rig[main].palm_center)
	b := weapon.transform_point(item.hands[.Support][other(main)].wrist, body.rig[other(main)].palm_center)
	low, high = max(f32), 0
	for s in item.slide {
		d := weapon.distance(a, b + weapon.UNIT_X * s)
		low, high = min(low, d), max(high, d)
	}
	return
}

// The main hand is the one closer to the body when both are at an item that
// points away from it: the other reaches out along it. On a sword or a bat it
// is the other way round: the second hand is at the end.
@(private)
main_hand :: proc(item: ^Item, body: ^Body, fallback: Side) -> Side {
	if !item.has[.Support] {
		return fallback
	}
	main := weapon.transform_point(item.hands[.Main][.Right].wrist, body.rig[.Right].palm_center)
	support := weapon.transform_point(item.hands[.Support][.Left].wrist, body.rig[.Left].palm_center)
	way: f32 = support.x < main.x - .5 ? -1 : 1
	score: f32
	for &f in body.frames {
		d := f.palm[.Left] - f.palm[.Right]
		l := weapon.length(d)
		if l > 4 && l < 26 {
			score += weapon.dot(d / l, f.forward)
		}
	}
	mean := way * score / f32(max(len(body.frames), 1))
	return abs(mean) < .03 ? fallback : mean > 0 ? .Right : .Left
}

@(private)
detect :: proc(item: ^Item, body: ^Body, main: Side, fps: f32, allocator := context.allocator) -> []Block {
	n := len(body.frames)
	kinds := make([]Block_Kind, n, context.temp_allocator)
	sure := make([]f32, n, context.temp_allocator)
	alone := item.heavy ? Block_Kind.Both : main == .Left ? Block_Kind.Left : Block_Kind.Right
	for &k, i in kinds {
		k, sure[i] = alone, 1
	}
	if item.has[.Support] && !item.heavy {
		low, high := span_of(item, body, main)
		apart := make([]Vec3, n, context.temp_allocator)
		for &f, i in body.frames {
			apart[i] = f.palm[other(main)] - f.palm[main]
		}
		smooth_values(apart, .06, fps)
		together := make([]f32, n, context.temp_allocator)
		for d, i in apart {
			a, b := apart[max(i - 1, 0)], apart[min(i + 1, n - 1)]
			speed := weapon.length(b - a) * fps / f32(max(min(i + 1, n - 1) - max(i - 1, 0), 1))
			l := weapon.length(d)
			off := max(low - l, l - high, 0) / HOLD_SLACK
			together[i] = clamp(1.5 - off, 0, 1) * clamp(1.6 - speed / HOLD_SPEED, 0, 1)
		}
		smooth_values(together, .12, fps)
		// In at one level, out at a lower one, so it does not flicker.
		on := false
		for t, i in together {
			on = on ? t > .3 : t > .6
			if on {
				kinds[i] = .Both
				sure[i] = clamp(t * 1.4, 0, 1)
			}
		}
	}
	if item.use != .None {
		near := make([]f32, n, context.temp_allocator)
		for &f, i in body.frames {
			near[i] = used_share(item, &f, main, kinds[i] == .Both)
		}
		smooth_values(near, .1, fps)
		on := false
		for t, i in near {
			on = on ? t > .35 : t > .6
			if on {
				kinds[i] = .Use
				sure[i] = clamp(t * 1.3, 0, 1)
			}
		}
	}
	// Passing by is not using it.
	for i := 0; i < n; {
		j := i
		for j < n && kinds[j] == kinds[i] {
			j += 1
		}
		if kinds[i] == .Use && f32(j - i) < SHORTEST_USE * fps {
			for k in i ..< j {
				kinds[k] = item.has[.Support] ? .Both : alone
			}
		}
		i = j
	}
	merge_short(kinds, int(SHORTEST_BLOCK * fps))
	blocks := make([dynamic]Block, allocator)
	for i := 0; i < n; {
		j := i
		total: f32
		for j < n && kinds[j] == kinds[i] {
			total += sure[j]
			j += 1
		}
		append(&blocks, Block{from = f32(i) / fps, to = f32(j) / fps, kind = kinds[i], ease = EASE_DEFAULT, sure = total / f32(j - i)})
		i = j
	}
	return blocks[:]
}

// An item that lies there is taken when the hand comes to it first, if it does.
@(private)
taken_when :: proc(item: ^Item, body: ^Body, main: Side, lies: XForm, blocks: []Block, fps: f32, allocator := context.allocator) -> []Block {
	NEAR :: 7
	place := weapon.transform_point(weapon.compose(lies, item.hands[.Main][main].wrist), body.rig[main].palm_center)
	taken, closest := -1, f32(NEAR)
	for f, i in body.frames {
		if d := weapon.distance(f.palm[main], place); d < closest {
			taken, closest = i, d
		} else if taken >= 0 && d > closest + 2 {
			// It leaves again: this was the time.
			break
		}
	}
	at := f32(taken) / fps
	if at < SHORTEST_BLOCK {
		return blocks
	}
	out := make([dynamic]Block, allocator)
	append(&out, Block{to = at, kind = .Free, ease = EASE_DEFAULT, sure = 1})
	for b in blocks {
		if b.to > at + SHORTEST_BLOCK {
			b := b
			b.from = max(b.from, at)
			append(&out, b)
		}
	}
	if len(out) == 1 {
		out[0].to = blocks[len(blocks) - 1].to
	}
	return out[:]
}

// How much a frame looks like the item is being used, 0 to 1.
@(private)
used_share :: proc(item: ^Item, f: ^Body_Frame, main: Side, both: bool) -> f32 {
	place := use_place(f, item.use, main)
	#partial switch item.use {
	case .Shoulder:
		if !both {
			return 0
		}
		// Raised to the shoulder, out in front, and looked along.
		d := f.palm[other(main)] - place
		l := weapon.length(d)
		if l < 6 {
			return 0
		}
		d /= l
		raised := clamp((f.palm[main].z - place.z + 11) / 4, 0, 1)
		level := clamp((.65 - abs(d.z)) / .2, 0, 1)
		looked := clamp((weapon.dot(d, f.look) - .3) / .3, 0, 1)
		return raised * level * looked
	case .Chest:
		return both ? clamp((14 - weapon.distance((f.palm[.Left] + f.palm[.Right]) / 2, place)) / 6, 0, 1) : 0
	case:
		reach := weapon.distance(item.use_at, weapon.transform_point(item.hands[.Main][main].wrist, {}))
		return clamp((reach + 6 - weapon.distance(f.palm[main], place)) / 3, 0, 1)
	}
}

// Runs too short to be meant take their longer neighbour's kind.
@(private)
merge_short :: proc(kinds: []Block_Kind, shortest: int) {
	n := len(kinds)
	for {
		best, best_from, best_to := max(int), 0, 0
		runs := 0
		for i := 0; i < n; {
			j := i
			for j < n && kinds[j] == kinds[i] {
				j += 1
			}
			runs += 1
			if j - i < best {
				best, best_from, best_to = j - i, i, j
			}
			i = j
		}
		if runs < 2 || best >= shortest {
			return
		}
		before, after := 0, 0
		if best_from > 0 {
			for k := best_from - 1; k >= 0 && kinds[k] == kinds[best_from - 1]; k -= 1 {
				before += 1
			}
		}
		if best_to < n {
			for k := best_to; k < n && kinds[k] == kinds[best_to]; k += 1 {
				after += 1
			}
		}
		into := before >= after ? kinds[max(best_from - 1, 0)] : kinds[min(best_to, n - 1)]
		for k in best_from ..< best_to {
			kinds[k] = into
		}
	}
}

// The weight of each block in every frame. A hand that joins arrives by the
// block's start; one that lets go leaves after it. For the item itself, a hand
// that takes it from its place is there first, and puts it down before it goes.
@(private)
block_weights :: proc(blocks: []Block, frames: int, fps: f32, of_item := false, allocator := context.temp_allocator) -> [][]f32 {
	w := make([][]f32, len(blocks), allocator)
	for &row in w {
		row = make([]f32, frames, allocator)
	}
	for i in 0 ..< frames {
		t := (f32(i) + .5) / fps
		at := len(blocks) - 1
		for b, k in blocks {
			if t < b.to {
				at = k
				break
			}
		}
		w[at][i] = 1
		for k in 1 ..< len(blocks) {
			from, to := ease_window(blocks[k - 1], blocks[k], of_item)
			if t > from && t < to {
				u := smoother((t - from) / (to - from))
				for &row in w {
					row[i] = 0
				}
				w[k - 1][i], w[k][i] = 1 - u, u
				break
			}
		}
	}
	return w
}

@(private)
on_body :: proc "contextless" (b: Block) -> bool {
	return b.kind == .Free && (b.rest == .Hip || b.rest == .Shoulders)
}

@(private)
ease_window :: proc(a, b: Block, of_item: bool) -> (from, to: f32) {
	// Never past the middle of either block.
	ease := max(b.ease, 1e-3)
	if a.kind != b.kind && (on_body(a) || on_body(b)) {
		// All the way over a shoulder takes its time.
		ease = max(ease, a.rest == .Shoulders && on_body(a) || b.rest == .Shoulders && on_body(b) ? .7 : .5)
	}
	before := min(ease, (b.from - a.from) / 2)
	after := min(ease, (b.to - b.from) / 2)
	hands :: proc(k: Block_Kind) -> int {
		return k == .Free ? 0 : k == .Left || k == .Right ? 1 : 2
	}
	switch {
	case of_item && a.kind == .Free && b.kind != .Free:
		return b.from, b.from + after
	case of_item && b.kind == .Free && a.kind != .Free && (b.rest == .Back || on_body(b)):
		return b.from - before, b.from
	case hands(b.kind) > hands(a.kind):
		return b.from - before, b.from
	case hands(b.kind) < hands(a.kind):
		return b.from, b.from + after
	}
	return b.from - before / 2, b.from + after / 2
}

@(private)
frame_at :: proc(seconds, fps: f32, frames: int) -> int {
	return clamp(int(math.floor(seconds * fps)), 0, frames - 1)
}
