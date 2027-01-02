package hold

import "core:math"
import "core:slice"

import "../weapon"

@(private)
Hands_At :: struct {
	// Each hand's wrist on the item and its fingers, adjusted.
	pose:   [Side]weapon.Hand_Pose,
	adjust: Adjust,
}

// Fits the item into the motion. fallback is the main hand when the motion
// does not tell (the hand it hangs from now).
fit :: proc(m: Motion, rig: ^weapon.Character_Rig, item: ^Item, document: Document, fallback := Side.Right, partner: ^Partner = nil, allocator := context.allocator) -> (r: Result, error: string) {
	m := m
	if m.frames < 1 || m.fps <= 0 || len(m.locals) != m.frames * len(m.skeleton.bones) {
		return r, "The motion has no frames."
	}
	if !rig.has_left {
		return r, "The character has no left hand."
	}
	if !item.has[.Main] {
		return r, "The item has no place for a hand yet."
	}
	body: Body
	if body, error = body_read(&m, rig); error != "" {
		return
	}
	r.main = document.main.? or_else (item.what != .None && !item.has[.Support] ? what_hand(item, &body, fallback) : main_hand(item, &body, fallback))
	if document.hands == {.Left} || document.hands == {.Right} {
		r.main = document.hands == {.Left} ? .Left : .Right
	}
	shared: Item
	other_body: Body
	item := item
	if partner != nil {
		if partner.motion.frames != m.frames || len(partner.place) != m.frames || !partner.rig.has_left {
			return r, "The two are not from the same time of the movie. Load both again."
		}
		if other_body, error = body_read(&partner.motion, partner.rig); error != "" {
			return
		}
		// Both at their end of it, whatever it is held by alone.
		shared = item^
		shared.hands[.Main] = end_hands(item, rig, far = false)
		shared.hands[.Support] = shared.hands[.Main]
		shared.has, shared.slide, shared.heavy, shared.has_trigger = {.Main = true, .Support = true}, {}, true, false
		item = &shared
	}
	switch {
	case len(document.blocks) > 0:
		r.blocks = slice.clone(document.blocks, allocator)
	case partner != nil:
		r.blocks = slice.clone([]Block{{to = f32(m.frames) / m.fps, kind = .Both, ease = EASE_DEFAULT, sure = 1}}, allocator)
	case:
		r.blocks = detect(item, &body, r.main, m.fps, allocator)
		r.blocks = what_when(item.what, r.blocks, f32(m.frames) / m.fps, allocator)
	}
	if !item.has[.Support] {
		for &b in r.blocks {
			if b.kind == .Both || b.kind == .Use && item.use == .Shoulder {
				b.kind = r.main == .Left ? .Left : .Right
			}
		}
	}
	if at, known := m.lies.?; known && len(document.blocks) == 0 {
		r.blocks = taken_when(item, &body, r.main, at, r.blocks, m.fps, allocator)
	}
	if document.hands != {.Left, .Right} {
		for &b in r.blocks {
			if b.kind == .Both || b.kind == .Left || b.kind == .Right || b.kind == .Use && (item.use == .Shoulder || item.use == .Chest) {
				b.kind = r.main == .Left ? .Left : .Right
			}
		}
	}
	weights := block_weights(r.blocks, m.frames, m.fps)
	carried := block_weights(r.blocks, m.frames, m.fps, of_item = true)
	hands := hands_at(item, &body, r.main, r.blocks, weights, document, m.fps)
	slide_hands(item, &body, &r, hands, weights)
	move_front(item, &body, r.main, hands, document.front)
	r.item = make([]XForm, m.frames, allocator)
	place_item(item, &body, &r, hands, carried, document, m.fps, m.lies, partner, &other_body)
	if partner == nil {
		front_in_reach(item, &body, &r, hands, weights)
	}
	r.motion = m
	r.motion.locals = slice.clone(m.locals, allocator)
	r.changed = make([]bool, len(m.skeleton.bones), allocator)
	goals := hand_goals(item, &body, &r, hands, weights, document)
	reach_item(item, &body, &r, hands, goals, weights, document)
	move_parts(&r, goals, document.parts, allocator)
	r.marks = check(&m, &body, &r, goals, document.actions, allocator)
	if partner != nil {
		r.partner = fit_partner(item, &other_body, &body, partner, &r, weights, document, allocator)
	}
	return r, ""
}

