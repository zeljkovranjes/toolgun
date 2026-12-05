package shaderq

import "core:fmt"
import "core:strconv"
import "core:strings"

// How the tier reaches the shader. Combo: the tutorial's DynamicCombo, one
// compiled variant per tier, counts known when it compiles (loops unroll).
// Attribute: one variant, the counts read at run time from the int
// attribute; features need a combo, so they stay as the material sets them.
Mode :: enum u8 {
	Combo,
	Attribute,
}

MODE_NAMES := [Mode]string {
	.Combo     = "combo",
	.Attribute = "attribute",
}

// The video setting a shader's tier follows. Each reads the convars s&box's
// video settings write (core/cfg/quality_profiles.json) where this s&box has
// them; a convar it doesn't have reads back empty and the tier stays High.
// Project only the generated convar.
Follow :: enum u8 {
	Post_Process,
	Ambient_Occlusion,
	Texture,
	Shadows,
	Fog,
	Water,
	Project,
}

Follow_Info :: struct {
	key:     string,
	label:   string,
	// The convars it reads, and which value of the setting each tier is.
	convars: string,
	tiers:   [4]string,
	// What a user should know before choosing it, or "".
	note:    string,
}

// The settings, and which of their values each tier is, lowest first.
// sbox-public registers the texture setting's r_max_anisotropy itself, but
// not r_texture_stream_max_resolution, and none of the fog setting's convars
// (r_enable_volume_fog, volume_fog_*: native's, its fog quality is internal).
FOLLOWS := [Follow]Follow_Info {
	.Post_Process = {"postprocess", "Post processing", "r_dof_quality", {"Off (0)", "Low (1)", "Medium (2)", "High (3)"}, ""},
	.Ambient_Occlusion = {"ao", "Ambient occlusion", "r_ao_quality, r_ao_resolution", {"Off (r_ao_quality 0)", "Low (r_ao_resolution 4)", "Medium (r_ao_resolution 3)", "High (r_ao_resolution 2)"}, ""},
	.Texture = {"texture", "Texture quality", "r_max_anisotropy", {"(the convar only)", "Low (4)", "Medium (8)", "High and Ultra (16)"}, ""},
	.Shadows = {"shadows", "Shadow quality", "r.shadows.csm.maxcascades", {"Low (1)", "Medium (2)", "High (3)", "Ultra (4)"}, ""},
	.Fog = {"fog", "Volumetric fog", "r_enable_volume_fog, volume_fog_width", {"Off (r_enable_volume_fog 0)", "Low (60)", "Medium (120)", "High (192)"}, "sbox-public has no convar for the fog setting, so there the tier stays High unless the convar forces one."},
	.Water = {"water", "Water quality", "r.water.detail", {"(the convar only)", "Low (0)", "Medium (1)", "High and Ultra (2)"}, ""},
	.Project = {"project", "The project's convar only", "", {"", "", "", ""}, ""},
}

// The setting a kind of shader follows unless told otherwise. Skies follow
// texture quality: the fog setting has no convar in sbox-public.
default_follow :: proc(kind: Shader_Kind) -> Follow {
	switch kind {
	case .Post_Process, .Ui, .Compute:
		return .Post_Process
	case .Water:
		return .Water
	case .Sky, .Material:
		return .Texture
	}
	return .Texture
}

parse_follow :: proc(text: string) -> (f: Follow, ok: bool) {
	for info, k in FOLLOWS {
		if strings.equal_fold(info.key, text) {
			return k, true
		}
	}
	return .Texture, false
}

parse_mode :: proc(text: string) -> (m: Mode, ok: bool) {
	for name, k in MODE_NAMES {
		if strings.equal_fold(name, text) {
			return k, true
		}
	}
	return .Combo, false
}

// One part's value per tier, as the sidecar keeps them: a count, or 1 on and
// 0 off for a feature (0 calls a helper's cheaper twin).
Plan_Part :: struct {
	id:        string,
	kind:      Part_Kind,
	values:    [Tier]int,
	// What toolgun picks: its defaults, or the measured best. A part whose
	// values are not these was edited by hand, and keeps its values.
	suggested: [Tier]int,
	original:  int,
	line:      int,
	file:      string,
}

