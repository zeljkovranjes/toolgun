package usecases

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

import "../domain"

// Gibs' settings under one set of names: the command line's flags,
// the file kept beside a model and the command the window shows all read and
// write them through gibs_set and gibs_get.

Gibs_Collision :: enum u8 {
	// The model's own, or one made when it has none.
	Auto,
	Keep,
	// Made from the mesh, in place of the model's own.
	Make,
}

GIBS_COLLISION_NAMES := [Gibs_Collision]string {
	.Auto = "auto",
	.Keep = "keep",
	.Make = "make",
}

// What the model is in the game.
Gibs_For :: enum u8 {
	// A character when it has limbs and is cut at chosen places.
	Auto,
	// s&box's own Prop breaks it.
	Prop,
	// Toolgun's Gibs component takes it apart.
	Character,
}

GIBS_FOR_NAMES := [Gibs_For]string {
	.Auto      = "auto",
	.Prop      = "prop",
	.Character = "character",
}

// The slices and the parts' choices are lists of their own in cut, never
// changed in place: a copy of the settings is what they were.
Gibs_Settings :: struct {
	cut:              domain.Fracture_Options,
	made_for:         Gibs_For,
	// "auto", "outside", a kind of inside by its name, a .vmat or a picture.
	inside:           string,
	// "" picks one from the material.
	surface:          string,
	// Kilograms of all pieces together; 0 from their volume.
	mass:             f32,
	// Convex hulls a piece may have.
	hulls:            int,
	collision:        Gibs_Collision,
	// Played as it breaks: "auto", "none" or a .sound.
	break_sound:      string,
	health:           f32,
	// Inches a second a hit must have to hurt it.
	impact_speed:     f32,
	// What a hit at that speed costs; 0 for a tenth of its mass.
	impact_damage:    f32,
	flammable:        bool,
	explosive:        bool,
	explosive_damage: f32,
	explosive_radius: f32,
	explosive_force:  f32,
	fade:             f32,
	// Pieces shorter than this are made on each player's own machine.
	local_below:      f32,
	second_health:    f32,
	// The prefab beside the model, and whether its prop stays put until it
	// breaks.
	prefab:           bool,
	fixed:            bool,
}

gibs_defaults :: proc() -> Gibs_Settings {
	return {
		cut = domain.FRACTURE_DEFAULTS,
		inside = "auto",
		hulls = 4,
		break_sound = "auto",
		health = 100,
		impact_speed = 500,
		explosive_damage = 100,
		explosive_radius = 250,
		explosive_force = 1,
		fade = 20,
		local_below = 12,
		second_health = 25,
		prefab = true,
	}
}

Gibs_Preset :: enum u8 {
	Window,
	Crate,
	Vase,
	Brick_Wall,
	Metal_Barrel,
	Explosive_Barrel,
}

GIBS_PRESET_NAMES := [Gibs_Preset]string {
	.Window           = "window",
	.Crate            = "crate",
	.Vase             = "vase",
	.Brick_Wall       = "brick-wall",
	.Metal_Barrel     = "metal-barrel",
	.Explosive_Barrel = "explosive-barrel",
}

// A preset is these settings over the defaults; the material, the impact
// point and the grain, which are the model's, stay.
@(private = "file")
gibs_presets := [Gibs_Preset][][2]string {
	.Window           = {{"style", "glass"}, {"pieces", "36"}, {"variation", "0.6"}, {"rough", "0"}, {"health", "10"}, {"impact-speed", "150"}, {"impact-damage", "20"}, {"fade", "12"}, {"local-below", "24"}, {"static", "on"}},
	.Crate            = {{"style", "wood"}, {"parts", "auto"}, {"pieces", "16"}, {"rough", "0.5"}, {"health", "60"}, {"impact-speed", "400"}, {"impact-damage", "40"}, {"flammable", "on"}, {"fade", "20"}, {"local-below", "12"}},
	.Vase             = {{"style", "stone"}, {"pieces", "18"}, {"variation", "0.7"}, {"rough", "0.2"}, {"detail", "1"}, {"wall", "0.3"}, {"health", "5"}, {"impact-speed", "150"}, {"impact-damage", "20"}, {"fade", "15"}, {"local-below", "24"}},
	.Brick_Wall       = {{"style", "stone"}, {"pieces", "24"}, {"variation", "0.4"}, {"rough", "0.8"}, {"detail", "3"}, {"health", "300"}, {"impact-speed", "600"}, {"fade", "30"}, {"local-below", "10"}, {"second", "4"}, {"second-share", "4"}, {"second-health", "80"}, {"static", "on"}},
	.Metal_Barrel     = {{"style", "metal"}, {"pieces", "8"}, {"variation", "0.4"}, {"rough", "0.2"}, {"detail", "1"}, {"health", "150"}, {"impact-speed", "800"}, {"fade", "20"}, {"local-below", "8"}},
	.Explosive_Barrel = {{"style", "metal"}, {"pieces", "10"}, {"variation", "0.6"}, {"rough", "0.4"}, {"detail", "2"}, {"health", "50"}, {"impact-speed", "1000"}, {"flammable", "on"}, {"explosive", "on"}, {"blast-damage", "100"}, {"blast-radius", "250"}, {"blast-force", "1"}, {"fade", "15"}, {"local-below", "12"}},
}