@(private)
hands_at :: proc(item: ^Item, body: ^Body, main: Side, blocks: []Block, weights: [][]f32, d: Document, fps: f32) -> []Hands_At {
	out := make([]Hands_At, len(body.frames), context.temp_allocator)
	for &h, i in out {
		h.adjust = d.adjust
		// How far the index finger is on the trigger.
		trigger: f32
		for b, k in blocks {
			adjust_add(&h.adjust, b.adjust, weights[k][i])
			set := b.adjust.trigger != .Auto ? b.adjust.trigger : d.adjust.trigger
			if set == .On || set == .Auto && b.kind == .Use {
				trigger += weights[k][i]
			}
		}
		t := (f32(i) + .5) / fps
		for moment in d.moments {
			if width := max(moment.width, 1 / fps); abs(t - moment.at) < width {
				share := 1 - smoother(abs(t - moment.at) / width)
				adjust_add(&h.adjust, moment.adjust, share)
				if moment.adjust.trigger != .Auto {
					trigger += ((moment.adjust.trigger == .On ? 1 : 0) - trigger) * share
				}
			}
		}
		for side in Side {
			pose := item.hands[spot_of(item, side, main)][side]
			if item.has_trigger && side == main {
				pose = weapon.hand_pose_lerp(item.along[side], pose, clamp(trigger, 0, 1))
			}
			h.pose[side] = hand_adjusted(pose, body.rig[side], h.adjust.hands[side])
		}
	}
	return out
}

// A hand on an item, moved, turned and closed as it is set.
hand_adjusted :: proc(pose: weapon.Hand_Pose, rig: ^weapon.Hand_Rig, a: Hand_Adjust) -> weapon.Hand_Pose {
	pose := pose
	// About the palm, so a turn does not carry the hand off its place.
	palm := weapon.transform_point(pose.wrist, rig.palm_center)
	turn := turn_of(a.turn)
	pose.wrist.pos = palm + a.move + weapon.rotate(turn, pose.wrist.pos - palm)
	pose.wrist.rot = weapon.q_normalize(weapon.q_mul(turn, pose.wrist.rot))
	for &finger, kind in pose.flex {
		for &joint in finger {
			joint *= 1 + a.close
			// Also a straight one bends.
			joint += a.fingers[kind] * .9
		}
	}
	return pose
}

@(private)
palm_on :: proc "contextless" (body: ^Body, h: ^Hands_At, side: Side) -> Vec3 {
	return weapon.transform_point(h.pose[side].wrist, body.rig[side].palm_center)
}

// The support hand keeps one place through a block, the one that suits the
// distance the hands have in it, and slides to the next while it changes.
@(private)
slide_hands :: proc(item: ^Item, body: ^Body, r: ^Result, hands: []Hands_At, weights: [][]f32) {
	if !item.has[.Support] || item.slide[0] == item.slide[1] {
		return
	}
	support := other(r.main)
	slides := make([]f32, len(r.blocks), context.temp_allocator)
	known := make([]bool, len(r.blocks), context.temp_allocator)
	for b, k in r.blocks {
		if b.kind != .Both && b.kind != .Use {
			continue
		}
		wanted := make([dynamic]f32, context.temp_allocator)
		for &f, i in body.frames {
			if weights[k][i] < .99 {
				continue
			}
			a, c := palm_on(body, &hands[i], r.main), palm_on(body, &hands[i], support)
			// What was moved by hand is not moved back.
			a -= hands[i].adjust.hands[r.main].move
			c -= hands[i].adjust.hands[support].move
			across := a - c
			across.x = 0
			d := weapon.distance(f.palm[.Left], f.palm[.Right])
			along := math.sqrt(max(d * d - weapon.length_sq(across), 0))
			append(&wanted, clamp(a.x + (c.x < a.x ? -along : along) - c.x, item.slide[0], item.slide[1]))
		}
		if len(wanted) > 0 {
			slice.sort(wanted[:])
			slides[k], known[k] = wanted[len(wanted) / 2], true
		}
	}
	for k in 0 ..< len(slides) {
		if known[k] {
			continue
		}
		// A hand on its way takes the place it goes to, or leaves from.
		for step in 1 ..< len(slides) {
			if k + step < len(slides) && known[k + step] {
				slides[k] = slides[k + step]
				break
			}
			if k - step >= 0 && known[k - step] {
				slides[k] = slides[k - step]
				break
			}
		}
	}
	for &h, i in hands {
		s: f32
		for k in 0 ..< len(slides) {
			s += slides[k] * weights[k][i]
		}
		h.pose[support].wrist.pos.x += s
	}
}

