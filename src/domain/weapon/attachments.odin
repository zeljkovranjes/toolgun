package weapon

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

// What is fitted to a gun: sights, muzzle devices, grips, lights and
// magazines, toolgun's own or the user's models. Each goes on a place found
// on the gun's surface, moves with the part it is on, changes the gun's
// stats while it is fitted, and is fitted and taken off in the game.

Attach_Slot :: enum u8 {
	Sight,
	Muzzle,
	Underbarrel,
	Side,
	Magazine,
}

Attach_Slot_Info :: struct {
	key, label: string,
	// The gun model's attachment the slot's parts hang from.
	point:      string,
}

ATTACH_SLOTS := [Attach_Slot]Attach_Slot_Info {
	.Sight       = {"sight", "Sight", "at_sight"},
	.Muzzle      = {"muzzle", "Muzzle", "at_muzzle"},
	.Underbarrel = {"underbarrel", "Under the barrel", "at_underbarrel"},
	.Side        = {"side", "Side", "at_side"},
	.Magazine    = {"magazine", "Magazine", "at_magazine"},
}

// What an attachment does besides its stats.
Attach_Effect :: enum u8 {
	None,
	// Looked through while aiming, with a dot or a cross in the middle.
	Dot,
	Cross,
	// No muzzle flash.
	Silencer,
	Laser,
	Flashlight,
}

ATTACH_EFFECTS := [Attach_Effect][2]string {
	.None       = {"none", "None"},
	.Dot        = {"dot", "Red dot"},
	.Cross      = {"cross", "Crosshair"},
	.Silencer   = {"silencer", "Hides the flash"},
	.Laser      = {"laser", "Laser"},
	.Flashlight = {"flashlight", "Flashlight"},
}

// How a sight is looked through: its picture over the whole screen, or
// magnified inside its own lens with the gun still in view.
Scope_View :: enum u8 {
	Screen,
	Lens,
}

SCOPE_VIEWS := [Scope_View][2]string {
	.Screen = {"screen", "Full screen"},
	.Lens   = {"lens", "In the lens"},
}

// How an attachment changes the gun: percent more or less of a stat, but for
// the zoom of a sight, which is times.
Attach_Stat :: enum u8 {
	Zoom,
	Damage,
	Range,
	Spread,
	Bloom,
	Delay,
	Clip,
	Reload,
	Deploy,
}

ATTACH_STATS := [Attach_Stat]Stat_Info {
	.Zoom   = {"zoom", "Zoom", "x", .Number, 1, 20, {.Gun}},
	.Damage = {"damage", "Damage", "%", .Number, -100, 1000, {.Gun}},
	.Range  = {"range", "Reach", "%", .Number, -100, 1000, {.Gun}},
	.Spread = {"spread", "Spread", "%", .Number, -100, 1000, {.Gun}},
	.Bloom  = {"bloom", "Added spread while firing", "%", .Number, -100, 1000, {.Gun}},
	.Delay  = {"delay", "Time between attacks", "%", .Number, -90, 1000, {.Gun}},
	.Clip   = {"clip", "Magazine", "%", .Number, -100, 1000, {.Gun}},
	.Reload = {"reload", "Reload time", "%", .Number, -90, 1000, {.Gun}},
	.Deploy = {"deploy", "Draw time", "%", .Number, -90, 1000, {.Gun}},
}

Attachment :: struct {
	name:         string,
	// A ready-made part's key (ATTACH_MADE), or a model file.
	source:       string,
	slot:         Attach_Slot,
	effect:       Attach_Effect,
	// On the gun when it is picked up; the rest can be fitted in the game.
	fitted:       bool,
	// Moved and turned on its place by hand (inches; pitch, yaw, roll).
	offset:       Vec3,
	angles:       Vec3,
	// Its size against the automatic one.
	scale:        f32,
	// The laser's or lamp's colour, 0 to 1.
	color:        Vec3,
	// How far over the middle of the sight the eye looks (inches).
	aim:          f32,
	view:         Scope_View,
	// The lens moved from where it was found (inches, on the model), and
	// its width, 0 as found.
	lens_move:    Vec3,
	lens_size:    f32,
	// A model file for the glass in place of the round one, and its look.
	lens_file:    string,
	look:         Lens_Look,
	night:        Night_Vision,
	// A sound file heard for the gun's shots while it is on, "" for the
	// gun's own.
	sound:        string,
	stats:        [Attach_Stat]f32,
}

// ---- ready-made parts -----------------------------------------------------------------------------

Attach_Made :: struct {
	key:    string,
	part:   Attachment,
}

@(private = "file")
RED :: Vec3{1, 0.06, 0.04}
@(private = "file")
WHITE :: Vec3{1, 0.96, 0.88}