gibs_preset :: proc(preset: Gibs_Preset, from: Gibs_Settings) -> Gibs_Settings {
	out := gibs_defaults()
	out.cut.seed, out.cut.impact, out.cut.grain = from.cut.seed, from.cut.impact, from.cut.grain
	out.cut.surfaces, out.cut.name, out.cut.threads = from.cut.surfaces, from.cut.name, from.cut.threads
	out.cut.slices, out.cut.choices = from.cut.slices, from.cut.choices
	out.inside, out.surface, out.break_sound = from.inside, from.surface, from.break_sound
	out.collision, out.prefab, out.made_for = from.collision, from.prefab, from.made_for
	for pair in gibs_presets[preset] {
		problem := gibs_set(&out, pair[0], pair[1])
		assert(problem == "", problem)
	}
	return out
}

// Every setting's name, in the order they are listed.
GIBS_KEYS := [?]string {
	"for",
	"style",
	"parts",
	"pieces",
	"variation",
	"smallest",
	"seed",
	"impact",
	"grain",
	"slices",
	"choices",
	"rough",
	"detail",
	"openings",
	"thickness",
	"wall",
	"inside",
	"inside-size",
	"surface",
	"mass",
	"hulls",
	"collision",
	"break-sound",
	"health",
	"impact-speed",
	"impact-damage",
	"flammable",
	"explosive",
	"blast-damage",
	"blast-radius",
	"blast-force",
	"fade",
	"local-below",
	"second",
	"second-share",
	"second-health",
	"prefab",
	"static",
}

@(private = "file")
number_slot :: proc(s: ^Gibs_Settings, key: string) -> (slot: ^f32, low, high: f32) {
	switch key {
	case "variation":
		return &s.cut.variation, 0, 1
	case "smallest":
		return &s.cut.smallest, 0, 10000
	case "rough":
		return &s.cut.rough, 0, 1
	case "thickness":
		return &s.cut.thickness, 0, 1000
	case "inside-size":
		return &s.cut.inside_size, 0.1, 10000
	case "mass":
		return &s.mass, 0, 1_000_000
	case "health":
		return &s.health, 0.01, 1_000_000
	case "impact-speed":
		return &s.impact_speed, 1, 100_000
	case "impact-damage":
		return &s.impact_damage, 0, 1_000_000
	case "blast-damage":
		return &s.explosive_damage, 0.01, 1_000_000
	case "blast-radius":
		return &s.explosive_radius, 0.01, 100_000
	case "blast-force":
		return &s.explosive_force, 0.01, 100_000
	case "fade":
		return &s.fade, 0, 100_000
	case "local-below":
		return &s.local_below, 0, 100_000
	case "second-health":
		return &s.second_health, 0.01, 1_000_000
	}
	return nil, 0, 0
}

@(private = "file")
count_slot :: proc(s: ^Gibs_Settings, key: string) -> (slot: ^int, low, high: int) {
	switch key {
	case "pieces":
		return &s.cut.count, 0, domain.FRACTURE_MOST_PIECES
	case "seed":
		return &s.cut.seed, 0, 1_000_000_000
	case "detail":
		return &s.cut.detail, 0, 4
	case "hulls":
		return &s.hulls, 1, 16
	case "second":
		return &s.cut.second_count, 0, 50
	}
	return nil, 0, 0
}