// A front hand whose arm is too short for its place holds the item further
// back, at one place all through a block.
@(private)
front_in_reach :: proc(item: ^Item, body: ^Body, r: ^Result, hands: []Hands_At, weights: [][]f32) {
	if !item.has[.Support] || item.heavy || item.slide[0] == item.slide[1] {
		return
	}
	support := other(r.main)
	backs := make([]f32, len(r.blocks), context.temp_allocator)
	any_short := false
	for b, k in r.blocks {
		if b.kind != .Both && b.kind != .Use {
			continue
		}
		for &f, i in body.frames {
			if weights[k][i] < .99 {
				continue
			}
			wrist := hands[i].pose[support].wrist.pos
			a, c := palm_on(body, &hands[i], r.main).x, palm_on(body, &hands[i], support).x
			reach := (weapon.distance(f.shoulder[support], f.elbow[support]) + weapon.distance(f.elbow[support], f.hand[support].pos)) * .97
			line := weapon.transform_point(r.item[i], wrist) - f.shoulder[support]
			if c <= a || weapon.length(line) <= reach {
				continue
			}
			// Along the item to where a ball of that size round the shoulder
			// begins, or to its nearest.
			along := weapon.dot(line, weapon.rotate(r.item[i].rot, weapon.UNIT_X))
			across := weapon.length_sq(line) - along * along
			back := max(along - math.sqrt(max(reach * reach - across, 0)), 0)
			backs[k] = max(backs[k], min(back, max(c - a - body.rig[support].palm_width * 1.3, 0)))
		}
		any_short |= backs[k] > .05
	}
	if !any_short {
		return
	}
	for &h, i in hands {
		for back, k in backs {
			h.pose[support].wrist.pos.x -= back * weights[k][i]
		}
	}
}

// By one distance all the time, so it holds as still as before; it stays on
// the item and off the other hand.
@(private)
move_front :: proc(item: ^Item, body: ^Body, main: Side, hands: []Hands_At, front: f32) {
	if !item.has[.Support] || item.heavy || front == 0 {
		return
	}
	support := other(main)
	width := body.rig[support].palm_width
	low, high := min(f32), max(f32)
	for &h in hands {
		a, c := palm_on(body, &h, main).x, palm_on(body, &h, support).x
		low = max(low, c > a ? a + width - c : item.low.x + width / 2 - c)
		high = min(high, c > a ? item.high.x - width / 2 - c : a - width - c)
	}
	by := clamp(front, min(low, 0), max(high, 0))
	for &h in hands {
		h.pose[support].wrist.pos.x += by
	}
}