Plan :: struct {
	shader: string,
	// D_<NAME>_QUALITY, <NAME>_PICK.
	name:   string,
	mode:   Mode,
	follow: Follow,
	output: string,
	parts:  [dynamic]Plan_Part,
}

// The names the tier goes by, from the plan's NAME (HUD_GLOW).
Names :: struct {
	combo:     string, // D_HUD_GLOW_QUALITY
	pick:      string, // HUD_GLOW_PICK
	attribute: string, // HudGlowQuality: the attribute and the C# class
	convar:    string, // hud_glow_quality
}

names_of :: proc(name: string, allocator := context.allocator) -> (n: Names) {
	context.allocator = allocator
	n.combo = fmt.aprintf("D_%s_QUALITY", name)
	n.pick = fmt.aprintf("%s_PICK", name)
	b := strings.builder_make()
	upper := true
	for c in transmute([]u8)name {
		if c == '_' {
			upper = true
			continue
		}
		lower := c >= 'A' && c <= 'Z' ? c + 32 : c
		strings.write_byte(&b, upper && lower >= 'a' && lower <= 'z' ? lower - 32 : lower)
		upper = false
	}
	strings.write_string(&b, "Quality")
	n.attribute = strings.to_string(b)
	n.convar = fmt.aprintf("%s_quality", strings.to_lower(name))
	return
}

// A NAME from a file name: hud_glow.shader is HUD_GLOW, "My Shader" MY_SHADER.
name_from_file :: proc(path: string, allocator := context.allocator) -> string {
	stem := base_name(path)
	if dot := strings.index_byte(stem, '.'); dot > 0 {
		stem = stem[:dot]
	}
	b := strings.builder_make(allocator)
	previous_lower := false
	for c in transmute([]u8)stem {
		switch {
		case c >= 'a' && c <= 'z':
			strings.write_byte(&b, c - 32)
			previous_lower = true
		case c >= 'A' && c <= 'Z':
			// camelCase splits at its capitals.
			if previous_lower {
				strings.write_byte(&b, '_')
			}
			strings.write_byte(&b, c)
			previous_lower = false
		case c >= '0' && c <= '9':
			if strings.builder_len(b) == 0 {
				strings.write_string(&b, "S")
			}
			strings.write_byte(&b, c)
		case:
			if strings.builder_len(b) > 0 && b.buf[len(b.buf) - 1] != '_' {
				strings.write_byte(&b, '_')
			}
			previous_lower = false
		}
	}
	out := strings.trim(strings.to_string(b), "_")
	return out == "" ? "SHADER" : out
}

// The tiers' values toolgun starts from for a part: High as written, the
// others a share of it by what the part does.
default_values :: proc(p: Part) -> (v: [Tier]int) {
	switch p.kind {
	case .Feature:
		// A feature holding tiered loops stays on down to Low, so Low's
		// reduced counts take effect and the four tiers cost four amounts.
		if len(p.holds) > 0 {
			return {.Lowest = 0, .Low = 1, .Medium = 1, .High = 1}
		}
		return {.Lowest = 0, .Low = 0, .Medium = 1, .High = 1}
	case .Helper:
		return {.Lowest = 0, .Low = 1, .Medium = 1, .High = 1}
	case .Octaves:
		n := p.original
		return {.Lowest = max(1, n / 2), .Low = max(1, n - 2), .Medium = max(1, n - 1), .High = n}
	case .Samples, .Steps, .Blur_Kernel, .Parallax, .Iterations:
	}
	shares := [Tier]f64{.Lowest = 0.25, .Low = 0.5, .Medium = 0.75, .High = 1}
	// A parallax or raymarch loop that stops early is a cap far above the
	// passes it usually runs (BoBiCo: 128, stopping at its step count), so
	// three quarters of it changes nothing: its tiers start lower.
	if p.kind == .Parallax || p.kind == .Steps {
		for l in p.loops {
			if l.stops_at != "" {
				shares = {.Lowest = 0.125, .Low = 0.25, .Medium = 0.5, .High = 1}
				break
			}
		}
	}
	for share, t in shares {
		v[t] = max(1, int(f64(p.original) * share + 0.5))
	}
	v[.High] = p.original
	return
}