ATTACH_MADE := [?]Attach_Made {
	{"red-dot", {name = "Red dot sight", slot = .Sight, effect = .Dot, scale = 1, color = RED, stats = #partial [Attach_Stat]f32{.Zoom = 1.25, .Spread = -10}}},
	{"scope", {name = "Scope", slot = .Sight, effect = .Cross, scale = 1, color = RED, stats = #partial [Attach_Stat]f32{.Zoom = 4, .Spread = -40, .Deploy = 25}}},
	{"silencer", {name = "Silencer", slot = .Muzzle, effect = .Silencer, scale = 1, color = WHITE, stats = #partial [Attach_Stat]f32{.Zoom = 1, .Damage = -10, .Range = -10, .Bloom = -15}}},
	{"muzzle-brake", {name = "Muzzle brake", slot = .Muzzle, scale = 1, color = WHITE, stats = #partial [Attach_Stat]f32{.Zoom = 1, .Bloom = -35, .Spread = 10}}},
	{"foregrip", {name = "Foregrip", slot = .Underbarrel, scale = 1, color = WHITE, stats = #partial [Attach_Stat]f32{.Zoom = 1, .Bloom = -25, .Spread = -10, .Deploy = 10}}},
	{"laser", {name = "Laser", slot = .Side, effect = .Laser, scale = 1, color = RED, stats = #partial [Attach_Stat]f32{.Zoom = 1, .Spread = -30}}},
	{"flashlight", {name = "Flashlight", slot = .Side, effect = .Flashlight, scale = 1, color = WHITE, stats = #partial [Attach_Stat]f32{.Zoom = 1}}},
	{"extended-mag", {name = "Extended magazine", slot = .Magazine, scale = 1, color = WHITE, stats = #partial [Attach_Stat]f32{.Zoom = 1, .Clip = 50, .Reload = 15}}},
}

attach_made :: proc(key: string) -> (part: Attachment, ok: bool) {
	for m in ATTACH_MADE {
		if strings.equal_fold(m.key, key) {
			part = m.part
			part.source = m.key
			part.look, part.night = LENS_LOOK, night_style(.Off)
			return part, true
		}
	}
	return
}

// An attachment of a model file, its slot and what it does from its name.
attach_from_file :: proc(path: string, allocator := context.allocator) -> Attachment {
	name := file_name_of(path)
	if dot := strings.last_index_byte(name, '.'); dot > 0 {
		name = name[:dot]
	}
	lower := strings.to_lower(name, context.temp_allocator)
	has :: proc(name: string, words: ..string) -> bool {
		for w in words {
			if strings.contains(name, w) {
				return true
			}
		}
		return false
	}
	like := "red-dot"
	switch {
	case has(lower, "silenc", "suppress"): like = "silencer"
	case has(lower, "muzzle", "brake", "compens", "flashhider", "flash_hider"): like = "muzzle-brake"
	case has(lower, "flashlight", "torch", "lamp", "light"): like = "flashlight"
	case has(lower, "laser", "peq"): like = "laser"
	case has(lower, "grip", "bipod", "foregrip"): like = "foregrip"
	case has(lower, "magazine", "drum", "clip", "mag_", "_mag") || lower == "mag": like = "extended-mag"
	case has(lower, "scope", "acog", "optic"): like = "scope"
	}
	part, _ := attach_made(like)
	part.source = strings.clone(path, allocator)
	pretty, _ := strings.replace_all(name, "_", " ", allocator)
	part.name = pretty
	return part
}

attach_slot_from_key :: proc(key: string) -> (Attach_Slot, bool) {
	for info, slot in ATTACH_SLOTS {
		if strings.equal_fold(info.key, key) {
			return slot, true
		}
	}
	return .Sight, false
}

attach_effect_from_key :: proc(key: string) -> (Attach_Effect, bool) {
	for names, effect in ATTACH_EFFECTS {
		if strings.equal_fold(names[0], key) {
			return effect, true
		}
	}
	return .None, false
}

// Which effects make sense on a slot.
attach_effect_fits :: proc(slot: Attach_Slot, effect: Attach_Effect) -> bool {
	switch effect {
	case .None: return true
	case .Dot, .Cross: return slot == .Sight
	case .Silencer: return slot == .Muzzle
	case .Laser, .Flashlight: return slot == .Side || slot == .Underbarrel
	}
	return false
}

// "red-dot,silencer,parts/Holo.glb:sight,laser:off": attachments as the
// command line takes them; a slot after a colon, and :off for one that is
// not on the gun when it is picked up. A new one is fitted when it is the
// first of its slot.
attachments_parse :: proc(text: string, allocator := context.allocator) -> (list: [dynamic]Attachment, error: string) {
	list = make([dynamic]Attachment, allocator)
	taken: bit_set[Attach_Slot]
	for piece in strings.split(text, ",", context.temp_allocator) {
		one := strings.trim_space(piece)
		if one == "" {
			continue
		}
		off := false
		slot: Maybe(Attach_Slot)
		for {
			at := strings.last_index_byte(one, ':')
			// A drive's colon is no slot's.
			if at <= 1 {
				break
			}
			tail := strings.trim_space(one[at + 1:])
			if strings.equal_fold(tail, "off") {
				off = true
			} else if s, known := attach_slot_from_key(tail); known {
				slot = s
			} else {
				break
			}
			one = strings.trim_space(one[:at])
		}
		part, made := attach_made(one)
		if !made {
			if !attach_model_fits(one) {
				names := make([dynamic]string, context.temp_allocator)
				for m in ATTACH_MADE {
					append(&names, m.key)
				}
				return list, fmt.tprintf("'%s' is neither a model file (FBX, GLB, glTF or VMDL) nor one of %s", one, strings.join(names[:], ", ", context.temp_allocator))
			}
			part = attach_from_file(one, allocator)
		}
		if s, given := slot.?; given && s != part.slot {
			part.slot = s
			if !attach_effect_fits(s, part.effect) {
				part.effect = .None
			}
		}
		part.fitted = !off && part.slot not_in taken
		if part.fitted {
			taken += {part.slot}
		}
		append(&list, part)
	}
	return
}

attach_model_fits :: proc(path: string) -> bool {
	switch extension_of(path, context.temp_allocator) {
	case ".fbx", ".glb", ".gltf", ".vmdl": return true
	}
	return false
}

attach_picture_fits :: proc(path: string) -> bool {
	switch extension_of(path, context.temp_allocator) {
	case ".png", ".jpg", ".jpeg": return true
	}
	return false
}

// The files a shot's sound can be: what s&box imports and the Test view plays.
ATTACH_SOUNDS := [?]string{".wav", ".mp3", ".ogg", ".flac"}

attach_sound_fits :: proc(path: string) -> bool {
	ext := extension_of(path, context.temp_allocator)
	for known in ATTACH_SOUNDS {
		if ext == known {
			return true
		}
	}
	return false
}

// The sound of a shot with these attachments on: the muzzle's before the
// others', "" for the gun's own; and how loud it is.
attach_shot_sound :: proc(list: []Attachment, on: Attach_On) -> (sound: string, volume: f32) {
	if i := on[.Muzzle]; i >= 0 && i < len(list) && list[i].sound != "" {
		volume, _ = attach_loudness(list[i].effect)
		return list[i].sound, volume
	}
	for i in on {
		if i >= 0 && i < len(list) && list[i].sound != "" {
			volume, _ = attach_loudness(list[i].effect)
			return list[i].sound, volume
		}
	}
	return "", 1
}

// How loud a part's shot sound is and how far off it is heard (inches). A
// silencer's is about a third of a loud gun's, and carries as much less far.
attach_loudness :: proc(effect: Attach_Effect) -> (volume, distance: f32) {
	if effect == .Silencer {
		return 0.35, 1200
	}
	return 1, 4096
}

// A text's parts between separators, but for those inside double quotes.
@(private)
split_quoted :: proc(text: string, separator: u8) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	quoted := false
	from := 0
	for i in 0 ..< len(text) {
		switch {
		case text[i] == '"':
			quoted = !quoted
		case text[i] == separator && !quoted:
			append(&out, text[from:i])
			from = i + 1
		}
	}
	append(&out, text[from:])
	return out[:]
}

// "scope:zoom=6;laser:x=1,color=0 1 0;silencer:sound=quiet.wav": settings of attachments, by their
// name or ready-made key. A sound's path with a comma or semicolon in it
// stands in double quotes; "none" takes a sound away.
attachments_set :: proc(list: []Attachment, text: string, allocator := context.allocator) -> (error: string) {
	for piece in split_quoted(text, ';') {
		one := strings.trim_space(piece)
		if one == "" {
			continue
		}
		at := strings.index_byte(one, ':')
		if at < 0 {
			return fmt.tprintf("'%s' is not an attachment and its settings, such as scope:zoom=6", one)
		}
		name := strings.trim_space(one[:at])
		part: ^Attachment
		for &a in list {
			if strings.equal_fold(a.name, name) || strings.equal_fold(a.source, name) || strings.equal_fold(file_name_of(a.source), name) {
				part = &a
				break
			}
		}
		if part == nil {
			return fmt.tprintf("the weapon has no attachment '%s'", name)
		}
		for setting in split_quoted(one[at + 1:], ',') {
			key, _, given := strings.partition(strings.trim_space(setting), "=")
			key, given = strings.trim_space(key), strings.trim_space(given)
			if key == "effect" {
				effect, known := attach_effect_from_key(given)
				if !known || !attach_effect_fits(part.slot, effect) {
					return fmt.tprintf("'%s' is no effect of a part on the %s", given, ATTACH_SLOTS[part.slot].key)
				}
				part.effect = effect
				continue
			}
			if key == "scope" {
				if given != SCOPE_VIEWS[.Screen][0] && given != SCOPE_VIEWS[.Lens][0] {
					return fmt.tprintf("scope is screen or lens, not '%s'", given)
				}
				if part.slot != .Sight {
					return fmt.tprintf("only a sight is looked through, and '%s' is not one", part.name)
				}
				part.view = given == SCOPE_VIEWS[.Lens][0] ? .Lens : .Screen
				continue
			}
			if key == "sound" {
				path := strings.trim(given, "\"")
				if path == "" || path == "none" {
					part.sound = ""
					continue
				}
				if !attach_sound_fits(path) {
					return fmt.tprintf("'%s' is not a sound file (WAV, MP3, OGG or FLAC)", path)
				}
				part.sound = strings.clone(path, allocator)
				continue
			}
			if key == "night" {
				path := strings.trim(given, "\"")
				if attach_picture_fits(path) {
					part.night = night_style(.Image)
					part.night.image = strings.clone(path, allocator)
					continue
				}
				known := false
				for names, style in NIGHT_STYLES {
					if style != .Image && names[0] == path {
						part.night, known = night_style(style), true
					}
				}
				if !known {
					return fmt.tprintf("'%s' is no night vision: off, green, white, amber, own, or an image file of a ramp from dark to bright (PNG or JPEG)", path)
				}
				continue
			}
			if key == "color" || key == "tint" || key == "night-color" {
				rgb := strings.fields(given, context.temp_allocator)
				color: Vec3
				good := len(rgb) == 3
				for c, i in rgb {
					if !good {
						break
					}
					v, ok := strconv.parse_f32(c)
					good = ok && v >= 0 && v <= 1
					color[i] = v
				}
				if !good {
					return fmt.tprintf("%s is red, green and blue from 0 to 1, such as %s=0 1 0", key, key)
				}
				switch key {
				case "color": part.color = color
				case "tint": part.look.tint = color
				case: part.night.color = color
				}
				continue
			}
			if key == "reticle" {
				path := strings.trim(given, "\"")
				if attach_picture_fits(path) {
					part.look.reticle, part.look.image = .Image, strings.clone(path, allocator)
					continue
				}
				known := false
				for names, style in RETICLES {
					if style != .Image && names[0] == path {
						part.look.reticle, part.look.image, known = style, "", true
					}
				}
				if !known {
					return fmt.tprintf("'%s' is no reticle: standard, dot, cross, mil-dots, circle, chevron, or an image file (PNG or JPEG)", path)
				}
				continue
			}
			if key == "lens" {
				path := strings.trim(given, "\"")
				if path == "" || path == "none" {
					part.lens_file = ""
					continue
				}
				if !attach_model_fits(path) {
					return fmt.tprintf("'%s' is not a lens model (FBX, GLB, glTF or VMDL)", path)
				}
				part.lens_file = strings.clone(path, allocator)
				continue
			}
			v, ok := strconv.parse_f32(given)
			if !ok {
				return fmt.tprintf("'%s' is not a number for %s", given, key)
			}
			switch key {
			case "x": part.offset.x = v
			case "y": part.offset.y = v
			case "z": part.offset.z = v
			case "pitch": part.angles.x = v
			case "yaw": part.angles.y = v
			case "roll": part.angles.z = v
			case "scale": part.scale = clamp(v, 0.01, 100)
			case "aim": part.aim = v
			case "lens-x": part.lens_move.x = v
			case "lens-y": part.lens_move.y = v
			case "lens-z": part.lens_move.z = v
			case "lens-size": part.lens_size = clamp(v, 0, 20)
			case "reticle-size": part.look.size = clamp(v, 0.05, 20)
			case "reticle-line": part.look.line = clamp(v, 0.1, 20)
			case "rim": part.look.rim = clamp(v, 0, 2)
			case "night-brightness": part.night.brightness = clamp(v, 0, 1000)
			case "night-contrast": part.night.contrast = clamp(v, 0, 5)
			case "night-grain": part.night.grain = clamp(v, 0, 1)
			case:
				found := false
				for info, stat in ATTACH_STATS {
					if strings.equal_fold(info.key, key) {
						if v < info.low || v > info.high {
							return fmt.tprintf("%s is from %v to %v, not %s", info.key, info.low, info.high, given)
						}
						part.stats[stat], found = v, true
					}
				}
				if !found {
					return fmt.tprintf("'%s' is no setting of an attachment (x, y, z, pitch, yaw, roll, scale, aim, color, effect, scope, lens-x, lens-y, lens-z, lens-size, lens, reticle, reticle-size, reticle-line, rim, tint, night, night-color, night-brightness, night-contrast, night-grain, sound, or a stat)", key)
				}
			}
		}
	}
	return ""
}

// Which attachment is in each place, -1 for none.
Attach_On :: [Attach_Slot]int

ATTACH_NONE :: Attach_On{.Sight = -1, .Muzzle = -1, .Underbarrel = -1, .Side = -1, .Magazine = -1}

// What is on the gun when it is picked up.
attach_fitted :: proc(list: []Attachment) -> (on: Attach_On) {
	on = ATTACH_NONE
	for part, i in list {
		if part.fitted && on[part.slot] < 0 {
			on[part.slot] = i
		}
	}
	return
}

// The place's next attachment after the one on it, and none after the last.
attach_next :: proc(list: []Attachment, on: ^Attach_On, slot: Attach_Slot) {
	for i in on[slot] + 1 ..< len(list) {
		if list[i].slot == slot {
			on[slot] = i
			return
		}
	}
	on[slot] = -1
}

// The spread left while a gun is aimed, and its zoom with no sight on it.
AIM_SPREAD :: f32(0.4)
AIM_ZOOM :: f32(1.15)

// A gun's stats with some of its attachments on.
attached_stats :: proc(s: Weapon_Stats, list: []Attachment, on: Attach_On) -> Weapon_Stats {
	out := s
	for i in on {
		if i < 0 || i >= len(list) {
			continue
		}
		part := list[i]
		by :: proc(part: Attachment, stat: Attach_Stat) -> f32 {return 1 + part.stats[stat] / 100}
		out[.Damage] *= by(part, .Damage)
		out[.Range] *= by(part, .Range)
		out[.Spread_Wide] *= by(part, .Spread)
		out[.Spread_Tall] *= by(part, .Spread)
		out[.Bloom] *= by(part, .Bloom)
		out[.Delay] *= by(part, .Delay)
		out[.Clip] *= by(part, .Clip)
		out[.Reload] *= by(part, .Reload)
		out[.Deploy] *= by(part, .Deploy)
	}
	out[.Clip] = max(1, math.round(out[.Clip]))
	out[.Delay] = max(0.01, out[.Delay])
	return out
}

// ---- where they go --------------------------------------------------------------------------------

// A place on the gun, in its space: X ahead, Y left, Z up. Its bone moves it.
Attach_Mount :: struct {
	at:     Vec3,
	// How it leans, as a slanted magazine does.
	rot:    Quat,
	bone:   string,
	slot:   Attach_Slot,
	reason: string,
	// How wide and deep the gun is there, for what is made to fit it.
	size:   Vec3,
	found:  bool,
}

Attach_Mounts :: [Attach_Slot]Attach_Mount

@(private = "file")
bone_of_triangle :: proc(a: ^Weapon_Analysis, triangle: int) -> string {
	mesh := &a.asset.mesh
	b := int(mesh.vertex_bone[mesh.indices[triangle * 3]])
	return b >= 0 && b < len(a.asset.skeleton.bones) ? a.asset.skeleton.bones[b].name : ""
}

// The five places on a gun.
attach_mounts :: proc(a: ^Weapon_Analysis, setup: ^Weapon_Setup) -> (mounts: Attach_Mounts) {
	// What leans from one height to another, about Y.
	lean :: proc(low, high: Vec3) -> Quat {
		d := high - low
		return d.z > 0.2 ? axis_angle(UNIT_Y, clamp(math.atan2(d.x, d.z), -0.7, 0.7)) : QUAT_IDENTITY
	}
	if !is_firearm(setup.type) || len(a.weapon_triangles) == 0 {
		return
	}
	bvh := weapon_bvh(a)
	box := a.weapon_bounds
	size := b_size(box)
	muzzle := a.bore_end
	muzzle_bone := ""
	if m, ok := setup.muzzle.?; ok {
		muzzle, muzzle_bone = m.canonical, m.bone
	}
	trigger := setup.primary.contact + {2.5, 0, 1}
	if part := analysis_part(a, .Trigger); part != nil {
		trigger = part.center
	}
	small := setup.type == .Pistol || setup.type == .Revolver
	mounts[.Muzzle] = {at = muzzle, bone = muzzle_bone, reason = "the muzzle", size = {0, max(a.bore_diameter, 0.4), max(a.bore_diameter, 0.4)}, found = true}

	// The sight: on the top of the gun, over the trigger or a little ahead
	// (behind it, on a pistol's slide), where the top is highest and flat for
	// the length of a sight, and nothing ahead stands in its view.
	{
		STEP :: f32(0.25)
		// The gun's top along its length, from a sight's window's height
		// under the highest thing further on; a thin front sight is seen past.
		tops := make([]f32, int(max(box.max.x - box.min.x, 0) / STEP) + 2, context.temp_allocator)
		for &top, i in tops {
			top = F32_MAX
			for y in ([3]f32{-0.3, 0, 0.3}) {
				hit, ok := bvh_raycast(bvh, {box.min.x + f32(i) * STEP, muzzle.y + y, box.max.z + 5}, -UNIT_Z, size.z + 10)
				top = min(top, ok ? hit.point.z : box.min.z)
			}
		}
		#reverse for &top, i in tops {
			if i + 1 < len(tops) {
				top = max(top, tops[i + 1])
			}
		}
		half: f32 = small ? 0.6 : 1.1
		from, to := small ? trigger.x - 3.5 : trigger.x - 1.5, small ? trigger.x + 0.5 : trigger.x + 9
		best := -F32_MAX
		for x := from; x <= to; x += STEP {
			low, high := F32_MAX, -F32_MAX
			tri := -1
			for off := -half; off <= half; off += STEP {
				if hit, ok := bvh_raycast(bvh, {x + off, muzzle.y, box.max.z + 5}, -UNIT_Z, size.z + 10); ok {
					low, high = min(low, hit.point.z), max(high, hit.point.z)
					if hit.point.z == high {
						tri = hit.triangle
					}
				} else {
					low = -F32_MAX
				}
			}
			if tri < 0 || low <= -F32_MAX {
				continue
			}
			want := small ? trigger.x - 1.5 : trigger.x + 1.5
			score := (high - box.min.z) / max(size.z, 0.1) * 2 - (high - low) * 2.5 - abs(x - want) * 0.12
			ahead := clamp(int((x + half - box.min.x) / STEP) + 1, 0, len(tops) - 1)
			score -= max(0, tops[ahead] - high - 0.5) * 4
			if score > best {
				best = score
				mounts[.Sight] = {at = {x, muzzle.y, high}, bone = bone_of_triangle(a, tri), reason = "the flattest stretch of the top", size = {half * 2, 1, 0}, found = true}
			}
		}
	}
	// Under and beside the barrel: ahead of the hand that holds the gun
	// there, short of the muzzle.
	ahead := small ? (trigger.x + muzzle.x) * 0.5 : trigger.x + (muzzle.x - trigger.x) * 0.55
	if sup, has := setup.support.?; has && setup.use_support_hand && !small {
		ahead = sup.contact.x + 3.4
	}
	ahead = min(ahead, muzzle.x - (small ? 1 : 2.5))
	ahead = max(ahead, trigger.x + 1)
	for slot in ([2]Attach_Slot{.Underbarrel, .Side}) {
		way: Vec3 = slot == .Underbarrel ? UNIT_Z : UNIT_Y
		best := F32_MAX
		for off := f32(-2); off <= 2; off += 0.5 {
			from := Vec3{ahead + off, slot == .Underbarrel ? muzzle.y : box.min.y - 5, slot == .Underbarrel ? box.min.z - 5 : muzzle.z}
			hit, ok := bvh_raycast(bvh, from, way, 60)
			if !ok {
				continue
			}
			// Off to the side it may sit on what is under the barrel too, but
			// not on a magazine or a grip that hangs far below it.
			depth := slot == .Underbarrel ? muzzle.z - hit.point.z : muzzle.y - hit.point.y
			cost := abs(off) + max(0, depth - 2.5) * 3 + (depth < 0 ? 10 : 0)
			if cost < best {
				best = cost
				mounts[slot] = {at = hit.point, bone = bone_of_triangle(a, hit.triangle), reason = slot == .Underbarrel ? "under the barrel, ahead of the hand" : "beside the barrel, ahead of the hand", size = {2, 1, 1}, found = true}
			}
		}
	}
	// The foot of the magazine.
	if part := analysis_part(a, .Magazine); part != nil {
		tris := part_triangles(a, part)
		if len(tris) > 0 {
			b := triangle_bounds(a.asset.mesh, tris)
			// Its width and depth at the foot, not of all a slanted one.
			foot := Bounds{{F32_MAX, F32_MAX, F32_MAX}, {-F32_MAX, -F32_MAX, -F32_MAX}}
			over := foot
			tall := b_size(b).z
			for t in tris {
				for k in 0 ..< 3 {
					p := a.asset.mesh.positions[a.asset.mesh.indices[t * 3 + k]]
					if p.z < b.min.z + min(tall * 0.2, 0.8) {
						foot = b_union(foot, {p, p})
					}
				}
			}
			// The same slice a way up, from where its faces cross it.
			height := b.min.z + tall * 0.45
			for t in tris {
				x, y, z := triangle(a.asset.mesh, t)
				corners := [3]Vec3{x, y, z}
				for k in 0 ..< 3 {
					p, q := corners[k], corners[(k + 1) % 3]
					if (p.z < height) != (q.z < height) {
						c := p + (q - p) * ((height - p.z) / (q.z - p.z))
						over = b_union(over, {c, c})
					}
				}
			}
			turn := QUAT_IDENTITY
			if over.min.x < over.max.x {
				turn = lean(b_center(foot), {b_center(over).x, 0, height})
			}
			mounts[.Magazine] = {at = {(foot.min.x + foot.max.x) * 0.5, (foot.min.y + foot.max.y) * 0.5, b.min.z}, rot = turn, bone = part.bone != "" ? part.bone : bone_of_triangle(a, tris[0]), reason = "the foot of the magazine", size = b_size(foot), found = true}
		}
	}
	if !mounts[.Magazine].found {
		// One that is not a part of its own: the foot of where it goes in.
		if region, ok := magazine_region(a); ok && (strings.has_prefix(region.reason, "drop below") || strings.has_prefix(region.reason, "bottom of the grip")) {
			if hit, below := bvh_raycast(bvh, {region.center.x, muzzle.y, box.min.z - 5}, UNIT_Z, size.z + 10); below && hit.point.z < muzzle.z - 1 {
				at := hit.point
				// As wide and deep as the gun is just over its foot.
				deep, wide: [2]f32
				for side in 0 ..< 2 {
					way := side == 0 ? f32(1) : f32(-1)
					if h, met := bvh_raycast(bvh, {at.x + way * 8, at.y, at.z + 0.4}, {-way, 0, 0}, 16); met {
						deep[side] = h.point.x
					} else {
						deep[side] = at.x + way * 0.6
					}
					if h, met := bvh_raycast(bvh, {at.x, at.y + way * 4, at.z + 0.4}, {0, -way, 0}, 8); met {
						wide[side] = h.point.y
					} else {
						wide[side] = at.y + way * 0.4
					}
				}
				// How the grip it goes into leans.
				middle := at
				up := at.z + 2
				front, ahead := bvh_raycast(bvh, {at.x + 8, at.y, up}, {-1, 0, 0}, 16)
				rear, behind := bvh_raycast(bvh, {at.x - 8, at.y, up}, {1, 0, 0}, 16)
				turn := QUAT_IDENTITY
				if setup.type == .Pistol && ahead && behind {
					middle = {(front.point.x + rear.point.x) * 0.5, 0, up}
					turn = lean({(deep[0] + deep[1]) * 0.5, 0, at.z + 0.4}, middle)
				}
				mounts[.Magazine] = {
					rot    = turn,
					at     = {(deep[0] + deep[1]) * 0.5, (wide[0] + wide[1]) * 0.5, at.z},
					bone   = bone_of_triangle(a, hit.triangle),
					reason = "the foot of the magazine",
					size   = {clamp(deep[0] - deep[1], 0.6, 3.5), clamp(wide[0] - wide[1], 0.4, 1.6), 0},
					found  = true,
				}
			}
		}
	}
	for &m, slot in mounts {
		m.slot = slot
		if m.rot == {} {
			m.rot = QUAT_IDENTITY
		}
		if m.found && m.bone == "" && len(a.asset.skeleton.bones) > 0 {
			m.bone = a.asset.skeleton.bones[0].name
		}
	}
	return
}

// Where an attachment's model stands in the gun's space.
attach_place :: proc(mount: Attach_Mount, part: Attachment) -> XForm {
	return {mount.at + rotate(mount.rot, part.offset), q_mul(mount.rot, eye_rotation(part.angles))}
}

// The point a gun is aimed over without a sight: just above its top.
gun_sight_line :: proc(a: ^Weapon_Analysis, mounts: ^Attach_Mounts) -> Vec3 {
	if m := mounts[.Sight]; m.found {
		return {m.at.x, m.at.y, m.at.z + 0.35}
	}
	return {a.bore_start.x, a.bore_end.y, a.weapon_bounds.max.z + 0.2}
}

// ---- their models ---------------------------------------------------------------------------------

// The round glass at an end of a sight: its middle and half its width.
Attach_Lens :: struct {
	at:     Vec3,
	radius: f32,
	found:  bool,
}

// How a sight in its own lens is held: the lens this many of its radii from
// the eye.
LENS_RELIEF :: f32(4.6)

lens_distance :: proc(radius: f32) -> f32 {
	return clamp(radius * LENS_RELIEF, 2.4, 9)
}

// Whether the sight is looked through its own lens.
attach_through_lens :: proc(part: Attachment) -> bool {
	return part.slot == .Sight && part.view == .Lens && (part.effect == .Cross || part.effect == .Dot)
}

// A sight's lens as it is set, on its model at its own size: the one at the
// end that points at the eye, moved and sized by hand.
attach_lens :: proc(model: ^Attach_Model, part: Attachment) -> (lens: Attach_Lens) {
	back := rotate(eye_rotation(part.angles), UNIT_X).x < 0
	lens = model.lenses[back ? 1 : 0]
	if !lens.found {
		// Nothing round to go by: the middle of its height, to be set by hand.
		box := model.mesh.bounds
		lens.at = {back ? box.max.x : box.min.x, 0, box.max.z * 0.66}
		lens.radius = clamp(min(box.max.y - box.min.y, box.max.z - box.min.z) * 0.3, 0.2, 1.5)
	}
	lens.at = lens.at * part.scale + part.lens_move
	lens.radius *= part.scale
	if part.lens_size > 0 {
		lens.radius = part.lens_size * 0.5
	}
	return
}

// Where the eye looks through a sight, on its model at its own size.
attach_aim :: proc(model: ^Attach_Model, part: Attachment) -> Vec3 {
	if part.effect == .Cross || attach_through_lens(part) {
		if lens := attach_lens(model, part); lens.found || attach_through_lens(part) {
			return lens.at
		}
	}
	return model.aim * part.scale
}

// The lens at one end of a sight's model: the round face that end shows,
// inside its rim. Looked at along the model from outside, in a grid of rays.
@(private = "file")
lens_find :: proc(mesh: ^Tri_Mesh, front: bool) -> (lens: Attach_Lens) {
	GRID :: 48
	box := mesh.bounds
	size := b_size(box)
	if size.x < 0.05 || size.y < 0.05 || size.z < 0.05 {
		return
	}
	bvh := bvh_build(mesh, nil, context.temp_allocator)
	way: f32 = front ? -1 : 1
	from := front ? box.max.x + 1 : box.min.x - 1
	// How deep the model is behind each point of that end, from its tip.
	depth_at :: proc(bvh: Mesh_Bvh, from, way, y, z, reach: f32) -> f32 {
		hit, ok := bvh_raycast(bvh, {from, y, z}, {way, 0, 0}, reach)
		return ok ? hit.distance - 1 : F32_MAX
	}
	reach := size.x + 2
	near := size.x * 0.14
	face := Bounds{{0, F32_MAX, F32_MAX}, {0, -F32_MAX, -F32_MAX}}
	count := 0
	step := [2]f32{size.y / GRID, size.z / GRID}
	for i in 0 ..< GRID {
		for k in 0 ..< GRID {
			y, z := box.min.y + (f32(i) + 0.5) * step.x, box.min.z + (f32(k) + 0.5) * step.y
			if depth_at(bvh, from, way, y, z, reach) <= near {
				face.min.y, face.max.y = min(face.min.y, y), max(face.max.y, y)
				face.min.z, face.max.z = min(face.min.z, z), max(face.max.z, z)
				count += 1
			}
		}
	}
	if count < 12 {
		return
	}
	wide, tall := face.max.y - face.min.y + step.x, face.max.z - face.min.z + step.y
	if max(wide, tall) > min(wide, tall) * 1.3 {
		return
	}
	cy, cz := (face.min.y + face.max.y) * 0.5, (face.min.z + face.max.z) * 0.5
	outer := (wide + tall) * 0.25
	// Out from the middle until the rim stands up towards the eye.
	WAYS :: 24
	middle := depth_at(bvh, from, way, cy, cz, reach)
	inner: [WAYS]f32
	rims, round := 0, 0
	rim_depth: f32 = F32_MAX
	for w in 0 ..< WAYS {
		sin, cos := math.sincos(2 * math.PI * f32(w) / WAYS)
		inner[w] = outer
		last := middle
		stood := false
		for r := outer * 0.05; r <= outer * 1.02; r += outer * 0.02 {
			d := depth_at(bvh, from, way, cy + cos * r, cz + sin * r, reach)
			if !stood && d <= near && last - d > outer * 0.04 {
				inner[w], stood = r - outer * 0.01, true
				rims += 1
			}
			if d <= near {
				rim_depth = min(rim_depth, d)
			}
			last = d
		}
		// A round face ends as far out every way.
		round += depth_at(bvh, from, way, cy + cos * outer * 0.9, cz + sin * outer * 0.9, reach) <= near && depth_at(bvh, from, way, cy + cos * outer * 1.15, cz + sin * outer * 1.15, reach) > near ? 1 : 0
	}
	if round * 3 < WAYS * 2 {
		return
	}
	slice.sort(inner[:])
	radius := inner[WAYS / 2]
	if rims * 2 < WAYS {
		// A flat end: the glass is most of it.
		radius, rim_depth = outer * 0.86, middle
	}
	if radius < outer * 0.35 {
		return
	}
	// Just before the glass, inside the rim.
	at := min(rim_depth + outer * 0.03, middle - outer * 0.02)
	return {{front ? box.max.x - at : box.min.x + at, cy, cz}, radius, true}
}

// An attachment's model, standing at its place's origin: a sight on it, a
// muzzle part ahead of it, a grip under it, a light to the right of it.
Attach_Model :: struct {
	mesh:  Tri_Mesh,
	// The middle of what is looked through, and the front end.
	aim:   Vec3,
	front: Vec3,
	// A sight's glass at its rear and its front end.
	lenses: [2]Attach_Lens,
	note:  string,
}

@(private = "file")
Builder :: struct {
	positions: [dynamic]Vec3,
	indices:   [dynamic]i32,
	normals:   [dynamic]Vec3,
	materials: [dynamic]i32,
}

@(private = "file")
face :: proc(b: ^Builder, material: i32, points: ..Vec3) {
	n := normalize(cross(points[1] - points[0], points[2] - points[0]))
	first := i32(len(b.positions))
	append(&b.positions, ..points)
	for i in 1 ..< i32(len(points)) - 1 {
		append(&b.indices, first, first + i, first + i + 1)
		append(&b.normals, n, n, n)
		append(&b.materials, material)
	}
}

// A box, its edges along X taken off by bevel.
@(private = "file")
box :: proc(b: ^Builder, lo, hi: Vec3, material: i32, bevel: f32 = 0.05) {
	e := min(bevel, (hi.y - lo.y) * 0.45, (hi.z - lo.z) * 0.45)
	ring := [8][2]f32{{lo.y + e, lo.z}, {hi.y - e, lo.z}, {hi.y, lo.z + e}, {hi.y, hi.z - e}, {hi.y - e, hi.z}, {lo.y + e, hi.z}, {lo.y, hi.z - e}, {lo.y, lo.z + e}}
	near, far: [8]Vec3
	for r, i in ring {
		near[i], far[i] = {lo.x, r.x, r.y}, {hi.x, r.x, r.y}
	}
	for i in 0 ..< 8 {
		j := (i + 1) % 8
		face(b, material, near[i], far[i], far[j], near[j])
	}
	face(b, material, far[0], far[1], far[2], far[3], far[4], far[5], far[6], far[7])
	face(b, material, near[7], near[6], near[5], near[4], near[3], near[2], near[1], near[0])
}

// A tube along X through (y, z): rings of (x, outer radius, inner radius),
// open where the inner radius is not 0.
@(private = "file")
tube :: proc(b: ^Builder, y, z: f32, rings: [][3]f32, material: i32, inside: i32 = -1) {
	SIDES :: 20
	at :: proc(y, z, x, r: f32, i: int) -> Vec3 {
		s, c := math.sincos(2 * math.PI * f32(i % SIDES) / SIDES)
		return {x, y + c * r, z + s * r}
	}
	inner := inside >= 0 ? inside : material
	for k in 0 ..< len(rings) - 1 {
		p, q := rings[k], rings[k + 1]
		for i in 0 ..< SIDES {
			face(b, material, at(y, z, p.x, p.y, i), at(y, z, q.x, q.y, i), at(y, z, q.x, q.y, i + 1), at(y, z, p.x, p.y, i + 1))
			if p.z > 0 && q.z > 0 {
				face(b, inner, at(y, z, p.x, p.z, i + 1), at(y, z, q.x, q.z, i + 1), at(y, z, q.x, q.z, i), at(y, z, p.x, p.z, i))
			}
		}
	}
	for end in 0 ..< 2 {
		r := rings[end == 0 ? 0 : len(rings) - 1]
		for i in 0 ..< SIDES {
			i0, i1 := i, i + 1
			if end == 1 {
				i0, i1 = i1, i0
			}
			if r.z > 0 {
				face(b, material, at(y, z, r.x, r.y, i1), at(y, z, r.x, r.z, i1), at(y, z, r.x, r.z, i0), at(y, z, r.x, r.y, i0))
			} else {
				face(b, material, Vec3{r.x, y, z}, at(y, z, r.x, r.y, i1), at(y, z, r.x, r.y, i0))
			}
		}
	}
}

// The materials of the ready-made parts.
ATTACH_BODY :: 0
ATTACH_RUBBER :: 1
ATTACH_LENS :: 2
ATTACH_LAMP :: 3

attach_materials :: proc(allocator := context.allocator) -> []Material_Info {
	out := make([]Material_Info, 4, allocator)
	for &m in out {
		m = MATERIAL_DEFAULT
	}
	out[ATTACH_BODY].name, out[ATTACH_BODY].base_color, out[ATTACH_BODY].roughness, out[ATTACH_BODY].metalness = "attachment_metal", {0.045, 0.047, 0.05, 1}, 0.45, 0.6
	out[ATTACH_RUBBER].name, out[ATTACH_RUBBER].base_color, out[ATTACH_RUBBER].roughness = "attachment_rubber", {0.02, 0.02, 0.021, 1}, 0.85
	out[ATTACH_LENS].name, out[ATTACH_LENS].base_color, out[ATTACH_LENS].roughness = "attachment_lens", {0.1, 0.02, 0.02, 1}, 0.1
	out[ATTACH_LAMP].name, out[ATTACH_LAMP].base_color, out[ATTACH_LAMP].roughness = "attachment_lamp", {0.9, 0.9, 0.85, 1}, 0.2
	return out
}

// A ready-made part, made to fit its place.
attach_make :: proc(key: string, mount: Attach_Mount, allocator := context.allocator) -> (model: Attach_Model, ok: bool) {
	context.allocator = allocator
	b := Builder{make([dynamic]Vec3), make([dynamic]i32), make([dynamic]Vec3), make([dynamic]i32)}
	rail :: proc(b: ^Builder, half, top: f32) {
		box(b, {-half, -0.42, -0.12}, {half, 0.42, top}, ATTACH_BODY, 0.1)
		for x in ([2]f32{-half * 0.55, half * 0.55}) {
			tube(b, 0, top * 0.35, {{x - 0.13, 0.13, 0}, {x + 0.13, 0.13, 0}}, ATTACH_BODY)
		}
	}
	bore := max(mount.size.y * 0.5, 0.17)
	switch key {
	case "red-dot":
		rail(&b, 0.85, 0.28)
		// A hood round an open window, the dot drawn by the game.
		box(&b, {-0.75, -0.62, 0.26}, {0.8, 0.62, 0.46}, ATTACH_BODY, 0.06)
		box(&b, {0.35, 0.5, 0.44}, {0.72, 0.62, 1.42}, ATTACH_BODY, 0.03)
		box(&b, {0.35, -0.62, 0.44}, {0.72, -0.5, 1.42}, ATTACH_BODY, 0.03)
		box(&b, {0.35, -0.62, 1.4}, {0.72, 0.62, 1.52}, ATTACH_BODY, 0.04)
		box(&b, {-0.6, -0.2, 0.44}, {-0.25, 0.2, 0.56}, ATTACH_RUBBER, 0.04)
		model.aim, model.front = {0.5, 0, 0.93}, {0.8, 0, 0.93}
	case "scope":
		for x in ([2]f32{-1.3, 1.5}) {
			box(&b, {x - 0.3, -0.4, -0.12}, {x + 0.3, 0.4, 0.6}, ATTACH_BODY, 0.1)
			tube(&b, 0, 1.15, {{x - 0.28, 0.68, 0.5}, {x + 0.28, 0.68, 0.5}}, ATTACH_BODY)
		}
		tube(&b, 0, 1.15, {{-4.2, 0.78, 0.64}, {-2.9, 0.78, 0.64}, {-2.5, 0.52, 0.46}, {2.6, 0.52, 0.46}, {3.4, 0.95, 0.85}, {5.2, 0.95, 0.85}}, ATTACH_BODY, ATTACH_RUBBER)
		tube(&b, 0, 1.68, {{-0.05, 0.02, 0}, {0, 0.3, 0}, {0.5, 0.3, 0}, {0.55, 0.02, 0}}, ATTACH_BODY)
		tube(&b, -0.52, 1.15, {{0, 0.28, 0}, {0.5, 0.28, 0}}, ATTACH_BODY)
		model.aim, model.front = {-4.2, 0, 1.15}, {5.2, 0, 1.15}
	case "silencer":
		r := clamp(bore * 1.75, 0.55, 0.95)
		tube(&b, 0, 0, {{-0.7, r * 0.82, bore}, {-0.1, r * 0.82, bore}, {0, r, bore}, {5.9, r, 0.16}, {6.1, r * 0.86, 0.16}}, ATTACH_BODY, ATTACH_RUBBER)
		model.front = {6.1, 0, 0}
	case "muzzle-brake":
		r := clamp(bore * 1.5, 0.45, 0.8)
		tube(&b, 0, 0, {{-0.4, r * 0.85, bore}, {0.15, r * 0.85, bore}, {0.2, r, bore}, {0.6, r, 0.2}}, ATTACH_BODY, ATTACH_RUBBER)
		// Its ports, between three rings.
		for x in ([2]f32{0.95, 1.55}) {
			tube(&b, 0, 0, {{x, r, 0.2}, {x + 0.3, r, 0.2}}, ATTACH_BODY, ATTACH_RUBBER)
		}
		for z in ([2]f32{-1, 1}) {
			box(&b, {0.55, -r * 0.45, z > 0 ? r * 0.6 : -r}, {1.85, r * 0.45, z > 0 ? r : -r * 0.6}, ATTACH_BODY, 0.05)
		}
		model.front = {1.85, 0, 0}
	case "foregrip":
		box(&b, {-0.9, -0.42, -0.3}, {0.9, 0.42, 0.12}, ATTACH_BODY, 0.08)
		upright: [6][3]f32 = {{0.28, 0.5, 0}, {0.6, 0.55, 0}, {1.4, 0.48, 0}, {2.4, 0.52, 0}, {3.2, 0.56, 0}, {3.35, 0.42, 0}}
		first := len(b.positions)
		normals := len(b.normals)
		tube(&b, 0, 0, upright[:], ATTACH_RUBBER)
		// Made along X, hung down.
		for &p in b.positions[first:] {
			p = {-p.z, p.y, -p.x}
		}
		for &n in b.normals[normals:] {
			n = {-n.z, n.y, -n.x}
		}
		model.front = {0.9, 0, 0}
	case "laser", "flashlight":
		lamp := key == "flashlight"
		r: f32 = lamp ? 0.52 : 0.3
		y := -0.22 - r
		box(&b, {-0.6, -0.3, -0.32}, {0.6, 0.12, 0.32}, ATTACH_BODY, 0.06)
		if lamp {
			tube(&b, y, 0, {{-1.6, 0.36, 0}, {-1.4, 0.4, 0}, {1.1, 0.4, 0}, {1.5, r, 0}, {2.1, r, 0.44}, {2.12, r - 0.03, 0.42}}, ATTACH_BODY)
			tube(&b, y, 0, {{2, 0.42, 0}, {2.02, 0.42, 0}}, ATTACH_LAMP)
			model.front = {2.15, y, 0}
		} else {
			box(&b, {-1.1, y - r, -0.34}, {1.1, y + r, 0.34}, ATTACH_BODY, 0.08)
			tube(&b, y, 0, {{1.08, 0.17, 0}, {1.22, 0.17, 0.09}}, ATTACH_BODY)
			tube(&b, y, 0, {{1.12, 0.09, 0}, {1.16, 0.09, 0}}, ATTACH_LENS)
			model.front = {1.25, y, 0}
		}
	case "extended-mag":
		w := Vec3{max(mount.size.x, 0.8), max(mount.size.y, 0.5), 0} * 0.5
		box(&b, {-w.x - 0.02, -w.y - 0.02, -2.2}, {w.x + 0.02, w.y + 0.02, 0.25}, ATTACH_BODY, 0.06)
		box(&b, {-w.x - 0.1, -w.y - 0.08, -2.4}, {w.x + 0.1, w.y + 0.08, -2.15}, ATTACH_RUBBER, 0.06)
		model.front = {w.x, 0, -1}
	case:
		return
	}
	model.mesh = {
		positions         = b.positions[:],
		indices           = b.indices[:],
		vertex_bone       = make([]i32, len(b.positions)),
		triangle_part     = make([]i32, len(b.materials)),
		part_names        = slice.clone([]string{key}),
		corner_normals    = b.normals[:],
		corner_uvs        = make([]Vec2, len(b.indices)),
		triangle_material = b.materials[:],
		materials         = attach_materials(),
	}
	model.mesh.bounds = mesh_box(model.mesh)
	if mount.slot == .Sight {
		for &lens, i in model.lenses {
			lens = lens_find(&model.mesh, i == 1)
		}
	}
	return model, true
}

@(private = "file")
mesh_box :: proc(mesh: Tri_Mesh) -> Bounds {
	b := Bounds{{F32_MAX, F32_MAX, F32_MAX}, {-F32_MAX, -F32_MAX, -F32_MAX}}
	for i in mesh.indices {
		b = b_union(b, {mesh.positions[i], mesh.positions[i]})
	}
	return b
}

// How long a part of a slot is in the world, inches: a file whose units say
// otherwise is read in the units that fit.
@(private = "file")
SLOT_LENGTHS := [Attach_Slot][3]f32 {
	.Sight       = {1.2, 4, 16},
	.Muzzle      = {1, 5, 14},
	.Underbarrel = {1.2, 4, 12},
	.Side        = {1, 3, 9},
	.Magazine    = {1.5, 6, 14},
}

// A user's model made to stand at its place as the ready-made ones do: along
// the gun, the right size, and against the surface it is fitted to. Its own
// up stays up.
attach_fit :: proc(mesh: Tri_Mesh, slot: Attach_Slot, allocator := context.allocator) -> (model: Attach_Model) {
	out := mesh
	out.positions = slice.clone(mesh.positions, allocator)
	if mesh.corner_normals != nil {
		out.corner_normals = slice.clone(mesh.corner_normals, allocator)
	}
	box := mesh_box(mesh)
	size := b_size(box)
	turn := QUAT_IDENTITY
	turned := false
	if slot == .Muzzle && size.z > max(size.x, size.y) * 1.15 {
		// Standing on its end.
		turn, turned = axis_angle(UNIT_Y, math.PI / 2), true
	} else if slot != .Magazine && size.y > size.x * 1.1 {
		turn, turned = axis_angle(UNIT_Z, -math.PI / 2), true
	}
	// The files' own units: inches as read, or a metre, a centimetre or a
	// millimetre taken for one.
	longest := max(size.x, size.y, size.z)
	range := SLOT_LENGTHS[slot]
	scale: f32 = 1
	if longest < range[0] || longest > range[2] {
		best := F32_MAX
		for unit in ([?]f32{1, 39.37, 0.3937, 0.03937, 2.54, 0.0254, 100, 0.01}) {
			off := abs(math.ln(max(longest * unit, 1e-6) / range[1]))
			if off < best {
				best, scale = off, unit
			}
		}
	}
	for &p in out.positions {
		p = rotate(turn, p) * scale
	}
	for &n in out.corner_normals {
		n = rotate(turn, n)
	}
	box = mesh_box(out)
	middle := (box.min + box.max) * 0.5
	origin: Vec3
	switch slot {
	case .Sight: origin = {middle.x, middle.y, box.min.z}
	case .Muzzle: origin = {box.min.x, middle.y, middle.z}
	case .Underbarrel, .Magazine: origin = {middle.x, middle.y, box.max.z}
	case .Side: origin = {middle.x, box.max.y, middle.z}
	}
	for &p in out.positions {
		p -= origin
	}
	box = {box.min - origin, box.max - origin}
	out.bounds = box
	model.mesh = out
	// Sights are open, or round, in their upper two thirds.
	model.aim = {box.min.x, 0, box.max.z * 0.66}
	if slot == .Sight {
		for &lens, i in model.lenses {
			lens = lens_find(&model.mesh, i == 1)
		}
	}
	model.front = {box.max.x, (box.min.y + box.max.y) * 0.5, slot == .Muzzle ? 0 : (box.min.z + box.max.z) * 0.5}
	if turned || scale != 1 {
		model.note = fmt.aprintf("%s%s%s", turned ? "turned along the gun" : "", turned && scale != 1 ? ", " : "", scale != 1 ? fmt.tprintf("read at %v times its size", scale) : "", allocator = allocator)
	}
	return
}
