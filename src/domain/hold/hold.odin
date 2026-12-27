// A character holds an item in a motion that knows nothing of the item. Blocks
// say what leads it: a hand, both hands, the place it is used at, or nothing.
// The item gets one path through them, the arms are brought to it, and
// what the motion itself does stays as it is wherever nothing has to change.
//
// Space is the character's own: inches, Z up, +X forward at rest.
package hold

import "../weapon"

Vec3 :: weapon.Vec3
Quat :: weapon.Quat
XForm :: weapon.XForm
Side :: weapon.Side

Block_Kind :: enum u8 {
	// Nothing holds it: it falls and lies.
	Free,
	Left,
	Right,
	Both,
	// Where it is used: a rifle at the shoulder, a cup at the mouth.
	Use,
}
BLOCK_KIND_IDS := [Block_Kind]string{.Free = "free", .Left = "left", .Right = "right", .Both = "both", .Use = "use"}

// Seconds. ease is how long the change into the block takes.
Block :: struct {
	from, to: f32,
	kind:     Block_Kind,
	ease:     f32,
	// How sure the detection is, 0 to 1; 1 for one set by hand.
	sure:     f32,
	adjust:   Adjust,
}

// Moves in the item's own space (inches), turns as degrees about its axes.
Hand_Adjust :: struct {
	move, turn: Vec3,
	// Above 0 closes the fingers further, below opens them.
	close:      f32,
}

Adjust :: struct {
	move, turn: Vec3,
	hands:      [Side]Hand_Adjust,
	// Degrees the elbow is turned outwards.
	elbows:     [Side]f32,
}

// An adjustment around one moment, faded in and out over width seconds.
Moment :: struct {
	at, width: f32,
	adjust:    Adjust,
}

Document :: struct {
	// The hand at the item's main grip; nil finds it.
	main:    Maybe(Side),
	// Empty finds them.
	blocks:  []Block,
	adjust:  Adjust,
	moments: []Moment,
	// 0 stays closest to the motion, 1 is calmest.
	calm:    f32,
	// How heavy the item is, 0 to 1.
	weight:  f32,
	// How far the head comes to the item where it is used, 0 to 1.
	head:    f32,
	// The hand further out on the item, moved along it from its place, inches.
	front:   f32,
}
DOCUMENT_DEFAULT :: Document{calm = .4, weight = .3, head = .7}

Spot :: enum u8 {
	Main,
	Support,
}

Use_Kind :: enum u8 {
	None,
	Shoulder,
	Eyes,
	Mouth,
	Ear,
	Chest,
}
USE_IDS := [Use_Kind]string{.None = "none", .Shoulder = "shoulder", .Eyes = "eyes", .Mouth = "mouth", .Ear = "ear", .Chest = "chest"}

// How an item is held, in its own space (+X where it points, +Z its top).
Item :: struct {
	hands:   [Spot][Side]weapon.Hand_Pose,
	has:     [Spot]bool,
	// How far the support hand may slide along X from its spot.
	slide:   [2]f32,
	use:     Use_Kind,
	// Too big for one hand.
	heavy:   bool,
	// What of it goes to the body (a stock's end, a cup's rim), and the line
	// one looks along.
	use_at:  Vec3,
	sight:   Vec3,
	// Its box, for a fall.
	low, high: Vec3,
}

Motion :: struct {
	fps:      f32,
	frames:   int,
	skeleton: ^weapon.Skeleton,
	// Local to the parent, bones of frame 0 first.
	locals:   []XForm,
}

Mark_Kind :: enum u8 {
	// The arm is too short for where the item is.
	Reach,
	// It moves more abruptly than the motion did.
	Jerk,
	Wrist,
	// The detection was not sure of a block.
	Unsure,
}
MARK_IDS := [Mark_Kind]string{.Reach = "reach", .Jerk = "jerk", .Wrist = "wrist", .Unsure = "unsure"}

Mark :: struct {
	from, to: f32,
	kind:     Mark_Kind,
	side:     Side,
	value:    f32,
}

Result :: struct {
	motion:  Motion,
	// The item in each frame.
	item:    []XForm,
	main:    Side,
	blocks:  []Block,
	marks:   []Mark,
	// The bones that were changed.
	changed: []bool,
	// Palm to its spot while it holds, inches.
	worst_gap, mean_gap: f32,
}

@(private)
other :: proc "contextless" (s: Side) -> Side {
	return s == .Left ? .Right : .Left
}

@(private)
smoother :: proc "contextless" (x: f32) -> f32 {
	t := clamp(x, 0, 1)
	return t * t * t * (t * (t * 6 - 15) + 10)
}

@(private)
turn_of :: proc "contextless" (degrees: Vec3) -> Quat {
	l := weapon.length(degrees)
	return l < 1e-5 ? weapon.QUAT_IDENTITY : weapon.axis_angle(degrees / l, weapon.rad(l))
}

@(private)
adjust_add :: proc "contextless" (to: ^Adjust, a: Adjust, w: f32) {
	if w <= 0 {
		return
	}
	to.move += a.move * w
	to.turn += a.turn * w
	for side in Side {
		to.hands[side].move += a.hands[side].move * w
		to.hands[side].turn += a.hands[side].turn * w
		to.hands[side].close += a.hands[side].close * w
		to.elbows[side] += a.elbows[side] * w
	}
}

// Which hand holds in a block, and where on the item. A hand that is not the
// main one keeps the support's spot when the item has one.
@(private)
holds :: proc "contextless" (kind: Block_Kind, side, main: Side) -> bool {
	switch kind {
	case .Free:
		return false
	case .Left:
		return side == .Left
	case .Right:
		return side == .Right
	case .Both, .Use:
		return true
	}
	return false
}

@(private)
spot_of :: proc "contextless" (item: ^Item, side, main: Side) -> Spot {
	return side == main || !item.has[.Support] ? .Main : .Support
}
