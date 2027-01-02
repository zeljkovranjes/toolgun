package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

import "../formats/model"

// Finishing a retargeted clip for s&box, after its trims: reversed, played
// faster or slower, resampled to a frame rate, its root motion kept, taken
// out (in place) or left for ModelDoc to extract, set on the ground, and its
// end blended into its start when it loops. Separately, the keys a DMX can do
// without (reduce_keys).

Root_Motion :: enum u8 {
	// Extract when the hips travel along the ground (clip_travels), keep
	// otherwise.
	Auto,
	// The motion stays in the clip as it is; nothing is extracted.
	Keep,
	// The hips' travel along the ground is taken out of the clip; their
	// sway within each stride stays, so the feet still stride.
	In_Place,
	// The motion stays in the clip and ModelDoc extracts it from the hips
	// (an ExtractMotion node), as stock locomotion clips have it.
	Extract,
}

Loop_Mode :: enum u8 {
	// Loops when its first and last poses are close.
	Auto,
	On,
	Off,
}

// A constant rotation in the target joint's parent space. The name survives
// conversion to a VMDL whose bones are numbered differently.
Bone_Adjustment :: struct {
	name: string,
	rotation: quaternion128,
}

// X across the body, Y up, Z forward. Use the standing parent's axes rather
// than the bone's own roll: opposing shoulders seldom have matching rolls.
adjustment_axes :: proc(skeleton: Skeleton, bone: int, up, forward: [3]f32) -> [3][3]f32 {
	parent: quaternion128 = 1
	for i := skeleton.bones[bone].parent; i >= 0; i = skeleton.bones[i].parent {
		parent = skeleton.bones[i].rest.rotation * parent
	}
	inverse := linalg.quaternion_inverse(parent)
	x := linalg.normalize(linalg.cross(up, forward))
	return {model.rotate(inverse, x), model.rotate(inverse, up), model.rotate(inverse, linalg.cross(x, up))}
}

adjustment_rotation :: proc(axes: [3][3]f32, degrees: [3]f32) -> quaternion128 {
	q: quaternion128 = 1
	for angle, i in degrees {
		q = linalg.quaternion_angle_axis_f32(math.to_radians(angle), axes[i]) * q
	}
	return linalg.normalize(q)
}

// Rotations are axial vectors. Reflecting across the body's middle keeps
// the turn about X and reverses the other two.
mirror_adjustment :: proc(degrees: [3]f32) -> [3]f32 {
	return {degrees.x, -degrees.y, -degrees.z}
}

adjust_clip :: proc(skeleton: Skeleton, clip: Clip, adjustments: []Bone_Adjustment) {
	for change in adjustments {
		i := find_bone(skeleton, change.name)
		if i < 0 || i >= clip.bone_count {
			continue
		}
		for f in 0 ..< clip.frames {
			k := f * clip.bone_count + i
			clip.rotations[k] = linalg.normalize(change.rotation * clip.rotations[k])
		}
	}
}

// Every number of the finish. Distances are shares of the body's height.
Finish_Options :: struct {
	// Plays this many times faster (0.5 for half speed); 1 as it is.
	speed:           f32,
	reverse:         bool,
	// Frames per second written; 0 keeps the clip's.
	fps:             f32,
	root_motion:     Root_Motion,
	// Seconds the in-place path is averaged over: sway faster than this stays.
	in_place_window: f32,
	// An extracted clip whose hips turn more than this (degrees) has its turn
	// extracted too.
	extract_turn:    f32,
	// Lifts or lowers the clip so its feet stand where the rig's feet stand
	// at rest (a clip that floats or sinks); moves under ground_least are left.
	// A clip copied onto its own body stands where it was made to, unless
	// ground_own.
	ground:          bool,
	ground_own:      bool,
	ground_least:    f32,
	loop:            Loop_Mode,
	// Auto loops a clip whose last pose is within these of its first: every
	// bone's turn (degrees) and the hips' place (its travel aside). One that
	// plays once (clip_plays_once) does not, and one copied onto its own body
	// must end in its first pose (LOOP_DEGREES) and is not blended.
	loop_degrees:    f32,
	loop_distance:   f32,
	// Seconds over which the end blends into the start.
	loop_blend:      f32,
	// Drops keys a straight blend between their neighbours gives within
	// these: a bone's turn (degrees) and its offset.
	reduce:          bool,
	reduce_degrees:  f32,
	reduce_distance: f32,
	adjustments:     []Bone_Adjustment,
}

