package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../formats/model"

// What a clip does, read from its motion, and the name s&box's stock clips
// would give it (Walk_N, Run_E, Idle, Jump_Standing, Turn_L), or the name its
// file gives it, tidied (a Mixamo "Walking (2).fbx" is Walking).

Motion_Kind :: enum u8 {
	Other,
	Idle,
	Walk,
	Run,
	Sprint,
	Jump,
	Turn,
}

MOTION_NAMES := [Motion_Kind]string {
	.Other  = "other",
	.Idle   = "idle",
	.Walk   = "walk",
	.Run    = "run",
	.Sprint = "sprint",
	.Jump   = "jump",
	.Turn   = "turn",
}

// The speeds (hip heights per second: the retarget scales root motion by the
// ratio of hip heights, so a clip reads the same on source and target, and a
// rig of any size or unit alike) and shares of the height that tell motions
// apart.
Motion_Options :: struct {
	idle_speed:   f32,
	run_speed:    f32,
	sprint_speed: f32,
	// The hips rising this share of the height above where they mostly are.
	jump_rise:    f32,
	// Degrees of turn, with little travel, for a turn.
	turn_degrees: f32,
}

// For a person whose hips stand 0.95 m up: 0.3, 2.3 and 5 m/s.
DEFAULT_MOTION :: Motion_Options {
	idle_speed   = 0.31,
	run_speed    = 2.41,
	sprint_speed = 5.24,
	jump_rise    = 0.12,
	turn_degrees = 45,
}

// The hip height speeds in metres per second are given for when a rig's
// units are unknown.
PERSON_HIPS :: 0.954

Motion_Summary :: struct {
	kind:      Motion_Kind,
	// Ground speed in metres per second (in PERSON_HEIGHTs when the rig's
	// units are unknown): the hips' travel, or the ground the feet walk on
	// for a clip that walks in place.
	speed:     f32,
	// Where it travels relative to where it faces: N forward, E right, S
	// back, W left, and the four between; "" for no travel.
	direction: string,
	// Turn of the hips, degrees, positive to the left.
	turn:      f32,
	// How high the hips rise above where they mostly are, share of height.
	rise:      f32,
}

// Reads what clip (local poses on skeleton) does.
classify_motion :: proc(skeleton: Skeleton, profile: Body_Profile, hips: int, clip: Clip, contact_options: Foot_Contact_Options, options := DEFAULT_MOTION, standing := Skeleton{}) -> (m: Motion_Summary) {
	if clip.frames < 2 || hips < 0 || hips >= len(skeleton.bones) || profile.height <= 0 || clip.fps <= 0 {
		return
	}
	up := profile.up
	n := len(skeleton.bones)
	world := make([]Transform, n, context.temp_allocator)
	rest := make([]Transform, n, context.temp_allocator)
	model.rest_world(len(standing.bones) == n ? standing : skeleton, rest)
	heights := make([]f32, clip.frames, context.temp_allocator)
	places := make([][3]f32, clip.frames, context.temp_allocator)
	// Where the hips face on each frame, along the ground.
	facings := make([][3]f32, clip.frames, context.temp_allocator)
	first, last: Transform
	for f in 0 ..< clip.frames {
		global_pose(skeleton, clip, f, world)
		heights[f] = linalg.dot(world[hips].translation, up)
		places[f] = world[hips].translation
		facing := model.rotate(world[hips].rotation * conj(rest[hips].rotation), profile.forward)
		facings[f] = linalg.normalize0(facing - up * linalg.dot(facing, up))
		if f == 0 {
			first = world[hips]
		}
		if f == clip.frames - 1 {
			last = world[hips]
		}
	}
	// The ground the hips cover, every quarter second (the sway within a
	// step left out), and where it goes relative to where they face.
	step := max(int(math.round(clip.fps * 0.25)), 1)
	covered, ahead, right: f32
	for f := 0; f < clip.frames - 1; f += step {
		next := min(f + step, clip.frames - 1)
		d := places[next] - places[f]
		d -= up * linalg.dot(d, up)
		covered += linalg.length(d)
		ahead += linalg.dot(d, facings[f])
		right += linalg.dot(d, linalg.cross(facings[f], up))
	}
	seconds := f32(clip.frames - 1) / clip.fps
	// The hips' height at rest above the lowest foot, else half the height.
	hip_height := profile.height * 0.53
	if feet := foot_bones(skeleton, profile, context.temp_allocator); len(feet) > 0 {
		lowest := max(f32)
		for b in feet {
			lowest = min(lowest, linalg.dot(rest[b].translation, up))
		}
		if h := linalg.dot(rest[hips].translation, up) - lowest; h > 0.1 * profile.height {
			hip_height = h
		}
	}
	// In hip heights per second.
	speed := covered / seconds / hip_height
	// A moving root already carries the stride. Its feet can swing faster
	// than the body, so infer belt speed only for an in-place cycle.
	travel := last.translation - first.translation
	if linalg.length(travel - up * linalg.dot(travel, up)) <= CLIP_TRAVEL * profile.height {
		contacts := detect_foot_contacts(skeleton, clip, profile, contact_options, standing, context.temp_allocator)
		ground := contacts.ground - up * linalg.dot(contacts.ground, up)
		if treadmill := linalg.length(ground) / hip_height; treadmill > speed {
			speed = treadmill
			ahead, right = -linalg.dot(ground, facings[0]), -linalg.dot(ground, linalg.cross(facings[0], up))
		}
	}
	m.speed = speed * (skeleton.unit_meters > 0 ? hip_height * skeleton.unit_meters : PERSON_HIPS)
	m.turn = heading_turn(first.rotation, last.rotation, profile)
	if speed >= options.idle_speed {
		m.direction = compass(ahead, right)
	}

	// The hips' usual height: the median.
	sorted := make([]f32, len(heights), context.temp_allocator)
	copy(sorted, heights)
	slice.sort(sorted)
	usual := sorted[len(sorted) / 2]
	m.rise = (sorted[len(sorted) - 1] - usual) / profile.height

	switch {
	case m.rise > options.jump_rise:
		m.kind = .Jump
	case abs(m.turn) > options.turn_degrees && speed < options.run_speed * 0.5:
		m.kind = .Turn
	case speed < options.idle_speed:
		m.kind = .Idle
	case speed < options.run_speed:
		m.kind = .Walk
	case speed < options.sprint_speed:
		m.kind = .Run
	case:
		m.kind = .Sprint
	}
	return
}

