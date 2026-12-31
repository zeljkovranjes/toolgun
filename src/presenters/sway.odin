package presenters

import "core:fmt"
import "core:strconv"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../usecases"

// Sway's text: a chain's preset and settings as words, the CLI's --set
// values and the command that writes what the window would.

SWAY_PRESET_NAMES := [domain.Sway_Preset]string {
	.Off      = "Off",
	.Tail     = "Tail",
	.Hair     = "Hair",
	.Ears     = "Ears",
	.Bounce   = "Bounce",
	.Skirt    = "Skirt",
	.Fluff    = "Fluff",
	.Ribbon   = "Ribbon",
	.Charm    = "Charm",
	.Whisker  = "Whisker",
	.Antenna  = "Antenna",
	.Wingtip  = "Wingtip",
	.Tentacle = "Tentacle",
	.Flap     = "Flap",
	.Wire     = "Wire",
}

SWAY_PRESET_HELP := [domain.Sway_Preset]string {
	.Off      = "Stays stiff: it follows the bone it hangs from.",
	.Tail     = "A slow, wide swing that overshoots a little.",
	.Hair     = "A lighter, quicker sway.",
	.Ears     = "Stiff, with a small quick wobble.",
	.Bounce   = "A short, lively bounce.",
	.Skirt    = "Loose and slow, settling without swinging back.",
	.Fluff    = "Soft tufts spring back quickly.",
	.Ribbon   = "Light fabric that trails a turn.",
	.Charm    = "A dangling weight that swings past centre.",
	.Whisker  = "A stiff bristle with very little overshoot.",
	.Antenna  = "A flexible feeler that keeps bobbing after a turn.",
	.Wingtip  = "A small flick at the end of a wing. Add a whole wing by name.",
	.Tentacle = "A long, slow bend with little rebound.",
	.Flap     = "A pocket, holster or coat flap on a hinge: it opens away from the body. Raise the stiffness to 8 for one that stands up.",
	.Wire     = "A wire, hose or strap that hangs loose. Fasten its end to hold it at both.",
}

SWAY_JOINT_NAMES := [domain.Sway_Joint]string {
	.Weld      = "Weld",
	.Conical   = "Conical",
	.Revolute  = "Revolute",
	.Spherical = "Spherical",
	.Prismatic = "Prismatic",
	.Null      = "Null",
}

SWAY_JOINT_HELP := [domain.Sway_Joint]string {
	.Weld      = "Bends any way and springs back to its pose.",
	.Conical   = "Bends any way, but never further than a cone you set.",
	.Revolute  = "A hinge: swings one way only, between two angles.",
	.Spherical = "A ball joint: hangs loose and swings any way with no limit.",
	.Prismatic = "Slides along a line. Only shows in a ragdoll: s&box does not slide the bones of worn parts.",
	.Null      = "Nothing holds it: it drops off in a ragdoll, and on a worn part it does not turn with the body.",
}

SWAY_WAY_NAMES := [domain.Sway_Way]string {
	.Side_To_Side     = "Side to side",
	.Forward_And_Back = "Forward and back",
	.Up_And_Down      = "Up and down",
	.Bone             = "Twist",
	.Width            = "Open and shut",
}

// What a joint does, in a few words: "revolute -45 to 45 side, loose".
sway_hold_text :: proc(h: domain.Sway_Hold, allocator := context.temp_allocator) -> string {
	word := domain.SWAY_JOINT_WORDS[h.joint]
	loose := h.loose ? ", loose" : ""
	#partial switch h.joint {
	case .Conical:
		return fmt.aprintf("%s %g, twist %g%s", word, h.swing, h.twist, loose, allocator = allocator)
	case .Revolute:
		return fmt.aprintf("%s %g to %g %s%s", word, h.low, h.high, domain.SWAY_AXIS_WORDS[h.axis], loose, allocator = allocator)
	case .Prismatic:
		return fmt.aprintf("%s %g to %g cm %s%s", word, h.low, h.high, domain.SWAY_AXIS_WORDS[h.axis], loose, allocator = allocator)
	}
	return word
}

// A chain's joint, and the bone its end is fastened to as well.
sway_joint_text :: proc(c: domain.Sway_Chain, allocator := context.temp_allocator) -> string {
	text := sway_hold_text(c.hold, allocator)
	end := domain.sway_end_name(c)
	return end != "" ? fmt.aprintf("%s, end on %s", text, end, allocator = allocator) : text
}