@(private = "file")
switch_slot :: proc(s: ^Gibs_Settings, key: string) -> ^bool {
	switch key {
	case "flammable":
		return &s.flammable
	case "explosive":
		return &s.explosive
	case "prefab":
		return &s.prefab
	case "static":
		return &s.fixed
	}
	return nil
}

// Sets one setting from its text; "" or what is wrong with it.
gibs_set :: proc(s: ^Gibs_Settings, key, text: string, allocator := context.allocator) -> (problem: string) {
	value := strings.trim_space(text)
	if slot, low, high := number_slot(s, key); slot != nil {
		v, ok := strconv.parse_f32(value)
		if !ok || !(v >= low && v <= high) {
			return fmt.tprintf("%s takes a number from %g to %g", key, low, high)
		}
		slot^ = v
		return ""
	}
	if slot, low, high := count_slot(s, key); slot != nil {
		v, ok := strconv.parse_int(value, 10)
		if !ok || v < low || v > high {
			return fmt.tprintf("%s takes a whole number from %d to %d", key, low, high)
		}
		slot^ = v
		return ""
	}
	if slot := switch_slot(s, key); slot != nil {
		if value != "on" && value != "off" {
			return fmt.tprintf("%s is on or off", key)
		}
		slot^ = value == "on"
		return ""
	}
	choose :: proc(names: [$E]string, key, value: string, now: E) -> (choice: E, problem: string) {
		names := names
		for name, e in names {
			if name == value {
				return e, ""
			}
		}
		list := make([dynamic]string, context.temp_allocator)
		for name in names {
			append(&list, name)
		}
		return now, fmt.tprintf("%s is one of %s", key, strings.join(list[:], ", ", context.temp_allocator))
	}
	switch key {
	case "for":
		s.made_for, problem = choose(GIBS_FOR_NAMES, key, value, s.made_for)
	case "style":
		s.cut.style, problem = choose(domain.FRACTURE_STYLE_NAMES, key, value, s.cut.style)
	case "parts":
		s.cut.parts, problem = choose(domain.FRACTURE_PARTS_NAMES, key, value, s.cut.parts)
	case "openings":
		s.cut.openings, problem = choose(domain.FRACTURE_OPENING_NAMES, key, value, s.cut.openings)
	case "collision":
		s.collision, problem = choose(GIBS_COLLISION_NAMES, key, value, s.collision)
	case "impact":
		if value == "centre" || value == "center" {
			s.cut.impact = nil
			return ""
		}
		p, ok := gibs_point(value)
		if !ok {
			return "impact is a point X,Y,Z in the model's inches, or centre"
		}
		s.cut.impact = p
	case "grain":
		switch value {
		case "auto":
			s.cut.grain = nil
		case "x":
			s.cut.grain = [3]f32{1, 0, 0}
		case "y":
			s.cut.grain = [3]f32{0, 1, 0}
		case "z":
			s.cut.grain = [3]f32{0, 0, 1}
		case:
			p, ok := gibs_point(value)
			if !ok || p == {} {
				return "grain is auto, x, y, z or a direction X,Y,Z"
			}
			s.cut.grain = p
		}
	case "slices":
		slices := make([dynamic]domain.Fracture_Slice, allocator)
		for entry in list_entries(value) {
			fields := strings.split(entry, "|", context.temp_allocator)
			cut: domain.Fracture_Slice
			ok := len(fields) >= 5 && len(fields) <= 7
			if ok {
				cut.name = unescaped(fields[0], allocator)
				cut.bone = len(fields) >= 6 ? unescaped(fields[5], allocator) : ""
				a, b, c, d: bool
				cut.at, a = gibs_point(fields[1])
				cut.normal, b = gibs_point(fields[2])
				cut.along, c = gibs_point(fields[3])
				reach: [3]f32
				reach, d = gibs_point(strings.concatenate({fields[4], ",0"}, context.temp_allocator))
				cut.reach = reach.xy
				ok = a && b && c && d && cut.normal != {} && reach.x >= 0 && reach.y >= 0
				if len(fields) == 7 {
					on, e := gibs_point(fields[6])
					cut.on, ok = on, ok && e
				}
			}
			if !ok {
				return "slices is a list of NAME|X,Y,Z|FACING|ALONG|REACH,REACH|BONE|ON, one after the other with ; between"
			}
			append(&slices, cut)
		}
		s.cut.slices = slices[:]
	case "choices":
		choices := make([dynamic]domain.Fracture_Choice, allocator)
		for entry in list_entries(value) {
			fields := strings.split(entry, "|", context.temp_allocator)
			c: domain.Fracture_Choice
			ok := len(fields) == 5
			if ok {
				c.at, ok = gibs_point(fields[0])
				c.style, problem = choose(domain.FRACTURE_STYLE_NAMES, "a part's style", strings.trim_space(fields[1]), domain.Fracture_Style.Auto)
				if problem != "" {
					return
				}
				count, whole := strconv.parse_int(strings.trim_space(fields[2]), 10)
				ok &&= whole && count >= 0 && count <= domain.FRACTURE_MOST_PIECES
				c.count = count
				c.inside = unescaped(fields[3], allocator)
				c.surface = unescaped(fields[4], allocator)
				if c.inside != "" && !gibs_inside_reads(c.inside) {
					return "a part's inside is auto, outside, flesh, machine, clean or another kind, a material (.vmat) or a picture"
				}
			}
			if !ok {
				return "choices is a list of X,Y,Z|STYLE|PIECES|INSIDE|SURFACE, one after the other with ; between"
			}
			append(&choices, c)
		}
		s.cut.choices = choices[:]
	case "wall":
		switch value {
		case "auto":
			s.cut.wall = -1
		case "solid":
			s.cut.wall = 0
		case:
			v, ok := strconv.parse_f32(value)
			if !ok || !(v >= 0 && v <= 1000) {
				return "wall is auto, solid or a thickness in inches"
			}
			s.cut.wall = v
		}
	case "second-share":
		v, ok := strconv.parse_f32(strings.trim_suffix(value, "%"))
		if !ok || !(v >= 0 && v <= 100) {
			return "second-share takes a percent from 0 to 100"
		}
		s.cut.second_share = v / 100
	case "inside":
		if !gibs_inside_reads(value) {
			return "inside is auto, outside, flesh, machine, clean or another kind, a material (.vmat) or a picture (.png, .jpg, .tga, .webp)"
		}
		s.inside = strings.clone(value, allocator)
	case "surface":
		s.surface = value == "auto" ? "" : strings.clone(value, allocator)
	case "break-sound":
		if value != "auto" && value != "none" && !strings.has_suffix(strings.to_lower(value, context.temp_allocator), ".sound") {
			return "break-sound is auto, none or a .sound"
		}
		s.break_sound = strings.clone(value, allocator)
	case:
		return fmt.tprintf("there is no setting named %s", key)
	}
	return
}