DEFAULT_FINISH :: Finish_Options {
	speed           = 1,
	reverse         = false,
	fps             = 0,
	root_motion     = .Auto,
	in_place_window = 1,
	extract_turn    = 30,
	ground          = true,
	ground_least    = 0.005,
	loop            = .Auto,
	loop_degrees    = 20,
	loop_distance   = 0.05,
	loop_blend      = 0.25,
	reduce          = false,
	reduce_degrees  = 0.1,
	reduce_distance = 0.0002,
}

// What the finish did. Distances are in skeleton units.
Finish_Report :: struct {
	frames_in:      int,
	fps_in:         f32,
	frames:         int,
	fps:            f32,
	reversed:       bool,
	speed:          f32,
	// What became of the root motion (never Auto), and whether the turn is
	// extracted with it.
	root_motion:    Root_Motion,
	extract_turn:   bool,
	// The hips' travel along the ground first to last, and their turn
	// (degrees, positive to the left).
	travel:         f32,
	turn:           f32,
	ground_shift:   f32,
	loopable:       bool,
	looping:        bool,
	// How far the last pose is from the first, before the loop was made
	// seamless and after: the worst bone's turn (degrees) and the hips' place.
	seam_degrees_before:  f32,
	seam_distance_before: f32,
	seam_degrees:   f32,
	seam_distance:  f32,
}

// Finishes clip (local poses on skeleton; hips its hips bone, -1 for none).
// standing: the rig posed standing when its rest does not (its feet's ground).
finish_clip :: proc(skeleton: Skeleton, profile: Body_Profile, hips: int, clip: Clip, options: Finish_Options, standing := Skeleton{}, allocator := context.allocator) -> (out: Clip, report: Finish_Report) {
	report.frames_in, report.fps_in = clip.frames, clip.fps
	out = clip
	if options.reverse {
		out = reverse_clip(out, context.temp_allocator)
		report.reversed = true
	}
	speed := options.speed > 0 ? options.speed : 1
	fps := options.fps > 0 ? options.fps : out.fps
	report.speed = speed
	if speed != 1 || fps != out.fps {
		out = resample_clip(out, fps, speed, context.temp_allocator)
	}
	// The rest of the work is in place, on a copy of its own.
	out = clone_clip(out, allocator)
	// Last, after loop blending and before key reduction, including rigs
	// without hips. Preview applies the same delta to the sampled pose.
	defer adjust_clip(skeleton, out, options.adjustments)
	report.frames, report.fps = out.frames, out.fps
	if out.frames == 0 || hips < 0 || hips >= len(skeleton.bones) || profile.height <= 0 {
		report.root_motion = options.root_motion == .Auto ? .Keep : options.root_motion
		return
	}
	up := profile.up
	path := hips_path(skeleton, out, hips, context.temp_allocator)
	moved := path[out.frames - 1].translation - path[0].translation
	report.travel = linalg.length(moved - up * linalg.dot(moved, up))
	report.turn = heading_turn(path[0].rotation, path[out.frames - 1].rotation, profile)

	report.root_motion = options.root_motion
	if report.root_motion == .Auto {
		report.root_motion = clip_travels(skeleton, out, hips, profile) ? .Extract : .Keep
	}
	if report.root_motion == .In_Place {
		take_out_travel(skeleton, &out, path, up, options.in_place_window)
	}
	report.extract_turn = report.root_motion == .Extract && abs(report.turn) > options.extract_turn

	if options.ground && (!clip.copied || options.ground_own) {
		report.ground_shift = ground_clip(skeleton, profile, &out, options.ground_least, standing)
	}

	in_place := report.root_motion == .In_Place
	report.seam_degrees_before, report.seam_distance_before = loop_seam(skeleton, out, hips, up, in_place)
	report.seam_degrees, report.seam_distance = report.seam_degrees_before, report.seam_distance_before
	degrees := clip.copied ? min(options.loop_degrees, LOOP_DEGREES) : options.loop_degrees
	report.loopable = out.frames >= 3 && !clip_plays_once(clip) && report.seam_degrees_before <= degrees && report.seam_distance_before <= options.loop_distance * profile.height
	report.looping = options.loop == .On || options.loop == .Auto && report.loopable
	if report.looping && out.frames >= 3 && (!clip.copied || options.loop == .On) {
		blend := clamp(int(math.round(options.loop_blend * out.fps)), 1, out.frames / 2)
		make_seamless(skeleton, &out, hips, up, in_place, blend)
		report.seam_degrees, report.seam_distance = loop_seam(skeleton, out, hips, up, in_place)
	}
	return
}

