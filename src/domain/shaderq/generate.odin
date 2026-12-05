package shaderq

import "core:fmt"
import "core:slice"
import "core:strings"

import "../../formats/hlsl"

// A file the tiers change: the shader, or an include of the project's own.
Generated :: struct {
	unit: int,
	text: string,
}

@(private)
Edit :: struct {
	site: Site,
	text: string,
}

// The plan's tiers written into the shader (and the project includes that
// hold its parts): the tutorial's DynamicCombo( D_<NAME>_QUALITY, 0..3 ) and
// <Name>Quality attribute, each part's values picked by tier. editable says
// which units may change (the engine's own includes may not); renamed gives
// each edited include's new name, for the #include lines that name it.
generate :: proc(program: ^Program, analysis: ^Analysis, plan: Plan, editable: []bool, renamed: []string, allocator := context.allocator) -> (out: [dynamic]Generated, notes: [dynamic]string) {
	context.allocator = allocator
	n := names_of(plan.name, context.temp_allocator)
	edits := make([dynamic]Edit, context.temp_allocator)
	for pp in plan.parts {
		part: ^Part
		for &p in analysis.parts {
			if p.id == pp.id {
				part = &p
			}
		}
		if part == nil {
			append(&notes, fmt.aprintf("%s is in the sidecar but no longer in the shader: left out.", pp.id))
			continue
		}
		part_edits(program, part, pp, plan.mode, n, editable, &edits, &notes)
		twin_code(program, part, pp, &edits)
	}
	// Each edited unit, and the main shader always (it carries the combo).
	touched := make([]bool, len(program.units), context.temp_allocator)
	touched[0] = true
	for e in edits {
		touched[e.site.unit] = true
	}
	for &u, ui in program.units {
		if !touched[ui] {
			continue
		}
		mine := make([dynamic]Edit, context.temp_allocator)
		for e in edits {
			if e.site.unit == ui {
				append(&mine, e)
			}
		}
		// #include lines naming an edited include name its tiered copy.
		for inc in u.includes {
			for other, oi in program.units {
				if oi == 0 || !touched[oi] || renamed[oi] == "" || !strings.has_suffix(other.path, base_name(inc.path)) {
					continue
				}
				if at, ok := include_site(&u, inc, ui); ok {
					old := u.source[at.start:at.end]
					replaced := strings.concatenate({old[:len(old) - len(base_name(inc.path))], base_name(renamed[oi])})
					append(&mine, Edit{at, replaced})
				}
			}
		}
		if ui == 0 {
			if at, ok := header_site(&u); ok {
				append(&mine, Edit{at, header_text(plan, n, u.slang_module)})
			} else if u.slang_module {
				append(&notes, "The Slang module has no surface (a struct of ISurface) to declare the tier in.")
			} else {
				append(&notes, "The shader has no COMMON, PS or CS section to declare the tier in.")
			}
			// The editor makes a C# type of every surface by its struct's name:
			// the tiered copy's needs a name of its own beside the original's.
			if at, name, ok := surface_name_site(&u); ok {
				append(&mine, Edit{at, strings.concatenate({name, "Tiered"})})
			}
		}
		append(&out, Generated{ui, apply_edits(u.source, mine[:], &notes)})
	}
	return
}

// Where an #include's file name is in the source.
@(private)
include_site :: proc(u: ^hlsl.Unit, inc: hlsl.Include, unit: int) -> (site: Site, ok: bool) {
	for t in u.tokens {
		if t.kind != .Directive || t.line != inc.line {
			continue
		}
		at := strings.index(t.text, inc.path)
		if at < 0 {
			return
		}
		return {unit, t.start + at, t.start + at + len(inc.path)}, true
	}
	return
}