// What a chain does, in a word or two: its preset, "Custom" once its
// settings are its own, or Off.
sway_state_text :: proc(c: domain.Sway_Chain) -> string {
	switch {
	case !c.settings.on:
		return "Off"
	case c.custom:
		return "Custom"
	}
	return SWAY_PRESET_NAMES[c.preset]
}

sway_settings_text :: proc(s: domain.Sway_Settings, allocator := context.temp_allocator) -> string {
	if !s.on {
		return "-"
	}
	return fmt.aprintf("stiffness %g, damping %g", s.stiffness, s.damping, allocator = allocator)
}

sway_rows :: proc(chains: []domain.Sway_Chain, unit_meters: f32, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("chain", "bones", "length", "sways as", "settings", "joint", "because of"))
	for c in chains {
		name := c.label != "" ? fmt.aprintf("%s (%s)", c.name, c.label) : c.name
		append(&rows, row(name, fmt.aprintf("%d", len(c.bones)), fmt.aprintf("%.0f cm", c.length * unit_meters * 100), sway_state_text(c), sway_settings_text(c.settings, allocator), c.settings.on ? sway_joint_text(c, allocator) : "-", c.reason != "" ? c.reason : "-"))
	}
	return rows[:]
}

// One line on what a model sways.
sway_summary :: proc(chains: []domain.Sway_Chain) -> string {
	if len(chains) == 0 {
		return "no loose chains detected"
	}
	swayed, bones := domain.sway_counts(chains)
	if swayed == len(chains) {
		return fmt.tprintf("%s · %s swayed", plural(len(chains), "chain", "chains"), plural(bones, "bone", "bones"))
	}
	return fmt.tprintf("%s · %d off · %s swayed", plural(len(chains), "chain", "chains"), len(chains) - swayed, plural(bones, "bone", "bones"))
}

// "#E0943A" as a colour.
parse_hex_color :: proc(text: string) -> (color: [3]u8, ok: bool) {
	if len(text) != 7 || text[0] != '#' {
		return
	}
	value, parsed := strconv.parse_u64_of_base(text[1:], 16)
	return {u8(value >> 16), u8(value >> 8), u8(value)}, parsed
}

// --set BONE:PRESET[,KEY=VALUE...] or BONE:KEY=VALUE,...: a chain by its
// first bone, a preset, settings
// (stiffness in swings a second, damping as a ratio), a joint with its own
// settings, a name and a colour (#RRGGBB, or auto for its preset's).
parse_sway_edit :: proc(text: string) -> (edit: usecases.Sway_Chain_Edit, error: string) {
	usage :: "write BONE:PRESET[,KEY=VALUE...] (keys stiffness, damping, joint, spring, axis, swing, twist, min, max, end, name, color)"
	// The bone's own name may hold a colon, and so may a name given it.
	head := text
	if eq := strings.index_byte(text, '='); eq >= 0 {
		head = text[:eq]
	}
	colon := strings.last_index_byte(head, ':')
	if colon <= 0 || colon == len(text) - 1 {
		return {}, fmt.tprintf("--set %s: %s", text, usage)
	}
	edit = usecases.SWAY_EDIT_UNSET
	edit.bone = text[:colon]
	rest := text[colon + 1:]
	for part in strings.split_iterator(&rest, ",") {
		key, eq, value := strings.partition(strings.trim_space(part), "=")
		if eq == "" {
			found := false
			for word, preset in domain.SWAY_PRESET_WORDS {
				if strings.equal_fold(word, key) {
					edit.preset, edit.has_preset, found = preset, true, true
				}
			}
			if !found {
				choices := strings.builder_make(context.temp_allocator)
				for word, preset in domain.SWAY_PRESET_WORDS {
					if preset != .Off {
						strings.write_string(&choices, ", ")
					}
					strings.write_string(&choices, word)
				}
				return {}, fmt.tprintf("--set %s: unknown preset %s (%s)", text, key, strings.to_string(choices))
			}
			continue
		}
		switch key {
		case "name":
			edit.label, edit.has_label = strings.trim_space(value), true
			continue
		case "end":
			edit.has_end = true
			if edit.end = strings.trim_space(value); strings.equal_fold(edit.end, "off") {
				edit.end = ""
			}
			continue
		case "color", "colour":
			edit.has_tint = true
			if !strings.equal_fold(value, "auto") {
				tint_ok: bool
				if edit.tint, tint_ok = parse_hex_color(value); !tint_ok {
					return {}, fmt.tprintf("--set %s: color needs #RRGGBB or auto", text)
				}
				edit.tinted = true
			}
			continue
		case "joint":
			found := false
			for word, joint in domain.SWAY_JOINT_WORDS {
				if strings.equal_fold(word, value) {
					edit.joint, edit.has_joint, found = joint, true, true
				}
			}
			if !found {
				return {}, fmt.tprintf("--set %s: unknown joint %s (weld, conical, revolute, spherical, prismatic, null)", text, value)
			}
			continue
		case "spring":
			switch value {
			case "on":
				edit.spring = true
			case "off":
				edit.spring = false
			case:
				return {}, fmt.tprintf("--set %s: spring needs on or off", text)
			}
			continue
		case "axis":
			for word, axis in domain.SWAY_AXIS_WORDS {
				if strings.equal_fold(word, value) {
					edit.axis = axis
				}
			}
			if edit.axis == nil {
				return {}, fmt.tprintf("--set %s: axis needs side, front, bone or width", text)
			}
			continue
		case "stiffness", "damping", "swing", "twist", "min", "max":
		case:
			return {}, fmt.tprintf("--set %s: unknown key %s (stiffness, damping, joint, spring, axis, swing, twist, min, max, end, name or color)", text, key)
		}
		v, ok := strconv.parse_f32(value)
		if key == "min" || key == "max" {
			if !ok || key == "min" && v > 0 || key == "max" && v < 0 {
				return {}, fmt.tprintf("--set %s: %s needs a number of 0 or %s", text, key, key == "min" ? "less" : "more")
			}
			if key == "min" {
				edit.low = v
			} else {
				edit.high = v
			}
			continue
		}
		if !ok || v < 0 {
			return {}, fmt.tprintf("--set %s: %s needs a number of 0 or more", text, key)
		}
		switch key {
		case "stiffness":
			edit.stiffness = v
		case "damping":
			edit.damping = v
		case "swing":
			edit.swing = v
		case "twist":
			edit.twist = v
		}
	}
	return edit, ""
}