// The clip played backwards.
reverse_clip :: proc(clip: Clip, allocator := context.allocator) -> Clip {
	out := clip
	n := clip.bone_count
	out.translations = make([][3]f32, len(clip.translations), allocator)
	out.rotations = make([]quaternion128, len(clip.rotations), allocator)
	out.scales = make([][3]f32, len(clip.scales), allocator)
	for f in 0 ..< clip.frames {
		g := clip.frames - 1 - f
		copy(out.translations[f * n:][:n], clip.translations[g * n:][:n])
		copy(out.rotations[f * n:][:n], clip.rotations[g * n:][:n])
		copy(out.scales[f * n:][:n], clip.scales[g * n:][:n])
	}
	if len(clip.morphs) > 0 {
		out.morphs = slice.clone(clip.morphs, allocator)
		for &track in out.morphs {
			track.weights = slice.clone(track.weights, allocator)
			slice.reverse(track.weights)
		}
	}
	return out
}

// The clip at fps frames per second, played speed times as fast: its
// frames blended from those around each new frame's time.
resample_clip :: proc(clip: Clip, fps, speed: f32, allocator := context.allocator) -> Clip {
	if clip.frames < 2 || clip.fps <= 0 || fps <= 0 || speed <= 0 {
		return clone_clip(clip, allocator)
	}
	duration := f32(clip.frames - 1) / clip.fps / speed
	frames := max(int(math.round(duration * fps)) + 1, 2)
	n := clip.bone_count
	out := Clip {
		name         = clip.name,
		fps          = fps,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n, allocator),
		rotations    = make([]quaternion128, frames * n, allocator),
		scales       = make([][3]f32, frames * n, allocator),
	}
	pose := make([]Transform, n, context.temp_allocator)
	last := f32(clip.frames - 1) / clip.fps
	for f in 0 ..< frames {
		// The last frame lands on the source's last, whatever the rounding.
		t := f == frames - 1 ? last : f32(f) / fps * speed
		clip_pose(clip, min(t, last), pose)
		for p, i in pose {
			out.translations[f * n + i], out.rotations[f * n + i], out.scales[f * n + i] = p.translation, p.rotation, p.scale
		}
	}
	return out
}

clone_clip :: proc(clip: Clip, allocator := context.allocator) -> Clip {
	out := clip
	out.translations = slice.clone(clip.translations, allocator)
	out.rotations = slice.clone(clip.rotations, allocator)
	out.scales = slice.clone(clip.scales, allocator)
	return out
}