// A helper's twin that the shader doesn't have (Shader Graph's triplanar
// reads): its code right after the helper's own, once.
@(private)
twin_code :: proc(program: ^Program, part: ^Part, pp: Plan_Part, edits: ^[dynamic]Edit) {
	if part.kind != .Helper {
		return
	}
	used := false
	for v in pp.values {
		used ||= v == 0
	}
	if !used {
		return
	}
	for h in HELPER_TWINS {
		if h.name != part.id || h.code == "" {
			continue
		}
		u := &program.units[0]
		for f in u.functions {
			if f.name == h.twin {
				return
			}
		}
		for f in u.functions {
			if f.name == h.name && f.owner == "" {
				end := u.tokens[f.last].start + 1
				append(edits, Edit{Site{0, end, end}, twin_for(u, f, h.code)})
				return
			}
		}
	}
}

// A twin's code taking its texture as the helper's own first parameter does
// (Shader Graph writes MaterialTexture2D in a Slang surface, Texture2D in VFX).
@(private)
twin_for :: proc(u: ^hlsl.Unit, f: hlsl.Function, code: string) -> string {
	for k := f.first - 1; k > 0; k -= 1 {
		if u.tokens[k].text != f.name || k + 2 >= len(u.tokens) || u.tokens[k + 1].text != "(" {
			continue
		}
		// The first parameter's tokens up to its name: `in MaterialTexture2D`.
		comma := k + 2
		for comma < f.first && u.tokens[comma].text != "," && u.tokens[comma].text != ")" {
			comma += 1
		}
		if comma - 1 <= k + 2 {
			break
		}
		declared := strings.trim_space(u.source[u.tokens[k + 2].start:u.tokens[comma - 1].start])
		out, _ := strings.replace_all(code, "in Texture2D tTex", fmt.tprintf("%s tTex", declared))
		return out
	}
	return code
}

// Right after COMMON's brace, else PS's, else CS's; in a Slang module, right
// after the brace of its surface (the struct of ISurface Shader Graph writes).
@(private)
header_site :: proc(u: ^hlsl.Unit) -> (site: Site, ok: bool) {
	if u.slang_module {
		for t, i in u.tokens {
			if t.text != "ISurface" {
				continue
			}
			for k := i + 1; k < len(u.tokens); k += 1 {
				if u.tokens[k].text == "{" {
					return {0, u.tokens[k].start + 1, u.tokens[k].start + 1}, true
				}
				if u.tokens[k].text == ";" {
					break
				}
			}
		}
		return
	}
	order := [?]string{"COMMON", "PS", "CS"}
	for name in order {
		for s in u.sections {
			if s.name == name {
				return {0, s.open + 1, s.open + 1}, true
			}
		}
	}
	return
}

// The name of a Slang module's surface: `struct Name : ISurface`.
@(private)
surface_name_site :: proc(u: ^hlsl.Unit) -> (site: Site, name: string, ok: bool) {
	if !u.slang_module {
		return
	}
	for t, i in u.tokens {
		if t.text == "ISurface" && i >= 3 && u.tokens[i - 1].text == ":" && u.tokens[i - 3].text == "struct" {
			n := u.tokens[i - 2]
			return {0, n.start, n.start + len(n.text)}, n.text, true
		}
	}
	return
}