// A chain as the --set that makes it what it is now.
sway_edit_text :: proc(c: domain.Sway_Chain, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "%s:", c.name)
	if !c.settings.on {
		strings.write_string(&b, "off")
		return strings.to_string(b)
	}
	strings.write_string(&b, domain.SWAY_PRESET_WORDS[c.preset != .Off ? c.preset : .Hair])
	if c.custom {
		fmt.sbprintf(&b, ",stiffness=%g,damping=%g", c.settings.stiffness, c.settings.damping)
	}
	h := c.hold
	fmt.sbprintf(&b, ",joint=%s", domain.SWAY_JOINT_WORDS[h.joint])
	#partial switch h.joint {
	case .Conical:
		fmt.sbprintf(&b, ",swing=%g,twist=%g,spring=%s", h.swing, h.twist, h.loose ? "off" : "on")
	case .Revolute, .Prismatic:
		fmt.sbprintf(&b, ",axis=%s,min=%g,max=%g,spring=%s", domain.SWAY_AXIS_WORDS[h.axis], h.low, h.high, h.loose ? "off" : "on")
	}
	end := domain.sway_end_name(c)
	fmt.sbprintf(&b, ",end=%s", end != "" ? end : "off")
	// Empty/auto are edits too: they clear the model's saved name or tint.
	fmt.sbprintf(&b, ",name=%s", c.label)
	if c.tinted {
		fmt.sbprintf(&b, ",color=#%02X%02X%02X", c.tint.r, c.tint.g, c.tint.b)
	} else {
		strings.write_string(&b, ",color=auto")
	}
	return strings.to_string(b)
}

// The CLI command that writes what the window would: a --set for each chain
// changed by hand.
sway_command :: proc(model, to: string, chains: []domain.Sway_Chain, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	b := strings.builder_make()
	strings.write_string(&b, "toolgun sway ")
	strings.write_string(&b, shell_word(model != "" ? model : "MODEL"))
	if to != "" {
		fmt.sbprintf(&b, " --to %s", shell_word(to))
	}
	for c in chains {
		if c.edited {
			fmt.sbprintf(&b, " --set %s", shell_word(sway_edit_text(c)))
		}
	}
	return strings.to_string(b)
}