@(private)
place_item :: proc(item: ^Item, body: ^Body, r: ^Result, hands: []Hands_At, weights: [][]f32, d: Document, fps: f32, lies: Maybe(XForm), partner: ^Partner, other_body: ^Body) {
	n := len(body.frames)
	sigma := make([]f32, n, context.temp_allocator)
	calm := .015 + .1 * clamp(d.calm, 0, 1) + .06 * clamp(d.weight, 0, 1)
	paths := make([][]XForm, len(r.blocks), context.temp_allocator)
	for b, k in r.blocks {
		path := make([]XForm, n, context.temp_allocator)
		paths[k] = path
		for &f, i in body.frames {
			if weights[k][i] <= 0 {
				continue
			}
			h := &hands[i]
			switch b.kind {
			case .Left, .Right:
				side: Side = b.kind == .Left ? .Left : .Right
				path[i] = weapon.compose(f.hand[side], weapon.inverse(h.pose[side].wrist))
				path[i] = level_at(item, &f, side, path[i], palm_on(body, h, side))
			case .Both, .Use:
				switch {
				case partner != nil:
					path[i] = between_two(item, body, other_body, partner.place[i], h, i)
				case b.kind == .Both:
					path[i] = between_hands(body, &f, h, r.main, .3)
				case:
					path[i] = in_use(item, body, &f, h, r.main)
				}
			case .Free:
			}
			w := weights[k][i]
			if b.kind == .Both || b.kind == .Use {
				sigma[i] += calm * w
			}
		}
	}
	if partner == nil {
		roll_upright(item, body, r, hands, weights, paths, d.upright)
	}
	for b, k in r.blocks {
		if partner == nil && (b.kind == .Both || b.kind == .Use) {
			settle(body, r.main, paths[k], weights[k])
		}
	}
	for b, k in r.blocks {
		if b.kind == .Free {
			fall(item, body, r.main, hands, lies, r.blocks, paths, k, fps)
		}
	}
	for i in 0 ..< n {
		total: f32
		for k in 0 ..< len(paths) {
			w := weights[k][i]
			if w <= 0 {
				continue
			}
			p := paths[k][i]
			total += w
			r.item[i] = total == w ? p : {weapon.lerp3(r.item[i].pos, p.pos, w / total), weapon.slerp(r.item[i].rot, p.rot, w / total)}
		}
	}
	smooth_path(r.item, sigma, fps)
	// How far each moment is from any at which it leaves the body or comes to it.
	free := make([]f32, n, context.temp_allocator)
	slice.fill(free, 1)
	for b, k in r.blocks {
		if !on_body(b) {
			continue
		}
		side := drawn_by(r.blocks, k, r.main)
		for near in ([?]int{k - 1, k + 1}) {
			if near < 0 || near >= len(r.blocks) || r.blocks[near].kind == .Free {
				continue
			}
			for i in 0 ..< n {
				if w := weights[near][i]; w > 0 && weights[k][i] > 0 {
					r.item[i] = drawn(&body.frames[i], &hands[i].pose[side], b.rest, side, paths[k][i], paths[near][i], w)
					free[i] = 0
				}
			}
		}
	}
	for i in 1 ..< n {
		free[i] = min(free[i], free[i - 1] + 1 / (.3 * fps))
	}
	for i := n - 2; i >= 0; i -= 1 {
		free[i] = min(free[i], free[i + 1] + 1 / (.3 * fps))
	}
	if partner == nil {
		keep_off_arm(item, body, r, hands, weights, fps)
		keep_clear(item, body, r, weights, free, fps)
		keep_in_reach(body, r, hands, weights, fps)
	}
	for &x, i in r.item {
		a := hands[i].adjust
		// Where it lies or is worn it is not held yet: only what is set for
		// that time counts.
		for b, k in r.blocks {
			if b.kind == .Free && (b.rest == .Back || on_body(b) || k == 0 && lies != nil) {
				a.move -= d.adjust.move * weights[k][i]
				a.turn -= d.adjust.turn * weights[k][i]
			}
		}
		x = weapon.compose(x, {a.move, turn_of(a.turn)})
	}
}