@(private)
header_text :: proc(plan: Plan, n: Names, slang: bool) -> string {
	b := strings.builder_make()
	sidecar := sidecar_name(plan.shader, context.temp_allocator)
	fmt.sbprintf(&b, "\n\t// toolgun shader quality (%s): tier 0 lowest, 1 low, 2 medium, 3 high (as written).\n", sidecar)
	fmt.sbprintf(&b, "\t// The game sets it with %s.Apply (convar %s, else the %s setting).\n", n.attribute, n.convar, FOLLOWS[plan.follow].label)
	q := n.attribute
	if slang {
		// A surface has no dynamic combos: the tier is a specialization
		// constant, so each tier's pipeline folds the picks and drops the rest.
		strings.write_string(&b, "\t// A specialization constant: each tier's pipeline keeps only its own branch of each pick.\n")
		fmt.sbprintf(&b, "\t[Attribute( \"%s\" ), Specialized] int %s = 3;\n", n.attribute, n.attribute)
		fmt.sbprintf(&b, "\t#define %s( lowest, low, medium, high ) ( %s <= 0 ? ( lowest ) : %s == 1 ? ( low ) : %s == 2 ? ( medium ) : ( high ) )\n", n.pick, q, q, q)
		return strings.to_string(b)
	}
	switch plan.mode {
	case .Combo:
		fmt.sbprintf(&b, "\t// %s counts down from High: 0 high (also where nothing sets it), 1 medium, 2 low, 3 lowest.\n", n.combo)
		fmt.sbprintf(&b, "\tDynamicCombo( %s, 0..3, Sys( ALL ) );\n", n.combo)
		fmt.sbprintf(&b, "\tint %s < Attribute( \"%s\" ); Default( 3 ); >;\n", n.attribute, n.attribute)
		labels := [Tier]string{.Lowest = "lowest", .Low = "low", .Medium = "medium", .High = "high"}
		for t in ([?]Tier{.Lowest, .Low, .Medium, .High}) {
			switch t {
			case .Lowest:
				fmt.sbprintf(&b, "\t#if %s == %d\n", n.combo, combo_value(t))
			case .Low, .Medium:
				fmt.sbprintf(&b, "\t#elif %s == %d\n", n.combo, combo_value(t))
			case .High:
				strings.write_string(&b, "\t#else\n")
			}
			fmt.sbprintf(&b, "\t\t#define %s( lowest, low, medium, high ) ( %s )\n", n.pick, labels[t])
		}
		strings.write_string(&b, "\t#endif\n")
	case .Attribute:
		fmt.sbprintf(&b, "\tint %s < Attribute( \"%s\" ); Default( 3 ); >;\n", n.attribute, n.attribute)
		fmt.sbprintf(&b, "\t#define %s( lowest, low, medium, high ) ( %s <= 0 ? ( lowest ) : %s == 1 ? ( low ) : %s == 2 ? ( medium ) : ( high ) )\n", n.pick, q, q, q)
	}
	return strings.to_string(b)
}

// The edits one part makes.
@(private)
part_edits :: proc(program: ^Program, part: ^Part, pp: Plan_Part, mode: Mode, n: Names, editable: []bool, edits: ^[dynamic]Edit, notes: ^[dynamic]string) {
	source :: proc(program: ^Program, s: Site) -> string {
		return program.units[s.unit].source[s.start:s.end]
	}
	can_edit :: proc(editable: []bool, s: Site, id: string, notes: ^[dynamic]string) -> bool {
		if !editable[s.unit] {
			note := fmt.aprintf("%s is in an include of the engine's: left as it is.", id)
			for have in notes^ {
				if have == note {
					return false
				}
			}
			append(notes, note)
			return false
		}
		return true
	}
	// Nothing changes when every tier keeps the value as written.
	same := true
	for v in pp.values {
		same &&= v == part.original
	}
	if same {
		return
	}
	switch part.kind {
	case .Feature:
		if mode == .Attribute {
			append(notes, fmt.aprintf("%s is a feature: only combo mode can turn it off by tier.", part.id))
			return
		}
		condition := tiers_on(pp.values, n.combo)
		for c in part.conditions {
			if !can_edit(editable, c, part.id, notes) {
				continue
			}
			append(edits, Edit{c, fmt.aprintf("( %s && %s )", part.combo, condition)})
		}
	case .Helper:
		// In attribute mode both calls would run; a Slang surface's tier is a
		// specialization constant, so its picks fold to one call per tier.
		if mode == .Attribute && !program.units[0].slang_module {
			append(notes, fmt.aprintf("%s: only combo mode swaps a helper by tier.", part.id))
			return
		}
		twin := ""
		for h in HELPER_TWINS {
			if h.name == part.id {
				twin = h.call
			}
		}
		for call in part.calls {
			if !can_edit(editable, call.call, part.id, notes) {
				continue
			}
			full := source(program, call.call)
			cheap := twin
			for arg, k in call.args {
				cheap, _ = strings.replace_all(cheap, fmt.tprintf("$%d", k + 1), source(program, arg), context.temp_allocator)
			}
			values: [Tier]string
			for v, t in pp.values {
				values[t] = v != 0 ? full : cheap
			}
			append(edits, Edit{call.call, pick(n.pick, values)})
		}
	case .Samples, .Steps, .Octaves, .Blur_Kernel, .Parallax, .Iterations:
		count_edits(program, part, pp, mode, n, editable, edits, notes)
	}
}