// The clip's root placed as Unity places a humanoid clip's: at the first
// frame the body faces facing degrees (counter-clockwise from the model's
// forward, about its up), measured as HumanPose measures it (the sideways
// line through the hips and the shoulders, averaged), and its hips stand
// over the origin. original_turn turns the clip by facing from where it
// faces instead, and original_place leaves it where it stands (Unity's
// "Based Upon: Original"). The turn and the move go on the root bones.
place_root :: proc(skeleton: Skeleton, clip: Clip, mapping: Bone_Mapping, profile: Body_Profile, facing: f32, original_turn, original_place: bool, allocator := context.allocator) -> Clip {
	out := clone_clip(clip, allocator)
	hips := mapping.bones[.Hips]
	up := linalg.normalize0(profile.up)
	forward := linalg.normalize0(profile.forward - up * linalg.dot(profile.forward, up))
	if hips < 0 || clip.frames == 0 || clip.bone_count != len(skeleton.bones) || linalg.length2(forward) < 0.5 {
		return out
	}
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	global_pose(skeleton, clip, 0, world)
	side: [3]f32
	for pair in ([2][2]Role{{.Thigh_L, .Thigh_R}, {.Upper_Arm_L, .Upper_Arm_R}}) {
		l, r := mapping.bones[pair[0]], mapping.bones[pair[1]]
		if l >= 0 && r >= 0 {
			side += linalg.normalize0(world[r].translation - world[l].translation)
		}
	}
	side -= up * linalg.dot(side, up)
	if linalg.length2(side) < 1e-12 {
		return out
	}
	body := linalg.cross(up, linalg.normalize(side))
	left := linalg.cross(up, forward)
	now := math.atan2(linalg.dot(body, left), linalg.dot(body, forward)) * math.DEG_PER_RAD
	turn := linalg.quaternion_angle_axis_f32(math.to_radians(original_turn ? facing : facing - now), up)
	at := linalg.quaternion_mul_vector3(turn, world[hips].translation)
	shift := original_place ? [3]f32{} : -(at - up * linalg.dot(at, up))
	for f in 0 ..< out.frames {
		for b, i in skeleton.bones {
			if b.parent >= 0 {
				continue
			}
			k := f * out.bone_count + i
			out.rotations[k] = turn * out.rotations[k]
			out.translations[k] = linalg.quaternion_mul_vector3(turn, out.translations[k]) + shift
		}
	}
	return out
}

// The hips' world transform on every frame.
@(private = "file")
hips_path :: proc(skeleton: Skeleton, clip: Clip, hips: int, allocator := context.allocator) -> []Transform {
	path := make([]Transform, clip.frames, allocator)
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	for f in 0 ..< clip.frames {
		global_pose(skeleton, clip, f, world)
		path[f] = world[hips]
	}
	return path
}

// How far a rig turns about up from one hips rotation to another, in
// degrees, positive to its left.
heading_turn :: proc(from, to: quaternion128, profile: Body_Profile) -> f32 {
	up := profile.up
	facing := model.rotate(to * conj(from), profile.forward)
	facing -= up * linalg.dot(facing, up)
	if linalg.length2(facing) < 1e-12 {
		return 0
	}
	facing = linalg.normalize(facing)
	forward := profile.forward - up * linalg.dot(profile.forward, up)
	forward = linalg.normalize0(forward)
	left := linalg.cross(up, forward)
	return math.atan2(linalg.dot(facing, left), linalg.dot(facing, forward)) * math.DEG_PER_RAD
}

// Takes the hips' travel along the ground out of the clip: the path their
// steps average to over window seconds (its velocity averaged, so a steady
// walk loses all its travel and keeps its sway) is taken off every root.
@(private = "file")
take_out_travel :: proc(skeleton: Skeleton, clip: ^Clip, path: []Transform, up: [3]f32, window: f32) {
	frames := clip.frames
	if frames < 2 {
		return
	}
	velocity := make([][3]f32, frames - 1, context.temp_allocator)
	for f in 0 ..< frames - 1 {
		v := path[f + 1].translation - path[f].translation
		velocity[f] = v - up * linalg.dot(v, up)
	}
	half := max(int(math.round(window * clip.fps)) / 2, 0)
	// A running sum: each frame's average over the frames within half.
	sums := make([][3]f32, frames, context.temp_allocator)
	for f in 0 ..< frames - 1 {
		sums[f + 1] = sums[f] + velocity[f]
	}
	n := clip.bone_count
	travel: [3]f32
	for f in 0 ..< frames {
		if f > 0 {
			a, b := max(f - 1 - half, 0), min(f - 1 + half, frames - 2)
			travel += (sums[b + 1] - sums[a]) / f32(b - a + 1)
		}
		for bone, i in skeleton.bones {
			if bone.parent < 0 {
				clip.translations[f * n + i] -= travel
			}
		}
	}
}

