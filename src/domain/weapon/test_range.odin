package weapon

import "core:math"
import "core:math/linalg"

// Trying a weapon with its stats: the attack, spread, ammunition and reload
// rules of s&box's Sandbox.BaseCombatWeapon, run against a board in front of
// the eye. The stats are given to every step, so an edit counts at once.
// Seen from the eye: X ahead, Y left, Z up, inches.

RANGE_HEALTH :: f32(100)
// The board: as wide and tall as a person, its middle at the eye's height.
RANGE_BOARD :: [2]f32{20, 66}
RANGE_BOARD_MIDDLE :: f32(-27)
RANGE_NEAR :: f32(24)
RANGE_FAR :: f32(9000)

Range_Event :: enum u8 {
	Attack,
	Dry,
	Reload_Start,
	// A round loaded by hand, one at a time.
	Round_In,
	Reload_End,
	Down,
}

Range_Hole :: struct {
	// On the board, from its middle: left and up.
	at:   [2]f32,
	time: f32,
}

Range_Test :: struct {
	time:         f32,
	// How far off the board stands.
	distance:     f32,
	clip, spare:  int,
	next:         f32,
	last_attack:  f32,
	reloading:    bool,
	reload_from:  f32,
	reload_until: f32,
	health:       f32,
	// When the board was brought down; it stands again a second later.
	down_at:      f32,
	down:         bool,
	// Since the board last stood: when it was first hit.
	first_hit:    f32,
	hit_yet:      bool,
	// The last take-down's time from first hit to down.
	kill_seconds: f32,
	attacks, landed, bullets: int,
	// The last attack was a heavy one, and whether it met the board.
	heavy, met:   bool,
	blocking:     bool,
	damage, last_damage: f32,
	last_hit:     f32,
	holes:        [48]Range_Hole,
	hole_count:   int,
	seed:         u32,
}

range_start :: proc(s: Weapon_Stats, distance: f32) -> Range_Test {
	return {
		distance = distance,
		clip = max(int(s[.Clip]), 1),
		spare = int(s[.Reserve]),
		next = s[.Deploy],
		last_attack = -1000,
		last_hit = -1000,
		health = RANGE_HEALTH,
		kill_seconds = -1,
		seed = 0x9E3779B9,
	}
}

// How far the spread has opened: 1 right after a shot, 0 once settled.
range_bloom :: proc(r: ^Range_Test, s: Weapon_Stats) -> f32 {
	return s[.Recovery] <= 0 ? 0 : clamp(1 - (r.time - r.last_attack) / s[.Recovery], 0, 1)
}

// The cone a shot falls in now, degrees across and up.
range_spread :: proc(r: ^Range_Test, s: Weapon_Stats) -> [2]f32 {
	return [2]f32{s[.Spread_Wide], s[.Spread_Tall]} + s[.Bloom] * range_bloom(r, s)
}

@(private = "file")
random :: proc(r: ^Range_Test) -> f32 {
	r.seed ~= r.seed << 13
	r.seed ~= r.seed >> 17
	r.seed ~= r.seed << 5
	return f32(r.seed & 0xFFFFFF) / f32(0x1000000)
}

