package weapon

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

// A weapon's stat sheet: what it does in game, as s&box's own weapon
// component (Sandbox.BaseCombatWeapon) takes it. Each type starts with the
// numbers of the weapon Facepunch ships for it; a stat set by hand stays
// when the type changes, the rest follow it.
Weapon_Stat :: enum u8 {
	Damage,
	Pellets,
	Delay,
	Automatic,
	Clip,
	Reserve,
	Reload,
	One_By_One,
	Deploy,
	Range,
	Radius,
	Force,
	Spread_Wide,
	Spread_Tall,
	Bloom,
	Recovery,
	Miss_Delay,
	Heavy_Damage,
	Heavy_Delay,
	Block,
	Fuse,
	Blast,
	Speed,
	Bounce,
	Burn_Time,
}

Weapon_Stats :: [Weapon_Stat]f32

Stat_Kind :: enum u8 {
	Number,
	Whole,
	Switch,
}

// Whose sheet a stat is on.
Stat_For :: enum u8 {
	Gun,
	Melee,
	Fists,
	// Thrown: one that explodes, that burns, and that sticks.
	Explode,
	Burn,
	Stick,
}

@(private = "file")
THROWN :: bit_set[Stat_For]{.Explode, .Burn, .Stick}
@(private = "file")
STRUCK :: bit_set[Stat_For]{.Gun, .Melee, .Fists}

Stat_Info :: struct {
	key, label, unit: string,
	kind:             Stat_Kind,
	low, high:        f32,
	on:               bit_set[Stat_For],
}

STATS := [Weapon_Stat]Stat_Info {
	.Damage      = {"damage", "Damage", "", .Number, 0, 10000, STRUCK + THROWN},
	.Pellets     = {"pellets", "Bullets per shot", "", .Whole, 1, 64, {.Gun}},
	.Delay       = {"delay", "Time between attacks", "s", .Number, 0.01, 30, STRUCK + THROWN},
	.Automatic   = {"automatic", "Repeats while held", "", .Switch, 0, 1, STRUCK},
	.Clip        = {"clip", "Magazine", "rounds", .Whole, 1, 1000, {.Gun}},
	.Reserve     = {"reserve", "Spare ammo", "rounds", .Whole, 0, 9999, {.Gun} + THROWN},
	.Reload      = {"reload", "Reload time", "s", .Number, 0, 60, {.Gun}},
	.One_By_One  = {"one-by-one", "Loads one at a time", "", .Switch, 0, 1, {.Gun}},
	.Deploy      = {"deploy", "Draw time", "s", .Number, 0, 30, STRUCK + THROWN},
	.Range       = {"range", "Reach", "in", .Number, 1, 100000, STRUCK},
	.Radius      = {"radius", "Hit thickness", "in", .Number, 0, 100, STRUCK},
	.Force       = {"force", "Push", "", .Number, 0, 1000000, STRUCK + {.Explode}},
	.Spread_Wide = {"spread-wide", "Spread, sideways", "°", .Number, 0, 90, {.Gun}},
	.Spread_Tall = {"spread-tall", "Spread, up and down", "°", .Number, 0, 90, {.Gun}},
	.Bloom       = {"bloom", "Added spread while firing", "°", .Number, 0, 90, {.Gun}},
	.Recovery    = {"recovery", "Spread settles in", "s", .Number, 0, 30, {.Gun}},
	.Miss_Delay  = {"miss-delay", "Time after a miss", "s", .Number, 0.01, 30, {.Melee}},
	.Heavy_Damage = {"heavy-damage", "Heavy attack damage", "", .Number, 0, 10000, {.Melee}},
	.Heavy_Delay = {"heavy-delay", "Time after a heavy attack", "s", .Number, 0.01, 30, {.Melee}},
	.Block       = {"block", "Damage blocked", "%", .Number, 0, 100, {.Melee}},
	.Fuse        = {"fuse", "Fuse, 0 on impact", "s", .Number, 0, 60, {.Explode}},
	.Blast       = {"blast-radius", "Reach of the blast", "in", .Number, 1, 5000, {.Explode, .Burn}},
	.Speed       = {"throw-speed", "Throwing speed", "in/s", .Number, 50, 5000, THROWN},
	.Bounce      = {"bounce", "Bounce", "%", .Number, 0, 100, {.Explode}},
	.Burn_Time   = {"burn-time", "Burns for", "s", .Number, 0.5, 120, {.Burn}},
}

// Whether a type has a stat sheet: guns, melee weapons and what is thrown. An
// item (a medkit, a radio) does what its game says, which no stat here is.
stats_apply :: proc(t: Weapon_Type) -> bool {
	return t != .Item
}