// The stock-style name of a motion: Idle, Walk_N, Run_NE, Sprint_N,
// Jump_Standing or Jump_Running, Turn_L or Turn_R; "" for Other.
motion_name :: proc(m: Motion_Summary, allocator := context.allocator) -> string {
	direction := m.direction != "" ? m.direction : "N"
	switch m.kind {
	case .Other:
		return ""
	case .Idle:
		return strings.clone("Idle", allocator)
	case .Walk:
		return fmt.aprintf("Walk_%s", direction, allocator = allocator)
	case .Run:
		return fmt.aprintf("Run_%s", direction, allocator = allocator)
	case .Sprint:
		return fmt.aprintf("Sprint_%s", direction, allocator = allocator)
	case .Jump:
		return strings.clone(m.direction == "" ? "Jump_Standing" : "Jump_Running", allocator)
	case .Turn:
		return strings.clone(m.turn > 0 ? "Turn_L" : "Turn_R", allocator)
	}
	return ""
}

// A clip's name from its source, tidied for s&box: the take's name, or the
// file's for an exporter's placeholder take (clip_name_for), without the
// copy counters and side notes downloads add ("Walking (2)", "Run - In
// Place"), then as ModelDoc takes it.
source_clip_name :: proc(take, file_stem: string, clips_in_file: int, allocator := context.allocator) -> string {
	name := clip_name_for(take, file_stem, clips_in_file)
	// "Walking (2)" and "Walking(2)": a trailing counter in brackets.
	if strings.has_suffix(name, ")") {
		if open := strings.last_index_byte(name, '('); open > 0 {
			inside := name[open + 1:len(name) - 1]
			digits := len(inside) > 0
			for c in inside {
				digits &&= c >= '0' && c <= '9'
			}
			if digits {
				name = strings.trim_space(name[:open])
			}
		}
	}
	return sanitize_clip_name(name, allocator)
}

// A direction along the ground, as how far it goes ahead and to the right of
// where the hips face, as a compass point (N ahead, E to the right).
@(private = "file")
compass :: proc(ahead, right: f32) -> string {
	if ahead * ahead + right * right < 1e-12 {
		return ""
	}
	angle := math.atan2(right, ahead) * math.DEG_PER_RAD
	POINTS := [8]string{"N", "NE", "E", "SE", "S", "SW", "W", "NW"}
	return POINTS[int(math.floor((angle + 360 + 22.5) / 45)) % 8]
}