// In one hand, an item turns about where it points until its top is up. One
// that points up or down has no top; there it stays as the hand has it.
@(private)
roll_upright :: proc(item: ^Item, body: ^Body, r: ^Result, hands: []Hands_At, weights: [][]f32, paths: [][]XForm, wanted: Maybe(f32)) {
	points :: proc(x: XForm) -> f32 {
		ahead := weapon.rotate(x.rot, weapon.UNIT_X)
		return smoother((math.sqrt(max(1 - ahead.z * ahead.z, 0)) - .4) / .35)
	}
	side_of :: proc(b: Block, main: Side, use: Use_Kind, around: bool) -> (Side, bool) {
		if b.kind == .Left || b.kind == .Right {
			return b.kind == .Left ? .Left : .Right, true
		}
		return main, b.kind == .Use && use != .Shoulder && use != .Chest || b.kind == .Both && around
	}
	// Both hands around one grip hold it as one does.
	around := item.has[.Support] && !item.heavy && grips_apart(body, &hands[0]) < 3.5
	share, set := wanted.?
	if !set {
		if item.use != .Shoulder && item.use != .Eyes || !item.has_trigger {
			return
		}
		off, total: f32
		for b, k in r.blocks {
			if _, one := side_of(b, r.main, item.use, around); !one {
				continue
			}
			for x, i in paths[k] {
				w := weights[k][i] > .9 ? points(x) : 0
				off += w * (weapon.rotate(x.rot, weapon.UNIT_Z).z < .4 ? 1 : 0)
				total += w
			}
		}
		// Most of the time it points somewhere.
		share = total > .3 * f32(len(body.frames)) && off > .5 * total ? 1 : 0
	}
	r.upright = share
	if share <= 0 {
		return
	}
	for b, k in r.blocks {
		side, one := side_of(b, r.main, item.use, around)
		if !one {
			continue
		}
		for &x, i in paths[k] {
			if weights[k][i] <= 0 {
				continue
			}
			palm := palm_on(body, &hands[i], side)
			at := weapon.transform_point(x, palm)
			x.rot = stand(x.rot, weapon.rotate(x.rot, weapon.UNIT_X), weapon.UNIT_Z, share * points(x))
			x.pos = at - weapon.rotate(x.rot, palm)
		}
	}
}

// A hand still on its way says nothing about where the item points: until a
// hold is reached, and once it is left, the item stays in the main hand as it
// is there in it.
@(private)
settle :: proc(body: ^Body, main: Side, path: []XForm, weights: []f32) {
	first, last := -1, -1
	most: f32
	for w in weights {
		most = max(most, w)
	}
	if most <= 0 {
		return
	}
	for w, i in weights {
		if w >= most * .98 {
			first = first < 0 ? i : first
			last = i
		}
	}
	for edge in ([2]int{first, last}) {
		in_hand := weapon.compose(weapon.inverse(body.frames[edge].hand[main]), path[edge])
		if edge == first {
			for i in 0 ..< first {
				path[i] = weapon.compose(body.frames[i].hand[main], in_hand)
			}
		}
		if edge == last {
			for i in last + 1 ..< len(path) {
				path[i] = weapon.compose(body.frames[i].hand[main], in_hand)
			}
		}
	}
}

// Between the middle of a forearm and that of a stock beside it (inches), and
// how far up and down a stock goes from its middle.
@(private)
ARM_CLEAR :: f32(2.4)
@(private)
STOCK_HALF :: f32(1.4)