// One moment of the test. aim is where the eye looks (a direction);
// held and pressed are the trigger, reload the reload key; heavy and
// blocking are a melee weapon's right mouse button, clicked and held.
range_step :: proc(r: ^Range_Test, t: Weapon_Type, s: Weapon_Stats, dt: f32, aim: Vec3, held, pressed, reload: bool, heavy := false, blocking := false) -> (events: bit_set[Range_Event]) {
	r.time += dt
	gun := is_firearm(t)
	if r.down && r.time - r.down_at > 1 {
		r.down, r.health, r.hit_yet = false, RANGE_HEALTH, false
	}
	size := max(int(s[.Clip]), 1)
	// A magazine made smaller on the sheet holds no more than it does.
	if r.clip > size {
		r.spare += r.clip - size
		r.clip = size
	}
	if r.reloading && r.time >= r.reload_until {
		if s[.One_By_One] > 0 {
			if r.spare > 0 && r.clip < size {
				r.clip += 1
				r.spare -= 1
				events += {.Round_In}
			}
			r.reload_from, r.reload_until = r.reload_until, r.reload_until + s[.Reload]
			if r.clip >= size || r.spare == 0 {
				r.reloading = false
			}
		} else {
			taken := min(size - r.clip, r.spare)
			r.clip += taken
			r.spare -= taken
			r.reloading = false
		}
		if !r.reloading {
			events += {.Reload_End}
		}
	}
	begin_reload :: proc(r: ^Range_Test, s: Weapon_Stats, size: int) -> bool {
		if r.reloading || r.clip >= size || r.spare <= 0 {
			return false
		}
		r.reloading, r.reload_from, r.reload_until = true, r.time, r.time + s[.Reload]
		return true
	}
	if gun && reload && begin_reload(r, s, size) {
		events += {.Reload_Start}
	}
	wants := s[.Automatic] > 0 ? held : pressed
	r.blocking = t == .Melee && blocking && s[.Block] > 0 && r.time >= r.next
	strong := t == .Melee && heavy && s[.Heavy_Damage] > 0
	wants = (wants || strong) && !r.blocking
	// Loading one at a time stops for a shot, as the stock shotgun's does.
	if gun && wants && r.reloading && s[.One_By_One] > 0 && r.clip > 0 {
		r.reloading = false
		events += {.Reload_End}
	}
	if !wants || r.time < r.next || r.reloading {
		return
	}
	if gun && r.clip == 0 {
		r.next = r.time + 0.15
		events += {.Dry}
		if begin_reload(r, s, size) {
			events += {.Reload_Start}
		}
		return
	}
	spread := range_spread(r, s)
	if gun {
		r.clip -= 1
	}
	// Kept to the rate, not to the frames, while the trigger is held.
	r.next = (r.time - r.next < dt ? r.next : r.time) + s[.Delay]
	r.last_attack = r.time
	r.attacks += 1
	events += {.Attack}
	r.last_damage = 0
	r.heavy, r.met = strong, false
	damage := strong ? s[.Heavy_Damage] : s[.Damage]
	count := gun ? int(s[.Pellets]) : 1
	for _ in 0 ..< count {
		r.bullets += 1
		way := linalg.normalize(aim)
		if gun {
			way = aim_cone(way, spread, random(r), random(r))
		}
		at, hit := range_hit(r, s, way)
		if !hit {
			continue
		}
		r.landed += 1
		r.met = true
		r.last_damage += damage
		r.holes[r.hole_count % len(r.holes)] = {at, r.time}
		r.hole_count += 1
	}
	if t == .Melee && (strong || !r.met) {
		r.next = r.time + (strong ? s[.Heavy_Delay] : s[.Miss_Delay])
	}
	if r.last_damage > 0 && !r.down {
		if !r.hit_yet {
			r.hit_yet, r.first_hit = true, r.time
		}
		r.last_hit = r.time
		r.damage += r.last_damage
		r.health = max(r.health - r.last_damage, 0)
		if r.health <= 0 {
			r.down, r.down_at, r.kill_seconds = true, r.time, r.time - r.first_hit
			events += {.Down}
		}
	}
	return
}

// A direction turned at random by up to half the spread each way, degrees
// across and up from edge to edge, as the engine's Vector3.WithAimCone does.
@(private = "file")
aim_cone :: proc(way: Vec3, spread: [2]f32, a, b: f32) -> Vec3 {
	yaw := rad(spread.x * 0.5 * (a * 2 - 1))
	pitch := rad(spread.y * 0.5 * (b * 2 - 1))
	left := linalg.normalize(linalg.cross(Vec3{0, 0, 1}, way))
	up := linalg.cross(way, left)
	return linalg.normalize(way + left * math.tan(yaw) + up * math.tan(pitch))
}

// Where on the board a way from the eye lands, the attack as thick as its
// radius and no longer than its range.
range_hit :: proc(r: ^Range_Test, s: Weapon_Stats, way: Vec3) -> (at: [2]f32, hit: bool) {
	if way.x <= 1e-4 {
		return
	}
	along := r.distance / way.x
	p := way * along
	half := RANGE_BOARD * 0.5
	at = {p.y, p.z - RANGE_BOARD_MIDDLE}
	near := [2]f32{clamp(at.x, -half.x, half.x), clamp(at.y, -half.y, half.y)}
	if linalg.length(at - near) > s[.Radius] {
		return
	}
	// A thick attack touches the board its radius early.
	return near, along - s[.Radius] <= s[.Range]
}