// A preprocessor test that holds on the tiers a feature is on at. The combo
// counts down from High (combo_value), so on from a tier up is combo <= its value.
@(private)
tiers_on :: proc(values: [Tier]int, combo: string) -> string {
	first := -1
	monotonic := true
	for v, t in values {
		if v != 0 && first < 0 {
			first = int(t)
		}
		if first >= 0 && v == 0 {
			monotonic = false
		}
	}
	if first < 0 {
		return "0"
	}
	if monotonic {
		return fmt.aprintf("%s <= %d", combo, combo_value(Tier(first)))
	}
	b := strings.builder_make()
	strings.write_string(&b, "( ")
	written := 0
	for v, t in values {
		if v == 0 {
			continue
		}
		if written > 0 {
			strings.write_string(&b, " || ")
		}
		fmt.sbprintf(&b, "%s == %d", combo, combo_value(t))
		written += 1
	}
	strings.write_string(&b, " )")
	return strings.to_string(b)
}

// The combo's value for a tier: it counts down from High, so a material drawn
// where nothing sets the combo (0: a thumbnail, a scene without the system)
// draws as written.
combo_value :: proc(t: Tier) -> int {
	return 3 - int(t)
}

@(private)
pick :: proc(name: string, values: [Tier]string) -> string {
	return fmt.aprintf("%s( %s, %s, %s, %s )", name, values[.Lowest], values[.Low], values[.Medium], values[.High])
}

@(private)
count_edits :: proc(program: ^Program, part: ^Part, pp: Plan_Part, mode: Mode, n: Names, editable: []bool, edits: ^[dynamic]Edit, notes: ^[dynamic]string) {
	text :: proc(program: ^Program, s: Site) -> string {
		return program.units[s.unit].source[s.start:s.end]
	}
	numbers :: proc(pp: Plan_Part, high: string) -> (values: [Tier]string) {
		for v, t in pp.values {
			values[t] = fmt.aprintf("%d", v)
		}
		if pp.values[.High] == pp.original {
			values[.High] = high
		}
		return
	}
	// Loops whose count becomes a run-time value cannot unroll.
	loosen :: proc(part: ^Part, edits: ^[dynamic]Edit) {
		for l in part.loops {
			if l.hint == "unroll" {
				append(edits, Edit{l.hint_site, "[loop]"})
			}
		}
	}
	switch part.source {
	case .Define:
		if !editable[part.value_site.unit] {
			append(notes, fmt.aprintf("%s is defined in an include of the engine's: left as it is.", part.id))
			return
		}
		append(edits, Edit{part.value_site, pick(n.pick, numbers(pp, text(program, part.value_site)))})
		if mode == .Attribute {
			loosen(part, edits)
		}
	case .Constant, .Literal:
		if mode == .Combo && part.source == .Constant {
			if !editable[part.value_site.unit] {
				append(notes, fmt.aprintf("%s is in an include of the engine's: left as it is.", part.id))
				return
			}
			append(edits, Edit{part.value_site, pick(n.pick, numbers(pp, text(program, part.value_site)))})
			return
		}
		if part.source == .Constant {
			// A constant cannot take a run-time value: every use of it does,
			// so a step size worked out from it stays in step with the loop.
			for &u, ui in program.units {
				if !editable[ui] {
					continue
				}
				for t, k in u.tokens {
					if t.kind != .Identifier || t.text != part.id {
						continue
					}
					if next := hlsl.next_token(u.tokens, k); next >= 0 && u.tokens[next].text == "=" {
						continue
					}
					at := Site{ui, t.start, t.start + len(t.text)}
					append(edits, Edit{at, pick(n.pick, numbers(pp, t.text))})
				}
			}
			loosen(part, edits)
			return
		}
		// A number in each loop: the bound that gives the tier's passes.
		for l in part.loops {
			if !editable[l.bound.unit] {
				append(notes, fmt.aprintf("%s is in an include of the engine's: left as it is.", part.id))
				continue
			}
			values: [Tier]string
			for v, t in pp.values {
				b := l.start + f64(l.op == "<=" || l.op == ">=" ? v - 1 : v) * l.step
				values[t] = b == f64(int(b)) ? fmt.aprintf("%d", int(b)) : fmt.aprintf("%v", b)
			}
			if pp.values[.High] == part.original {
				values[.High] = text(program, l.bound)
			}
			append(edits, Edit{l.bound, pick(n.pick, values)})
		}
		if mode == .Attribute {
			loosen(part, edits)
		}
	case .Attribute:
		// Each tier caps what the attribute asks for; High leaves it as it is.
		// A bound held in a local (`int samples = Quality * 4;`) is capped where
		// it is set, so the loop's other uses of it (a step, the divisor of an
		// average) stay in step with the passes it runs.
		capped := make(map[Site]bool, context.temp_allocator)
		for l in part.loops {
			if !editable[l.bound.unit] {
				continue
			}
			site := l.bound
			if init, ok := local_initializer(&program.units[l.unit], l); ok {
				site = init
			}
			if capped[site] {
				continue
			}
			capped[site] = true
			bound := text(program, site)
			values: [Tier]string
			for v, t in pp.values {
				values[t] = fmt.aprintf("min( %s, %d )", bound, v)
			}
			if pp.values[.High] == pp.original {
				values[.High] = bound
			}
			append(edits, Edit{site, pick(n.pick, values)})
		}
	}
}