// Moves the clip along up so its feet stand on the rig's ground: the lowest
// a foot comes on most frames (the tenth lowest of a hundred) meets the
// lowest foot at rest. Returns the shift (0 when under least of the height).
@(private = "file")
ground_clip :: proc(skeleton: Skeleton, profile: Body_Profile, clip: ^Clip, least: f32, standing: Skeleton) -> f32 {
	feet := foot_bones(skeleton, profile, context.temp_allocator)
	if len(feet) == 0 || clip.frames == 0 {
		return 0
	}
	up := profile.up
	rest := make([]Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(len(standing.bones) == len(skeleton.bones) ? standing : skeleton, rest)
	ground := max(f32)
	for b in feet {
		ground = min(ground, linalg.dot(rest[b].translation, up))
	}
	lowest := make([]f32, clip.frames, context.temp_allocator)
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	for f in 0 ..< clip.frames {
		global_pose(skeleton, clip^, f, world)
		lowest[f] = max(f32)
		for b in feet {
			lowest[f] = min(lowest[f], linalg.dot(world[b].translation, up))
		}
	}
	slice.sort(lowest)
	shift := ground - lowest[clip.frames / 10]
	if abs(shift) < least * profile.height {
		return 0
	}
	n := clip.bone_count
	for f in 0 ..< clip.frames {
		for bone, i in skeleton.bones {
			if bone.parent < 0 {
				clip.translations[f * n + i] += up * shift
			}
		}
	}
	return shift
}

// Each leg's ground-contact bone and the bone above it (its heel).
foot_bones :: proc(skeleton: Skeleton, profile: Body_Profile, allocator := context.allocator) -> []int {
	feet := make([dynamic]int, allocator)
	for limb in profile.limbs {
		if limb.role != .Leg || limb.contact_bone < 0 || limb.contact_bone >= len(skeleton.bones) {
			continue
		}
		append(&feet, limb.contact_bone)
		if parent := skeleton.bones[limb.contact_bone].parent; parent >= 0 {
			append(&feet, parent)
		}
	}
	return feet[:]
}

// The angle between two rotations, in degrees; files' quaternions are not
// always of unit length, so the cosine is taken of the unit ones.
rotation_degrees :: proc(a, b: quaternion128) -> f32 {
	d := abs(real(a) * real(b) + imag(a) * imag(b) + jmag(a) * jmag(b) + kmag(a) * kmag(b))
	norms := linalg.length(a) * linalg.length(b)
	if norms > 0 {
		d /= norms
	}
	return 2 * math.acos(min(d, 1)) * math.DEG_PER_RAD
}

// How far the last pose is from the first: the worst bone's turn (degrees)
// and how far the hips stand from where they started, their travel along the
// ground aside unless it was taken out (in_place).
loop_seam :: proc(skeleton: Skeleton, clip: Clip, hips: int, up: [3]f32, in_place: bool) -> (degrees, distance: f32) {
	if clip.frames < 2 {
		return
	}
	n := clip.bone_count
	last := (clip.frames - 1) * n
	for i in 0 ..< min(n, len(skeleton.bones)) {
		degrees = max(degrees, rotation_degrees(clip.rotations[i], clip.rotations[last + i]))
	}
	if hips >= 0 {
		world := make([]Transform, len(skeleton.bones), context.temp_allocator)
		global_pose(skeleton, clip, 0, world)
		first := world[hips].translation
		global_pose(skeleton, clip, clip.frames - 1, world)
		d := world[hips].translation - first
		if !in_place {
			d = up * linalg.dot(d, up)
		}
		distance = linalg.length(d)
	}
	return
}

// Blends the clip's last blend frames into its first pose, so it plays round
// without a jump: each bone's difference between its last and first frame is
// added in over those frames, easing in, so the motion keeps its detail and
// the last frame is the first again. The hips and the bones above them keep
// their travel along the ground (root motion stays continuous) unless it was
// taken out.
@(private = "file")
make_seamless :: proc(skeleton: Skeleton, clip: ^Clip, hips: int, up: [3]f32, in_place: bool, blend: int) {
	n := clip.bone_count
	frames := clip.frames
	last := (frames - 1) * n
	// The bones carrying the travel: the hips and their ancestors.
	carries := make([]bool, n, context.temp_allocator)
	for b := hips; b >= 0 && b < n; b = skeleton.bones[b].parent {
		carries[b] = true
	}
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	global_pose(skeleton, clip^, frames - 1, world)
	turn := make([]quaternion128, n, context.temp_allocator)
	shift := make([][3]f32, n, context.temp_allocator)
	for i in 0 ..< n {
		a, z := clip.rotations[i], clip.rotations[last + i]
		if real(a) * real(z) + imag(a) * imag(z) + jmag(a) * jmag(z) + kmag(a) * kmag(z) < 0 {
			a = -a
		}
		turn[i] = linalg.normalize(a * conj(z))
		shift[i] = clip.translations[i] - clip.translations[last + i]
		if carries[i] && !in_place {
			// Only the part along up, in the parent's frame.
			axis := up
			if parent := skeleton.bones[i].parent; parent >= 0 {
				axis = linalg.normalize0(model.rotate(conj(world[parent].rotation), up))
			}
			shift[i] = axis * linalg.dot(shift[i], axis)
		}
	}
	start := frames - blend
	for f in start ..< frames {
		x := f32(f - start + 1) / f32(blend)
		w := x * x * (3 - 2 * x)
		for i in 0 ..< n {
			o := f * n + i
			step := linalg.quaternion_slerp(quaternion128(1), turn[i], w)
			clip.rotations[o] = linalg.normalize(step * clip.rotations[o])
			clip.translations[o] += shift[i] * w
		}
	}
}

// The keys a DMX needs of each channel (2 * bone for its offset, 2 * bone + 1
// for its turn): the first and last, and those a straight blend between the
// keys kept around them misses by more than degrees or distance (skeleton
// units). Douglas-Peucker on each channel. kept counts them, of total.
reduce_keys :: proc(clip: Clip, degrees, distance: f32, allocator := context.allocator) -> (keys: [][]i32, kept, total: int) {
	n := clip.bone_count
	frames := clip.frames
	keys = make([][]i32, 2 * n, allocator)
	total = 2 * n * frames
	if frames == 0 {
		return
	}
	marks := make([]bool, frames, context.temp_allocator)
	Span :: struct {
		a, b: int,
	}
	stack := make([dynamic]Span, 0, 64, context.temp_allocator)
	cos_half := math.cos(degrees * math.RAD_PER_DEG * 0.5)
	for channel in 0 ..< 2 * n {
		bone, turns := channel / 2, channel % 2 == 1
		slice.fill(marks, false)
		marks[0], marks[frames - 1] = true, true
		clear(&stack)
		if frames > 2 {
			append(&stack, Span{0, frames - 1})
		}
		for len(stack) > 0 {
			span := pop(&stack)
			worst: f32 = 0
			worst_at := -1
			for f in span.a + 1 ..< span.b {
				t := f32(f - span.a) / f32(span.b - span.a)
				miss: f32
				if turns {
					qa := linalg.normalize(clip.rotations[span.a * n + bone])
					qb := linalg.normalize(clip.rotations[span.b * n + bone])
					q := linalg.quaternion_slerp(qa, qb, t)
					v := linalg.normalize(clip.rotations[f * n + bone])
					// 1 - |cos(half angle)|: 0 for the same rotation.
					miss = 1 - abs(real(q) * real(v) + imag(q) * imag(v) + jmag(q) * jmag(v) + kmag(q) * kmag(v))
					if miss <= 1 - cos_half {
						continue
					}
				} else {
					p := linalg.lerp(clip.translations[span.a * n + bone], clip.translations[span.b * n + bone], t)
					miss = linalg.length(clip.translations[f * n + bone] - p)
					if miss <= distance {
						continue
					}
				}
				if miss > worst {
					worst, worst_at = miss, f
				}
			}
			if worst_at >= 0 {
				marks[worst_at] = true
				append(&stack, Span{span.a, worst_at}, Span{worst_at, span.b})
			}
		}
		count := 0
		for m in marks {
			count += m ? 1 : 0
		}
		list := make([]i32, count, allocator)
		k := 0
		for m, f in marks {
			if m {
				list[k] = i32(f)
				k += 1
			}
		}
		keys[channel] = list
		kept += count
	}
	return
}
