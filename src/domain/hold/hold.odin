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
	// Where it is while nothing holds it.
	rest:     Rest,
}

Rest :: enum u8 {
	// It drops to the floor. Before anyone takes it, it lies there, or where
	// it is in the scene.
	Fall,
	// In the air, where it was let go.
	Stay,
	// Put back to where it was taken from.
	Back,
	// Carried on the body, by the hip or across the back.
	Hip,
	Shoulders,
}
REST_IDS := [Rest]string{.Fall = "fall", .Stay = "stay", .Back = "back", .Hip = "hip", .Shoulders = "shoulders"}

// Where a hand goes for a moment, before it comes back to what it did.
Place :: enum u8 {
	// A spot on the item.
	Item,
	Hip,
	Chest,
	Back,
}
PLACE_IDS := [Place]string{.Item = "item", .Hip = "hip", .Chest = "chest", .Back = "back"}

// The hand is there at at for stay seconds; ease is how long the way takes.
Action :: struct {
	at, stay, ease: f32,
	side:           Side,
	place:          Place,
	// On the item's surface, and the way out of it there; without one it is
	// taken from the side.
	spot, out:      Vec3,
	turn:           Vec3,
	close:          f32,
	// Moves with one number above 0 were made together, such as a reload.
	group:          int,
}

// A part of the item away from its place from at for stay seconds: by move and
// turn, or with the hand that takes it.
Part_Move :: struct {
	part:           string,
	at, stay, ease: f32,
	move, turn:     Vec3,
	hand:           Maybe(Side),
	group:          int,
}

// Moves in the item's own space (inches), turns as degrees about its axes.
Hand_Adjust :: struct {
	move, turn: Vec3,
	// Above 0 closes the fingers further, below opens them.
	close:      f32,
	// The same for each by itself.
	fingers:    [weapon.Finger_Kind]f32,
}

// The index finger of the hand at the trigger.
Trigger :: enum u8 {
	// Set elsewhere, or on it only while it is used.
	Auto,
	On,
	Along,
}
TRIGGER_IDS := [Trigger]string{.Auto = "auto", .On = "on", .Along = "along"}

Adjust :: struct {
	move, turn: Vec3,
	hands:      [Side]Hand_Adjust,
	// Degrees the elbow is turned outwards.
	elbows:     [Side]f32,
	trigger:    Trigger,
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
	// How far an item in one hand is rolled so that its top is up, 0 to 1. nil
	// does it for a weapon that points somewhere and is far from upright, as
	// in a motion that was recorded without one.
	upright: Maybe(f32),
	// The hands it may have; another item has the other.
	hands:   bit_set[Side],
	// By their time.
	actions: []Action,
	parts:   []Part_Move,
}
DOCUMENT_DEFAULT :: Document{calm = .4, weight = .3, head = .7, hands = {.Left, .Right}}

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
	// The hand at the main grip with its index finger beside the trigger
	// instead of on it, for an item with one.
	along:   [Side]weapon.Hand_Pose,
	has_trigger: bool,
	has:     [Spot]bool,
	// How far the support hand may slide along X from its spot.
	slide:   [2]f32,
	use:     Use_Kind,
	// Too big for one hand.
	heavy:   bool,
	// What is done with it, when it was set up for that; then the way round it
	// is where it is used, from its own space to the head's (X where it looks,
	// Y its left, Z up), by the hand that has it, and how far from that place.
	what:     What,
	use_turn: [Side]Quat,
	use_off:  Vec3,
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
	// Where the item is in the scene when nobody has it yet.
	lies:     Maybe(XForm),
	// How wide the character's trunk and head are, 1 or 0 for a human.
	wide:     f32,
}

Mark_Kind :: enum u8 {
	// The arm is too short for where the item is.
	Reach,
	// It moves more abruptly than the motion did.
	Jerk,
	Wrist,
	// The detection was not sure of a block.
	Unsure,
	// The only hand that holds the item goes elsewhere.
	Away,
}
MARK_IDS := [Mark_Kind]string{.Reach = "reach", .Jerk = "jerk", .Wrist = "wrist", .Unsure = "unsure", .Away = "away"}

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
	upright: f32,
	blocks:  []Block,
	marks:   []Mark,
	// The bones that were changed.
	changed: []bool,
	// The parts that move: how each is moved from its place, in the item's
	// space, frames of the first part first.
	parts:   []string,
	moved:   []XForm,
	// Who carries it too.
	partner: Partner_Result,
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
		for kind in weapon.Finger_Kind {
			to.hands[side].fingers[kind] += a.hands[side].fingers[kind] * w
		}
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