// The whole result as JSON.
sway_json :: proc(session: usecases.Sway_Session, chains: []domain.Sway_Chain, written: usecases.Sway_Write_Result, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	num :: proc(v: f32) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.4f", v))
	}
	root := make(jsondoc.Object)
	jsondoc.set(&root, "model", session.source.path)
	jsondoc.set(&root, "preset", session.preset)
	list := make(jsondoc.Array)
	for c in chains {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "chain", c.name)
		jsondoc.set(&o, "name", domain.sway_title(c))
		if c.tinted {
			jsondoc.set(&o, "color", fmt.aprintf("#%02X%02X%02X", c.tint.r, c.tint.g, c.tint.b))
		}
		bones := make(jsondoc.Array)
		for b in c.bones {
			append(&bones, session.source.skeleton.bones[b].name)
		}
		jsondoc.set(&o, "bones", bones)
		hangs_from := c.attach >= 0 ? session.source.skeleton.bones[c.attach].name : ""
		jsondoc.set(&o, "hangs_from", hangs_from)
		jsondoc.set(&o, "length", num(c.length))
		jsondoc.set(&o, "preset", domain.SWAY_PRESET_WORDS[c.preset])
		jsondoc.set(&o, "custom", c.custom)
		jsondoc.set(&o, "reason", c.reason)
		jsondoc.set(&o, "sways", c.settings.on)
		if c.settings.on {
			jsondoc.set(&o, "stiffness", num(c.settings.stiffness))
			jsondoc.set(&o, "damping", num(c.settings.damping))
			jsondoc.set(&o, "joint", domain.SWAY_JOINT_WORDS[c.hold.joint])
			jsondoc.set(&o, "springs_back", !c.hold.loose)
			jsondoc.set(&o, "end_fastened_to", domain.sway_end_name(c))
			#partial switch c.hold.joint {
			case .Conical:
				jsondoc.set(&o, "swing", num(c.hold.swing))
				jsondoc.set(&o, "twist", num(c.hold.twist))
			case .Revolute, .Prismatic:
				jsondoc.set(&o, "axis", domain.SWAY_AXIS_WORDS[c.hold.axis])
				jsondoc.set(&o, "min", num(c.hold.low))
				jsondoc.set(&o, "max", num(c.hold.high))
			}
		}
		append(&list, o)
	}
	jsondoc.set(&root, "chains", list)
	files := make(jsondoc.Array)
	for f in written.files {
		append(&files, f.path)
	}
	jsondoc.set(&root, "files", files)
	jsondoc.set(&root, "written", written.written)
	notes := make(jsondoc.Array)
	for n in session.notes {
		append(&notes, n)
	}
	if note := usecases.sway_outdated(session, dry = true); note != "" && !written.written {
		append(&notes, note)
	}
	for n in written.notes {
		append(&notes, n)
	}
	jsondoc.set(&root, "notes", notes)
	return jsondoc.to_string(root, allocator)
}

// Soft bones as the flags that ask for them: --soft X,Y,Z,NX,NY,NZ,RADIUS for
// each spot, with ,alone for one side only and ,name=soft_1 for its bone, and --remove-soft for each taken out.
soft_command :: proc(r: usecases.Soft_Request, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for s in r.spots {
		fmt.sbprintf(&b, " --soft %.4f,%.4f,%.4f,%.4f,%.4f,%.4f,%.4f%s,name=%s", s.at.x, s.at.y, s.at.z, s.normal.x, s.normal.y, s.normal.z, s.radius, s.alone ? ",alone" : "", s.name)
	}
	for name in r.out {
		fmt.sbprintf(&b, " --remove-soft %s", shell_word(name))
	}
	return strings.to_string(b)
}

// A --soft's text.
parse_soft_spot :: proc(text: string) -> (spot: domain.Soft_Spot, error: string) {
	usage :: "write X,Y,Z,NX,NY,NZ,RADIUS[,alone][,name=soft_1]: a place on the surface, the way out of the body there and how far it reaches, in the model's units"
	words := strings.split(text, ",", context.temp_allocator)
	for len(words) > 7 {
		word := strings.trim_space(words[len(words) - 1])
		switch {
		case word == "alone":
			spot.alone = true
		case strings.has_prefix(word, "name=") && domain.soft_is(word[len("name="):]):
			spot.name = word[len("name="):]
		case:
			return {}, fmt.tprintf("--soft %s: %s", text, usage)
		}
		words = words[:len(words) - 1]
	}
	if len(words) != 7 {
		return {}, fmt.tprintf("--soft %s: %s", text, usage)
	}
	v: [7]f32
	for w, i in words {
		n, ok := strconv.parse_f32(strings.trim_space(w))
		if !ok || !(abs(n) < 1e6) {
			return {}, fmt.tprintf("--soft %s: %s", text, usage)
		}
		v[i] = n
	}
	spot.at, spot.normal, spot.radius = {v[0], v[1], v[2]}, {v[3], v[4], v[5]}, v[6]
	if spot.normal == {} || !(spot.radius > 0) {
		return {}, fmt.tprintf("--soft %s: %s", text, usage)
	}
	return spot, ""
}