// Carried in one hand, a stock lies along the forearm: the item is turned
// about the palm until it is beside it. The turn comes and goes smoothly.
@(private)
keep_off_arm :: proc(item: ^Item, body: ^Body, r: ^Result, hands: []Hands_At, weights: [][]f32, fps: f32) {
	if item.use != .Shoulder {
		return
	}
	STEPS :: 12
	n := len(r.item)
	reach := int(math.ceil(.18 * fps))
	for side in Side {
		turns := make([]f32, n, context.temp_allocator)
		any_inside := false
		for b, k in r.blocks {
			if b.kind != (side == .Left ? .Left : .Right) {
				continue
			}
			for x, i in r.item {
				w := weights[k][i]
				if w <= 0 {
					continue
				}
				palm := palm_on(body, &hands[i], side)
				// The arm stays on the side of the item its palm is on.
				out: f32 = palm.y < 0 ? -1 : 1
				inv := weapon.inverse(x)
				elbow, wrist := weapon.transform_point(inv, body.frames[i].elbow[side]), weapon.transform_point(inv, body.frames[i].hand[side].pos)
				most: f32
				for step in 0 ..= STEPS {
					p := weapon.lerp3(wrist, elbow, f32(step) / STEPS)
					behind := p.x - palm.x
					if behind > -2 || p.x < item.low.x - 1 {
						continue
					}
					above := max(abs(p.z - item.use_at.z) - STOCK_HALF, 0)
					if above >= ARM_CLEAR {
						continue
					}
					clear := math.sqrt(ARM_CLEAR * ARM_CLEAR - above * above)
					if p.y * out < clear {
						turn := (p.y - out * clear) / behind
						if abs(turn) > abs(most) {
							most = turn
						}
					}
				}
				if most != 0 {
					turns[i] += clamp(most, -.45, .45) * w
					any_inside = true
				}
			}
		}
		if !any_inside {
			continue
		}
		most := make([]f32, n, context.temp_allocator)
		for i in 0 ..< n {
			for k in max(0, i - reach) ..= min(n - 1, i + reach) {
				if abs(turns[k]) > abs(most[i]) {
					most[i] = turns[k]
				}
			}
		}
		smooth_values(most, .09, fps)
		for &x, i in r.item {
			if most[i] == 0 {
				continue
			}
			palm := palm_on(body, &hands[i], side)
			rot := weapon.axis_angle(weapon.UNIT_Z, most[i])
			x = weapon.compose(x, {palm - weapon.rotate(rot, palm), rot})
		}
	}
}

// The head as a ball and the trunk as a rounded post (inches), of a human.
@(private)
HEAD_RADIUS :: f32(4.4)
@(private)
TRUNK_RADIUS :: f32(5)

// Brings an item in both hands as close as both arms are long.
@(private)
keep_in_reach :: proc(body: ^Body, r: ^Result, hands: []Hands_At, weights: [][]f32, fps: f32) {
	n := len(r.item)
	nearer := make([]Vec3, n, context.temp_allocator)
	any_short := false
	for x, i in r.item {
		w: f32
		for b, k in r.blocks {
			w += b.kind == .Both ? weights[k][i] : 0
		}
		if w <= 0 {
			continue
		}
		f := &body.frames[i]
		at := x
		for _ in 0 ..< 6 {
			for side in Side {
				// Not quite straight.
				reach := (weapon.distance(f.shoulder[side], f.elbow[side]) + weapon.distance(f.elbow[side], f.hand[side].pos)) * .96
				line := weapon.transform_point(at, hands[i].pose[side].wrist.pos) - f.shoulder[side]
				if long := weapon.length(line); long > reach {
					at.pos -= line * ((long - reach) / long)
				}
			}
		}
		nearer[i] = (at.pos - x.pos) * w
		any_short |= weapon.length(nearer[i]) > .01
	}
	if !any_short {
		return
	}
	smooth_values(nearer, .06, fps)
	for &x, i in r.item {
		x.pos += nearer[i]
	}
}