stat_applies :: proc(t: Weapon_Type, throw: Throw_Kind, stat: Weapon_Stat) -> bool {
	sheet := Stat_For.Gun
	switch {
	case !stats_apply(t):
		return false
	case t == .Melee:
		sheet = .Melee
	case t == .Unarmed:
		sheet = .Fists
	case t == .Throwable:
		sheet = throw == .Explode ? .Explode : throw == .Burn ? .Burn : .Stick
	}
	return sheet in STATS[stat].on
}

// The stat's name on a type's sheet, and its unit.
stat_label :: proc(t: Weapon_Type, throw: Throw_Kind, stat: Weapon_Stat) -> (label, unit: string) {
	info := STATS[stat]
	if t == .Throwable {
		#partial switch stat {
		case .Reserve: return "How many", ""
		case .Delay: return "Time between throws", info.unit
		case .Damage: return throw == .Burn ? "Damage a second" : info.label, info.unit
		}
	}
	return info.label, info.unit
}

// The numbers s&box's own weapon of the type has: the UP-45, the Ironwood
// .357, the MP5, the M4A1, the Spaghelli M4, the M700, the recoilless rifle
// (its rocket's damage), the crowbar, the hand grenade and the fists. What
// burns or sticks has no weapon there to follow.
stats_stock :: proc(t: Weapon_Type, throw := Throw_Kind.Explode) -> Weapon_Stats {
	s := Weapon_Stats {
		.Damage      = 16,
		.Pellets     = 1,
		.Delay       = 0.1,
		.Automatic   = 1,
		.Clip        = 30,
		.Reserve     = 150,
		.Reload      = 2,
		.One_By_One  = 0,
		.Deploy      = 0.2,
		.Range       = 4096,
		.Radius      = 1,
		.Force       = 300,
		.Spread_Wide = 0.2,
		.Spread_Tall = 0.2,
		.Bloom       = 1.5,
		.Recovery    = 0.2,
		.Miss_Delay  = 0.4,
		.Heavy_Damage = 0,
		.Heavy_Delay = 1,
		.Block       = 0,
		.Fuse        = 3,
		.Blast       = 256,
		.Speed       = 1200,
		.Bounce      = 30,
		.Burn_Time   = 8,
	}
	switch t {
	case .Pistol:
		s[.Damage], s[.Automatic], s[.Clip], s[.Reserve], s[.Reload] = 12, 0, 17, 60, 1.5
		s[.Spread_Wide], s[.Spread_Tall], s[.Bloom] = 0.5, 0.25, 3
	case .Revolver:
		s[.Damage], s[.Delay], s[.Automatic], s[.Clip], s[.Reserve], s[.Reload], s[.Force] = 35, 0.3, 0, 6, 36, 3, 500
		s[.Spread_Wide], s[.Spread_Tall], s[.Bloom] = 0.5, 0.25, 3
	case .Smg:
		s[.Damage], s[.Delay], s[.Reserve], s[.Reload] = 12, 0.09, 90, 1.8
	case .Shotgun:
		s[.Damage], s[.Pellets], s[.Delay], s[.Automatic], s[.Clip], s[.Reserve], s[.Reload], s[.One_By_One] = 8, 8, 0.35, 0, 6, 18, 0.5, 1
		s[.Range], s[.Force], s[.Spread_Wide], s[.Spread_Tall], s[.Bloom], s[.Recovery] = 2048, 500, 3, 3, 2, 0.8
	case .Sniper:
		s[.Damage], s[.Delay], s[.Automatic], s[.Clip], s[.Reserve], s[.Reload] = 100, 1.2, 0, 5, 10, 2.5
		s[.Range], s[.Force], s[.Spread_Wide], s[.Spread_Tall], s[.Bloom], s[.Recovery] = 8192, 750, 0.1, 0.1, 1, 0.5
	case .Launcher:
		s[.Damage], s[.Delay], s[.Automatic], s[.Clip], s[.Reserve], s[.Reload], s[.Deploy], s[.Force] = 150, 0.5, 0, 1, 2, 2.2, 0.275, 3000
	case .Melee:
		s[.Damage], s[.Delay], s[.Range], s[.Radius], s[.Force] = 12, 0.4, 128, 10, 1000
		// The crowbar has neither a heavy attack nor a block: a heavy one
		// does two and a half times the damage and takes that much longer.
		s[.Miss_Delay], s[.Heavy_Damage], s[.Heavy_Delay], s[.Block] = 0.4, 30, 1, 60
	case .Unarmed:
		s[.Damage], s[.Delay], s[.Automatic], s[.Range], s[.Radius], s[.Force], s[.Deploy] = 12, 0.4, 0, 64, 10, 500, 0.3
	case .Throwable:
		s[.Damage], s[.Delay], s[.Automatic], s[.Reserve], s[.Deploy] = 125, 1, 0, 5, 0.45
		if throw == .Burn {
			s[.Damage], s[.Blast], s[.Speed] = 25, 130, 1000
		} else if throw == .Stick {
			s[.Damage], s[.Speed], s[.Delay] = 60, 1800, 0.7
		}
	case .Rifle, .Item, .Custom:
	}
	if !is_firearm(t) {
		s[.Spread_Wide], s[.Spread_Tall], s[.Bloom], s[.Recovery] = 0, 0, 0, 0
	}
	return s
}