// The feature that holds a count part and is off at a tier in the plan, or
// "": that tier's count has no effect.
off_holder :: proc(analysis: ^Analysis, plan: Plan, id: string, t: Tier) -> string {
	for p in analysis.parts {
		if p.kind != .Feature {
			continue
		}
		held := false
		for h in p.holds {
			held ||= h == id
		}
		if !held {
			continue
		}
		for pp in plan.parts {
			if pp.id == p.id && pp.values[t] == 0 {
				return p.id
			}
		}
	}
	return ""
}

// The plan for an analysis: the sidecar's (old) where it has one, its
// values kept where they were edited, new parts added with toolgun's values.
// suggested, when given, replaces toolgun's defaults (the measured best).
make_plan :: proc(analysis: ^Analysis, shader_path: string, old: Maybe(Plan), suggested: map[string][Tier]int = nil, allocator := context.allocator) -> (plan: Plan) {
	context.allocator = allocator
	plan.shader = base_name(shader_path)
	plan.name = name_from_file(shader_path)
	plan.follow = default_follow(analysis.kind)
	stem := plan.shader
	if dot := strings.last_index_byte(stem, '.'); dot > 0 {
		plan.output = fmt.aprintf("%s_quality%s", stem[:dot], stem[dot:])
	} else {
		plan.output = fmt.aprintf("%s_quality", stem)
	}
	previous, has_old := old.?
	if has_old {
		plan.name, plan.mode, plan.follow = previous.name, previous.mode, previous.follow
		if previous.output != "" {
			plan.output = previous.output
		}
	}
	for p in analysis.parts {
		pp := Plan_Part{id = p.id, kind = p.kind, original = p.original, line = p.line, file = base_name(p.file)}
		pp.suggested = default_values(p)
		if s, ok := suggested[p.id]; ok {
			pp.suggested = s
		}
		pp.values = pp.suggested
		if has_old {
			for q in previous.parts {
				if q.id != p.id {
					continue
				}
				// Values edited by hand stay; untouched ones follow the new suggestion.
				if q.values != q.suggested {
					pp.values = q.values
				}
				break
			}
		}
		append(&plan.parts, pp)
	}
	return
}

// Checks a plan's values: counts of at least 1, features 0 or 1.
check_plan :: proc(plan: Plan) -> (problems: [dynamic]string) {
	for p in plan.parts {
		for v, t in p.values {
			switch {
			case (p.kind == .Feature || p.kind == .Helper) && v != 0 && v != 1:
				append(&problems, fmt.aprintf("%s: %s must be on or off, not %d", p.id, TIER_NAMES[t], v))
			case p.kind != .Feature && p.kind != .Helper && v < 1:
				append(&problems, fmt.aprintf("%s: %s must be at least 1, not %d", p.id, TIER_NAMES[t], v))
			}
		}
	}
	return
}

// ---- the sidecar ----------------------------------------------------------------------------------

// The sidecar beside a shader: hud_glow.shader keeps its values in hud_glow.quality.
sidecar_name :: proc(shader: string, allocator := context.allocator) -> string {
	stem := shader
	if dot := strings.last_index_byte(base_name(stem), '.'); dot > 0 {
		stem = stem[:len(stem) - len(base_name(stem)) + dot]
	}
	return fmt.aprintf("%s.quality", stem, allocator = allocator)
}