// The pictures a cut can wear.
GIBS_PICTURES := [?]string{".png", ".jpg", ".jpeg", ".tga", ".webp", ".psd", ".tif", ".tiff", ".bmp"}

gibs_is_picture :: proc(path: string) -> bool {
	lower := strings.to_lower(path, context.temp_allocator)
	for e in GIBS_PICTURES {
		if strings.has_suffix(lower, e) {
			return true
		}
	}
	return false
}

// Whether text names an inside: a way of making one, a material, a picture.
gibs_inside_reads :: proc(text: string) -> bool {
	for name in domain.FRACTURE_INSIDE_NAMES {
		if name == text {
			return true
		}
	}
	return text == "auto" || text == "outside" || strings.has_suffix(strings.to_lower(text, context.temp_allocator), ".vmat") || gibs_is_picture(text)
}

@(private = "file")
list_entries :: proc(text: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for entry in strings.split(text, ";", context.temp_allocator) {
		if trimmed := strings.trim_space(entry); trimmed != "" && trimmed != "none" {
			append(&out, trimmed)
		}
	}
	return out[:]
}

@(private = "file")
gibs_point :: proc(text: string) -> (p: [3]f32, ok: bool) {
	words := strings.split(text, ",", context.temp_allocator)
	if len(words) != 3 {
		return
	}
	for w, i in words {
		p[i] = strconv.parse_f32(strings.trim_space(w)) or_return
		if math.is_nan(p[i]) || math.is_inf(p[i]) {
			return {}, false
		}
	}
	return p, true
}

