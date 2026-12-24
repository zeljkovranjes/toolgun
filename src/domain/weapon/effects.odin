package weapon

import "core:strings"

// What is seen when a weapon goes off: s&box's own effect, none, or a prefab
// of the project's.
Effect_Kind :: enum u8 {
	// At a gun's muzzle, and the casing thrown from its side.
	Flash,
	Shell,
	// Where a thrown weapon goes off.
	Blast,
}

Effect_Use :: enum u8 {
	Standard,
	Off,
	Own,
}

Effect :: struct {
	use:    Effect_Use,
	// A path under Assets, or a file in the project.
	prefab: string,
}

EFFECT_KEYS := [Effect_Kind][2]string {
	.Flash = {"flash", "Muzzle flash"},
	.Shell = {"shells", "Ejected shells"},
	.Blast = {"blast", "Explosion"},
}

effect_applies :: proc(s: ^Weapon_Setup, kind: Effect_Kind) -> bool {
	return kind == .Blast ? s.type == .Throwable && s.throw_kind != .Stick : is_firearm(s.type)
}

effect_parse :: proc(text: string) -> (effect: Effect, ok: bool) {
	switch strings.to_lower(text, context.temp_allocator) {
	case "standard", "auto":
		return {}, true
	case "off":
		return {use = .Off}, true
	}
	return {.Own, text}, strings.has_suffix(strings.to_lower(text, context.temp_allocator), ".prefab")
}

// Where the casings leave the gun, set by hand in its canonical space, on
// the bone that carries the rest of it.
eject_set :: proc(s: ^Weapon_Setup, a: ^Weapon_Analysis, at: Vec3) {
	root := a.asset.skeleton.bones[a.root_bone].name
	model := XForm{at, EJECT_ROTATION}
	s.eject = point_setup(a, {bone = root, local = to_local(a.asset.skeleton.rest_world[a.root_bone], model), model = model, confidence = 1, manual = true})
}

// How long after a shot its casing comes out: as the clip works the pump or
// the bolt by hand, and at once on a gun that does it by itself.
shell_delay :: proc(t: Weapon_Type, events: []Weapon_Event, fire_seconds: f32) -> f32 {
	if t != .Shotgun && t != .Sniper {
		return 0
	}
	for e in events {
		if e.role == .Fire && e.kind == .ShellEject {
			delay := e.time * fire_seconds
			return delay < 0.06 ? 0 : delay
		}
	}
	return 0
}