// Moves the item out of the head and the trunk, ahead of the body, except
// where it is used against them. What it moves comes and goes smoothly.
@(private)
keep_clear :: proc(item: ^Item, body: ^Body, r: ^Result, weights: [][]f32, free: []f32, fps: f32) {
	STEPS :: 24
	n := len(r.item)
	out := make([]Vec3, n, context.temp_allocator)
	thick := min(item.high.y - item.low.y, item.high.z - item.low.z) / 2
	any_inside := false
	for x, i in r.item {
		w: f32
		for b, k in r.blocks {
			if b.kind != .Free && b.kind != .Use {
				w += weights[k][i]
			}
		}
		// Drawn from the body it goes its own way round it.
		w *= smoother(free[i])
		if w <= 0 {
			continue
		}
		f := &body.frames[i]
		head := (f.eye[.Left] + f.eye[.Right]) / 2 - f.look * 3
		deepest: f32
		for step in 0 ..= STEPS {
			p := weapon.transform_point(x, {item.low.x + (item.high.x - item.low.x) * f32(step) / STEPS, (item.low.y + item.high.y) / 2, 0})
			deepest = max(deepest, way_out(p - head, f.forward, HEAD_RADIUS * f.wide + thick))
			// The trunk, from the hips to the shoulders.
			up := weapon.dot(p - f.hips, f.up)
			if top := weapon.dot(f.shoulder[.Left] + f.shoulder[.Right] - f.hips * 2, f.up) / 2; up > 0 && up < top {
				deepest = max(deepest, way_out(p - f.hips - f.up * up, f.forward, TRUNK_RADIUS * f.wide + thick))
			}
		}
		if deepest > 0 {
			out[i] = f.forward * deepest * w
			any_inside = true
		}
	}
	if !any_inside {
		return
	}
	// The most of what is needed around each moment, so that smoothing it
	// leaves nothing inside.
	reach := int(math.ceil(.18 * fps))
	most := make([]Vec3, n, context.temp_allocator)
	for i in 0 ..< n {
		for k in max(0, i - reach) ..= min(n - 1, i + reach) {
			if weapon.length_sq(out[k]) > weapon.length_sq(most[i]) {
				most[i] = out[k]
			}
		}
	}
	smooth_values(most, .09, fps)
	for &x, i in r.item {
		x.pos += most[i]
	}
}

// How far a point must go along dir to leave a ball around the origin.
@(private)
way_out :: proc "contextless" (p, dir: Vec3, radius: f32) -> f32 {
	along := weapon.dot(p, dir)
	across := weapon.length_sq(p) - along * along
	if across >= radius * radius {
		return 0
	}
	return max(math.sqrt(radius * radius - across) - along, 0) if along > -radius * .6 else 0
}

// Between the item's own two places for hands: moving a hand by hand does not
// make one grip two.
@(private = "file")
grips_apart :: proc(body: ^Body, h: ^Hands_At) -> f32 {
	return weapon.distance(palm_on(body, h, .Left) - h.adjust.hands[.Left].move, palm_on(body, h, .Right) - h.adjust.hands[.Right].move)
}

// Both hands steer: the line between the palms is the line between their
// spots. It rolls with the main hand, and is held upright by upright.
@(private)
between_hands :: proc(body: ^Body, f: ^Body_Frame, h: ^Hands_At, main: Side, upright: f32) -> XForm {
	a, b := palm_on(body, h, main), palm_on(body, h, other(main))
	x := weapon.compose(f.hand[main], weapon.inverse(h.pose[main].wrist))
	line := f.palm[other(main)] - f.palm[main]
	if weapon.length(line) < 2 {
		return x
	}
	// Two hands around one grip say nothing about where it points: there the
	// main hand has it, and the other comes to it.
	apart := smoother((grips_apart(body, h) - 3.5) / 4)
	x.rot = weapon.slerp(x.rot, weapon.q_normalize(weapon.q_mul(weapon.from_to(weapon.rotate(x.rot, b - a), line), x.rot)), apart)
	x.rot = stand(x.rot, weapon.lerp3(weapon.rotate(x.rot, weapon.UNIT_X), weapon.normalize(line), apart), f.up, upright)
	// What the hands are too far apart or too close is shared, most of it by
	// the support hand.
	x.pos = weapon.lerp3(f.palm[main] - weapon.rotate(x.rot, a), f.palm[other(main)] - weapon.rotate(x.rot, b), .25 * apart)
	return x
}

// Rolled about a line towards standing upright.
@(private)
stand :: proc "contextless" (rot: Quat, line, up: Vec3, share: f32) -> Quat {
	axis := weapon.safe_normalize(line, weapon.UNIT_X)
	is := weapon.rotate(rot, weapon.UNIT_Z)
	is -= axis * weapon.dot(is, axis)
	want := up - axis * weapon.dot(up, axis)
	if weapon.length(is) < .1 || weapon.length(want) < .1 {
		return rot
	}
	angle := math.atan2(weapon.dot(weapon.cross(is, want), axis), weapon.dot(is, want))
	return weapon.q_normalize(weapon.q_mul(weapon.axis_angle_raw(axis, angle * share), rot))
}