// The sidecar's text: a few keys, then a block per part with one value per
// tier, lowest first. Readable and edited by hand.
write_sidecar :: proc(plan: Plan, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	n := names_of(plan.name, context.temp_allocator)
	fmt.sbprintf(&b, "# toolgun shader quality for %s\n", plan.shader)
	strings.write_string(&b, "# One value per tier: lowest, low, medium, high. High is the shader as written.\n")
	strings.write_string(&b, "# Change a value and run toolgun again: values you changed are kept, \"suggested\" is toolgun's.\n")
	fmt.sbprintf(&b, "# The game sets the tier with %s (C#: %s.Apply), from the video setting below\n", n.combo, n.attribute)
	fmt.sbprintf(&b, "# or the convar %s (-1 follows the video setting, 0 to 3 forces a tier).\n\n", n.convar)
	fmt.sbprintf(&b, "shader = %s\n", plan.shader)
	fmt.sbprintf(&b, "name = %s\n", plan.name)
	fmt.sbprintf(&b, "mode = %s\n", MODE_NAMES[plan.mode])
	fmt.sbprintf(&b, "follow = %s\n", FOLLOWS[plan.follow].key)
	fmt.sbprintf(&b, "output = %s\n", plan.output)
	for p in plan.parts {
		fmt.sbprintf(&b, "\n[%s]\n", p.id)
		fmt.sbprintf(&b, "kind = %s\n", PART_KIND_NAMES[p.kind])
		fmt.sbprintf(&b, "at = %s:%d\n", p.file, p.line)
		fmt.sbprintf(&b, "values = %s\n", values_text(p.kind, p.values))
		fmt.sbprintf(&b, "suggested = %s\n", values_text(p.kind, p.suggested))
	}
	return strings.to_string(b)
}

values_text :: proc(kind: Part_Kind, values: [Tier]int, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for v, t in values {
		if t != .Lowest {
			strings.write_byte(&b, ' ')
		}
		switch kind {
		case .Feature:
			strings.write_string(&b, v != 0 ? "on" : "off")
		case .Helper:
			strings.write_string(&b, v != 0 ? "full" : "cheap")
		case .Samples, .Steps, .Octaves, .Blur_Kernel, .Parallax, .Iterations:
			strings.write_int(&b, v)
		}
	}
	return strings.to_string(b)
}

// One value per tier from text: numbers, on/off, full/cheap.
parse_values :: proc(text: string) -> (values: [Tier]int, ok: bool) {
	fields := strings.fields(text, context.temp_allocator)
	if len(fields) != 4 {
		return
	}
	for f, k in fields {
		v: int
		switch strings.to_lower(f, context.temp_allocator) {
		case "on", "full", "yes", "true":
			v = 1
		case "off", "cheap", "no", "false":
			v = 0
		case:
			n, is_int := strconv.parse_int(f)
			if !is_int {
				return
			}
			v = n
		}
		values[Tier(k)] = v
	}
	return values, true
}

// Reads a sidecar. Unknown keys are left out; a part's line that does not
// read is an error naming the line.
read_sidecar :: proc(text: string, allocator := context.allocator) -> (plan: Plan, error: string) {
	context.allocator = allocator
	current := -1
	line_number := 0
	for raw in strings.split_lines(text, context.temp_allocator) {
		line_number += 1
		line := strings.trim_space(raw)
		if line == "" || line[0] == '#' {
			continue
		}
		if line[0] == '[' {
			if line[len(line) - 1] != ']' {
				return plan, fmt.aprintf("line %d: a part's name ends with ]", line_number)
			}
			append(&plan.parts, Plan_Part{id = strings.clone(strings.trim_space(line[1:len(line) - 1]))})
			current = len(plan.parts) - 1
			continue
		}
		key, _, value := strings.partition(line, "=")
		key = strings.trim_space(key)
		value = strings.trim_space(value)
		if current < 0 {
			switch key {
			case "shader":
				plan.shader = strings.clone(value)
			case "name":
				plan.name = strings.clone(value)
			case "mode":
				m, ok := parse_mode(value)
				if !ok {
					return plan, fmt.aprintf("line %d: mode is combo or attribute, not %s", line_number, value)
				}
				plan.mode = m
			case "follow":
				f, ok := parse_follow(value)
				if !ok {
					return plan, fmt.aprintf("line %d: follow is one of postprocess, ao, texture, shadows, fog, water or project, not %s", line_number, value)
				}
				plan.follow = f
			case "output":
				plan.output = strings.clone(value)
			}
			continue
		}
		p := &plan.parts[current]
		switch key {
		case "kind":
			for name, k in PART_KIND_NAMES {
				if name == value {
					p.kind = k
				}
			}
		case "values", "suggested":
			v, ok := parse_values(value)
			if !ok {
				return plan, fmt.aprintf("line %d: %s needs four values (lowest, low, medium, high), not \"%s\"", line_number, key, value)
			}
			if key == "values" {
				p.values = v
			} else {
				p.suggested = v
			}
		}
	}
	return plan, ""
}
