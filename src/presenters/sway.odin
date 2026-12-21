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
	append(&rows, row("chain", "bones", "length", "sways as", "settings", "because of"))
	for c in chains {
		name := c.label != "" ? fmt.aprintf("%s (%s)", c.name, c.label) : c.name
		append(&rows, row(name, fmt.aprintf("%d", len(c.bones)), fmt.aprintf("%.0f cm", c.length * unit_meters * 100), sway_state_text(c), sway_settings_text(c.settings, allocator), c.reason != "" ? c.reason : "-"))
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
// (stiffness in swings a second, damping as a ratio), a name and a colour
// (#RRGGBB, or auto for its preset's).
parse_sway_edit :: proc(text: string) -> (edit: usecases.Sway_Chain_Edit, error: string) {
	usage :: "write BONE:PRESET[,KEY=VALUE...] (keys stiffness, damping, name, color)"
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
		case "stiffness", "damping":
		case:
			return {}, fmt.tprintf("--set %s: unknown key %s (stiffness, damping, name or color)", text, key)
		}
		v, ok := strconv.parse_f32(value)
		if !ok || v < 0 {
			return {}, fmt.tprintf("--set %s: %s needs a number of 0 or more", text, key)
		}
		if key == "stiffness" {
			edit.stiffness = v
		} else {
			edit.damping = v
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
	for n in written.notes {
		append(&notes, n)
	}
	jsondoc.set(&root, "notes", notes)
	return jsondoc.to_string(root, allocator)
}