@(private)
in_use :: proc(item: ^Item, body: ^Body, f: ^Body_Frame, h: ^Hands_At, main: Side) -> XForm {
	place := use_place(f, item.use, main)
	x: XForm
	#partial switch item.use {
	case .Shoulder:
		// From the shoulder to the support hand is where it points; the
		// sights then come as close to the eye as the shoulder allows.
		b := palm_on(body, h, other(main))
		line := toward(f.palm[other(main)] - place, f.look)
		x.rot = weapon.from_axes(f.forward, weapon.cross(f.up, f.forward))
		x.rot = weapon.q_normalize(weapon.q_mul(weapon.from_to(weapon.rotate(x.rot, b - item.use_at), line), x.rot))
		x.rot = stand(x.rot, weapon.rotate(x.rot, weapon.UNIT_X), weapon.UNIT_Z, .9)
		x.pos = place - weapon.rotate(x.rot, item.use_at)
		off := sight_off(item, f, x, main)
		if l := weapon.length(off); l > 1e-3 {
			x.pos += off * min(1, 2.5 / l)
		}
	case .Chest:
		x = between_hands(body, f, h, main, .8)
		x.pos = weapon.lerp3(x.pos, place - weapon.rotate(x.rot, item.use_at), .5)
	case:
		// The hand carries it there; it only comes the last inches.
		x = weapon.compose(f.hand[main], weapon.inverse(h.pose[main].wrist))
		if item.what != .None {
			// Its right way round, give or take what the hand does.
			axes := weapon.from_axes(f.look, weapon.cross(f.up, f.look))
			if WHATS[item.what].watched || item.what == .Aim {
				ahead := weapon.safe_normalize(f.look - f.up * weapon.dot(f.look, f.up), f.forward)
				axes = weapon.from_axes(ahead, weapon.cross(f.up, ahead))
				place = (f.eye[.Left] + f.eye[.Right]) / 2 + ahead * 10
			}
			place += weapon.rotate(axes, item.use_off)
			want := weapon.q_normalize(weapon.q_mul(axes, item.use_turn[main]))
			if off := weapon.deg(weapon.q_angle_between(want, x.rot)); off > WHAT_FREE {
				x.rot = weapon.slerp(want, x.rot, smoother(clamp(2 - off / WHAT_FREE, 0, 1)) * WHAT_FREE / off)
			}
		}
		x.pos += place - weapon.transform_point(x, item.use_at)
		if item.what != .None && item.use == .Eyes {
			// As far ahead as the arm is long, and not quite straight.
			line := weapon.transform_point(x, h.pose[main].wrist.pos) - f.shoulder[main]
			reach := (weapon.distance(f.shoulder[main], f.elbow[main]) + weapon.distance(f.elbow[main], f.hand[main].pos)) * .9
			if long := weapon.length(line); long > reach {
				x.pos -= line * ((long - reach) / long)
			}
		}
	}
	return x
}

// Aimed, it points where the head looks: hands that hang down turn it no
// further from there than a stance does.
@(private = "file")
toward :: proc(line, look: Vec3) -> Vec3 {
	AIM :: f32(35)
	angle := weapon.deg(weapon.v_angle_between(line, look))
	if angle <= AIM || weapon.length(line) < .1 {
		return line
	}
	return weapon.rotate(weapon.slerp(weapon.QUAT_IDENTITY, weapon.from_to(look, line), AIM / angle), look)
}

// From the line of sight to the eye, across the line.
@(private)
sight_off :: proc "contextless" (item: ^Item, f: ^Body_Frame, x: XForm, main: Side) -> Vec3 {
	along := weapon.rotate(x.rot, weapon.UNIT_X)
	off := f.eye[main] - weapon.transform_point(x, item.sight)
	return off - along * weapon.dot(off, along)
}