// One setting's text, as gibs_set takes it.
gibs_get :: proc(settings: Gibs_Settings, key: string, allocator := context.temp_allocator) -> string {
	s := settings
	if slot, _, _ := number_slot(&s, key); slot != nil {
		return fmt.aprintf("%g", slot^, allocator = allocator)
	}
	if slot, _, _ := count_slot(&s, key); slot != nil {
		return fmt.aprintf("%d", slot^, allocator = allocator)
	}
	if slot := switch_slot(&s, key); slot != nil {
		return slot^ ? "on" : "off"
	}
	point :: proc(p: [3]f32, allocator := context.temp_allocator) -> string {
		return fmt.aprintf("%g,%g,%g", p.x, p.y, p.z, allocator = allocator)
	}
	switch key {
	case "for":
		return GIBS_FOR_NAMES[s.made_for]
	case "style":
		return domain.FRACTURE_STYLE_NAMES[s.cut.style]
	case "parts":
		return domain.FRACTURE_PARTS_NAMES[s.cut.parts]
	case "openings":
		return domain.FRACTURE_OPENING_NAMES[s.cut.openings]
	case "collision":
		return GIBS_COLLISION_NAMES[s.collision]
	case "impact":
		p, set := s.cut.impact.?
		return set ? point(p, allocator) : "centre"
	case "grain":
		p, set := s.cut.grain.?
		switch {
		case !set:
			return "auto"
		case p == {1, 0, 0}:
			return "x"
		case p == {0, 1, 0}:
			return "y"
		case p == {0, 0, 1}:
			return "z"
		}
		return point(p, allocator)
	case "slices":
		b := strings.builder_make(allocator)
		for c, i in s.cut.slices {
			fmt.sbprintf(&b, "%s%s|%s|%s|%s|%g,%g|%s", i > 0 ? ";" : "", escaped(c.name), point(c.at), point(c.normal), point(c.along), c.reach.x, c.reach.y, escaped(c.bone))
			if p, has := c.on.?; has {
				fmt.sbprintf(&b, "|%s", point(p))
			}
		}
		return len(s.cut.slices) > 0 ? strings.to_string(b) : "none"
	case "choices":
		b := strings.builder_make(allocator)
		for c, i in s.cut.choices {
			fmt.sbprintf(&b, "%s%s|%s|%d|%s|%s", i > 0 ? ";" : "", point(c.at), domain.FRACTURE_STYLE_NAMES[c.style], c.count, escaped(c.inside), escaped(c.surface))
		}
		return len(s.cut.choices) > 0 ? strings.to_string(b) : "none"
	case "wall":
		return s.cut.wall < 0 ? "auto" : s.cut.wall == 0 ? "solid" : fmt.aprintf("%g", s.cut.wall, allocator = allocator)
	case "second-share":
		return fmt.aprintf("%g", math.round(s.cut.second_share * 1e5) / 1e3, allocator = allocator)
	case "inside":
		return s.inside
	case "surface":
		return s.surface == "" ? "auto" : s.surface
	case "break-sound":
		return s.break_sound
	}
	return ""
}

// A material picked from the disk by the path s&box knows it by, "" for one in
// no project's Assets folder.
gibs_material_asset :: proc(s: Services, path: string, allocator := context.allocator) -> string {
	context.allocator = allocator
	return asset_path_of(s, path)
}

// The signs that part the entries of a list and their fields, in a name or a
// path within one.
@(private = "file")
escaped :: proc(text: string) -> string {
	out := text
	for pair in ([3][2]string{{"%", "%25"}, {"|", "%7C"}, {";", "%3B"}}) {
		out, _ = strings.replace_all(out, pair[0], pair[1], context.temp_allocator)
	}
	return out
}

@(private = "file")
unescaped :: proc(text: string, allocator := context.allocator) -> string {
	out := strings.trim_space(text)
	for pair in ([3][2]string{{"%3B", ";"}, {"%7C", "|"}, {"%25", "%"}}) {
		out, _ = strings.replace_all(out, pair[0], pair[1], context.temp_allocator)
	}
	return strings.clone(out, allocator)
}