// The s&box weapon stats_stock takes a type's numbers from.
stats_stock_name :: proc(t: Weapon_Type) -> string {
	switch t {
	case .Pistol: return "UP-45 pistol"
	case .Revolver: return ".357 revolver"
	case .Smg: return "MP5"
	case .Shotgun: return "Spaghelli M4 shotgun"
	case .Sniper: return "M700 sniper rifle"
	case .Launcher: return "recoilless rifle"
	case .Melee: return "crowbar"
	case .Unarmed: return "fists"
	case .Throwable: return "hand grenade"
	case .Rifle, .Item, .Custom:
	}
	return "M4A1 rifle"
}

// A setup's stats: the stock ones of its type with those set by hand.
setup_stats :: proc(s: ^Weapon_Setup) -> Weapon_Stats {
	out := stats_stock(s.type, s.throw_kind)
	for stat in s.stats_set {
		out[stat] = s.stats[stat]
	}
	// A heavy attack grows with the damage until it is given its own.
	if s.type == .Melee && .Heavy_Damage not_in s.stats_set {
		out[.Heavy_Damage] = out[.Damage] * 2.5
	}
	return out
}

stat_set :: proc(s: ^Weapon_Setup, stat: Weapon_Stat, value: f32) {
	s.stats[stat] = stat_clean(stat, value)
	s.stats_set += {stat}
}

// A value within what the stat takes, whole where it counts something.
stat_clean :: proc(stat: Weapon_Stat, value: f32) -> f32 {
	info := STATS[stat]
	v := clamp(value, info.low, info.high)
	return info.kind == .Number ? v : math.round(v)
}

stat_from_key :: proc(key: string) -> (Weapon_Stat, bool) {
	for info, stat in STATS {
		if strings.equal_fold(info.key, key) {
			return stat, true
		}
	}
	return .Damage, false
}

// "damage=20,automatic=off": stats by hand, as the command line takes them.
stats_parse :: proc(text: string) -> (values: Weapon_Stats, set: bit_set[Weapon_Stat], error: string) {
	for part in strings.split(text, ",", context.temp_allocator) {
		at := strings.index_byte(part, '=')
		if at < 0 {
			return {}, {}, fmt.tprintf("'%s' is not a stat and its value, such as damage=20", strings.trim_space(part))
		}
		key, given := strings.trim_space(part[:at]), strings.trim_space(part[at + 1:])
		stat, known := stat_from_key(key)
		if !known {
			names := make([dynamic]string, context.temp_allocator)
			for info in STATS {
				append(&names, info.key)
			}
			return {}, {}, fmt.tprintf("unknown stat '%s' (%s)", key, strings.join(names[:], ", ", context.temp_allocator))
		}
		info := STATS[stat]
		v, ok := strconv.parse_f32(given)
		if info.kind == .Switch {
			switch strings.to_lower(given, context.temp_allocator) {
			case "on", "yes", "true":
				v, ok = 1, true
			case "off", "no", "false":
				v, ok = 0, true
			}
		}
		if !ok || v < info.low || v > info.high {
			return {}, {}, info.kind == .Switch ? fmt.tprintf("%s is on or off, not '%s'", info.key, given) : fmt.tprintf("%s is a number from %v to %v, not '%s'", info.key, info.low, info.high, given)
		}
		values[stat] = stat_clean(stat, v)
		set += {stat}
	}
	return
}

// What a sheet comes to: attacks a minute, damage a second while attacking,
// and the time and attacks to bring down a target with `health` when every
// bullet lands.
Stats_Summary :: struct {
	per_minute, per_second: f32,
	attacks:                int,
	seconds:                f32,
}

stats_summary :: proc(t: Weapon_Type, s: Weapon_Stats, health: f32 = 100) -> (out: Stats_Summary) {
	hit := s[.Damage] * (is_firearm(t) ? s[.Pellets] : 1)
	out.per_minute = 60 / s[.Delay]
	out.per_second = hit / s[.Delay]
	if hit <= 0 {
		return
	}
	out.attacks = int(math.ceil(health / hit - 1e-4))
	out.seconds = f32(out.attacks - 1) * s[.Delay]
	if is_firearm(t) {
		// A magazine too small for it is reloaded on the way.
		clip := max(int(s[.Clip]), 1)
		reloads := (out.attacks - 1) / clip
		per := s[.One_By_One] > 0 ? s[.Reload] * s[.Clip] : s[.Reload]
		out.seconds += f32(reloads) * max(per - s[.Delay], 0)
	}
	return
}