// Where the local a loop's bound names is set, in its function before the
// loop: the value of `int samples = Quality * 4;`. Not found for a bound that
// is more than one name, or a local that is set again.
@(private)
local_initializer :: proc(u: ^hlsl.Unit, l: Part_Loop) -> (site: Site, ok: bool) {
	loop := u.loops[l.loop]
	if loop.function < 0 {
		return
	}
	name := strings.trim_space(u.source[l.bound.start:l.bound.end])
	if name == "" || !is_identifier(name) {
		return
	}
	f := u.functions[loop.function]
	sets := 0
	for k in f.first ..< f.last {
		t := u.tokens[k]
		if t.kind != .Identifier || t.text != name {
			continue
		}
		next := hlsl.next_token(u.tokens, k)
		if next < 0 {
			continue
		}
		switch u.tokens[next].text {
		case "=":
			prev := hlsl.previous_token(u.tokens, k)
			if k > loop.token || prev < 0 || u.tokens[prev].kind != .Identifier {
				// Set again after it is declared, or in the loop itself.
				return {}, false
			}
			from := hlsl.next_token(u.tokens, next)
			if from < 0 {
				return {}, false
			}
			end := hlsl.statement_end(u.tokens, from)
			if u.tokens[end].text != ";" || end <= from {
				return {}, false
			}
			site = {l.unit, u.tokens[from].start, u.tokens[end - 1].start + len(u.tokens[end - 1].text)}
			sets += 1
		case "+=", "-=", "*=", "/=", "++", "--":
			return {}, false
		}
	}
	return site, sets == 1
}

@(private)
is_identifier :: proc(s: string) -> bool {
	for c, i in s {
		if !(c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (i > 0 && c >= '0' && c <= '9')) {
			return false
		}
	}
	return true
}

// The source with edits made, from its end backwards so offsets hold. An
// edit overlapping another is left out with a note.
@(private)
apply_edits :: proc(source: string, edits: []Edit, notes: ^[dynamic]string) -> string {
	slice.sort_by(edits, proc(a, b: Edit) -> bool {
		return a.site.start < b.site.start || (a.site.start == b.site.start && a.site.end < b.site.end)
	})
	b := strings.builder_make()
	at := 0
	for e in edits {
		if e.site.start < at {
			append(notes, fmt.aprintf("Two changes meet at byte %d: the second was left out.", e.site.start))
			continue
		}
		strings.write_string(&b, source[at:e.site.start])
		strings.write_string(&b, e.text)
		at = e.site.end
	}
	strings.write_string(&b, source[at:])
	return strings.to_string(b)
}
