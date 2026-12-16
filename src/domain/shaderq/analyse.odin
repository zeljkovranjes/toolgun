// Shader quality: what makes an s&box shader expensive (sample loops,
// raymarch steps, blur kernels, noise octaves, parallax, optional features,
// costly helpers), the values each quality tier gives them, the tiered shader
// and the C# that picks a tier from the video settings, as the sbox.game
// tutorial "Writing shaders that respond to Quality Settings" does it.
package shaderq

import "core:fmt"
import "core:strings"

import "../../formats/hlsl"

// The tiers, as the tutorial's DynamicCombo( D_<NAME>_QUALITY, 0..3 ) counts
// them. High is the shader as it was written.
Tier :: enum u8 {
	Lowest,
	Low,
	Medium,
	High,
}

TIER_NAMES := [Tier]string {
	.Lowest = "Lowest",
	.Low    = "Low",
	.Medium = "Medium",
	.High   = "High",
}

Part_Kind :: enum u8 {
	Samples,
	Steps,
	Octaves,
	Blur_Kernel,
	Parallax,
	Iterations,
	Feature,
	Helper,
}

PART_KIND_NAMES := [Part_Kind]string {
	.Samples     = "samples",
	.Steps       = "raymarch steps",
	.Octaves     = "noise octaves",
	.Blur_Kernel = "blur kernel",
	.Parallax    = "parallax steps",
	.Iterations  = "iterations",
	.Feature     = "feature",
	.Helper      = "helper",
}

// Where a count comes from.
Count_Source :: enum u8 {
	Literal,
	Define,
	Constant,
	Attribute,
}

COUNT_SOURCE_NAMES := [Count_Source]string {
	.Literal   = "number in the loop",
	.Define    = "#define",
	.Constant  = "constant",
	.Attribute = "attribute",
}

// A place in a file that a tier changes.
Site :: struct {
	unit:       int,
	start, end: int,
}

// One loop of a part: where its bound is, and whether it unrolls.
Part_Loop :: struct {
	unit, loop: int,
	line:       int,
	// The bound in the condition ("TAPS", "samples").
	bound:      Site,
	hint:       string,
	hint_site:  Site,
	// It stops early: `if ( i >= numSteps ) break;`.
	stops_at:   string,
	// How it counts: from start by step while the counter op the bound; its passes.
	start, step: f64,
	op:         string,
	count:      int,
}

// Something a tier can change: a count (loops share a #define, a constant or
// an attribute), an optional feature, or a helper with a cheaper twin.
Part :: struct {
	id:         string,
	kind:       Part_Kind,
	source:     Count_Source,
	file:       string,
	line:       int,
	// High's value: the count as written, or 1 for a feature that is on.
	original:   int,
	// Where a #define's or constant's value is.
	value_site: Site,
	loops:      [dynamic]Part_Loop,
	// Texture reads in one pass of the loop body, its calls' included.
	taps:       int,
	// Where a feature's #if conditions name its static combo.
	conditions: [dynamic]Site,
	combo:      string,
	// A feature's count parts: loops that run only while it is on.
	holds:      [dynamic]string,
	// A helper's calls and its cheaper twin.
	calls:      [dynamic]Helper_Call,
	twin:       string,
	notes:      [dynamic]string,
}

Helper_Call :: struct {
	call: Site,
	// The arguments, for a twin that takes different ones.
	args: [dynamic]Site,
}

// What a shader is for: it decides which video setting it follows by default.
Shader_Kind :: enum u8 {
	Material,
	Post_Process,
	Sky,
	Water,
	Ui,
	Compute,
}

SHADER_KIND_NAMES := [Shader_Kind]string {
	.Material     = "material",
	.Post_Process = "post process",
	.Sky          = "sky",
	.Water        = "water",
	.Ui           = "UI",
	.Compute      = "compute",
}

// The shader and what it includes, parsed. units[0] is the shader.
Program :: struct {
	units: [dynamic]hlsl.Unit,
	// The units toolgun may write tiers into: the shader and the project's
	// own includes. The engine's are counted, never changed. Empty: only units[0].
	own:     [dynamic]bool,
	// Includes not found, by name.
	missing: [dynamic]string,
}

// Whether unit i is the shader's or the project's own.
is_own :: proc(program: ^Program, i: int) -> bool {
	if i == 0 {
		return true
	}
	return i < len(program.own) && program.own[i]
}

Analysis :: struct {
	kind:        Shader_Kind,
	parts:       [dynamic]Part,
	// Loops left as they are, and why.
	others:      [dynamic]string,
	// Texture reads and loop passes per pixel (or thread) as written.
	taps:        int,
	iterations:  int,
	// The tutorial's own pattern already in the shader: a quality attribute or
	// combo it reads.
	existing:    [dynamic]string,
	entry:       string,
	notes:       [dynamic]string,
}

// The functions that read textures, and how many reads one call makes.
TEXTURE_READS := [?]struct {
	name:  string,
	reads: int,
}{{"Sample", 1}, {"SampleLevel", 1}, {"SampleBias", 1}, {"SampleGrad", 1}, {"SampleCmp", 1}, {"SampleCmpLevelZero", 1}, {"Gather", 1}, {"GatherRed", 1}, {"GatherGreen", 1}, {"GatherBlue", 1}, {"GatherAlpha", 1}, {"Load", 1}, {"Tex2D", 1}, {"Tex2DS", 1}, {"Tex2DLevel", 1}, {"Tex2DLevelS", 1}, {"Tex2DBias", 1}, {"Tex2DBiasS", 1}, {"Tex2DGrad", 1}, {"Tex3D", 1}, {"Tex3DS", 1}, {"Tex3DLevel", 1}, {"Tex3DLevelS", 1}, {"TexCube", 1}, {"TexCubeS", 1}, {"TexCubeLevel", 1}, {"TexCubeLevelS", 1}, {"Tex2DArray", 1}, {"Tex2DArrayS", 1}, {"tex2D", 1}, {"tex2Dlod", 1}, {"texCUBE", 1}}

// Helpers with a cheaper twin of the same use: s&box's procedural noise
// (procedural.hlsl, what Shader Graph's noise nodes call), and Shader Graph's
// triplanar reads, whose twin reads only the axis the surface faces most (the
// same picture where one axis dominates, as on floors and walls: one read for three).
HELPER_TWINS := [?]struct {
	name, twin: string,
	// The twin's call from the helper's arguments ($1, $2…).
	call:       string,
	// The twin's code, written beside the helper's own when the shader has
	// the helper and not the twin; and its texture reads.
	code:       string,
	reads:      int,
}{{"VoronoiNoise", "ValueNoise", "ValueNoise( ( $1 ) * ( $3 ) )", "", 0}, {"Simplex2D", "ValueNoise", "ValueNoise( $1 )", "", 0}, {"TexTriplanar_Color", "TexTriplanar_Color_Dominant", "TexTriplanar_Color_Dominant( $1, $2, $3, $4 )", TRIPLANAR_COLOR_DOMINANT, 1}, {"TexTriplanar_Normal", "TexTriplanar_Normal_Dominant", "TexTriplanar_Normal_Dominant( $1, $2, $3, $4 )", TRIPLANAR_NORMAL_DOMINANT, 1}}

// TexTriplanar_Color with the dominant axis' read only: its projection, sign
// and blend as Shader Graph's, the weight all on the largest.
TRIPLANAR_COLOR_DOMINANT :: `
// toolgun shader quality: TexTriplanar_Color reading only the axis the surface faces most.
float4 TexTriplanar_Color_Dominant( in Texture2D tTex, in SamplerState sSampler, float3 vPosition, float3 vNormal )
{
	float3 n = abs( vNormal );
	float3 axisSign = vNormal < 0 ? -1 : 1;
	if ( n.x >= n.y && n.x >= n.z ) return tTex.Sample( sSampler, float2( vPosition.y * axisSign.x, vPosition.z ) );
	if ( n.y >= n.z ) return tTex.Sample( sSampler, float2( vPosition.x * axisSign.y, vPosition.z ) );
	return tTex.Sample( sSampler, float2( vPosition.x * -axisSign.z, vPosition.y ) );
}
`

// TexTriplanar_Normal the same way: the dominant axis' normal, whitened as Shader Graph's.
TRIPLANAR_NORMAL_DOMINANT :: `
// toolgun shader quality: TexTriplanar_Normal reading only the axis the surface faces most.
float3 TexTriplanar_Normal_Dominant( in Texture2D tTex, in SamplerState sSampler, float3 vPosition, float3 vNormal )
{
	float3 n = abs( vNormal );
	float3 axisSign = vNormal < 0 ? -1 : 1;
	if ( n.x >= n.y && n.x >= n.z )
	{
		float3 t = DecodeNormal( tTex.Sample( sSampler, float2( vPosition.y * axisSign.x, vPosition.z ) ).xyz );
		t.x *= axisSign.x;
		return normalize( float3( t.xy + vNormal.yz, vNormal.x ).zxy );
	}
	if ( n.y >= n.z )
	{
		float3 t = DecodeNormal( tTex.Sample( sSampler, float2( vPosition.x * axisSign.y, vPosition.z ) ).xyz );
		t.x *= axisSign.y;
		return normalize( float3( t.xy + vNormal.xz, vNormal.y ).xzy );
	}
	float3 t = DecodeNormal( tTex.Sample( sSampler, float2( vPosition.x * -axisSign.z, vPosition.y ) ).xyz );
	t.x *= -axisSign.z;
	return normalize( float3( t.xy + vNormal.xy, vNormal.z ) );
}
`

// Loops shorter than this, with no texture reads and nothing inside, are left alone.
SMALL_LOOP :: 4
// What a loop with a count found only at run time (lights, probe volumes) is
// taken to run, for the totals: once, so the totals are a floor, never a guess.
UNKNOWN_COUNT :: 1

// The analysis of the shader in program.units[0].
analyse :: proc(program: ^Program, allocator := context.allocator) -> (a: Analysis) {
	context.allocator = allocator
	main := &program.units[0]
	a.kind = shader_kind(main)
	a.entry = entry_point(program)
	ctx := Context{program = program, cost = make(map[string]Cost, context.temp_allocator), visiting = make(map[string]bool, context.temp_allocator)}
	// Every loop's count, and the parts they make.
	for u, ui in program.units {
		if !is_own(program, ui) {
			continue
		}
		for _, li in u.loops {
			count := loop_count(&ctx, ui, li)
			loop_part(&ctx, &a, ui, li, count)
		}
	}
	features(&ctx, &a)
	helpers(&ctx, &a)
	existing_quality(program, &a)
	if a.entry != "" {
		c := function_cost(&ctx, a.entry)
		a.taps, a.iterations = c.taps, c.iterations
	}
	if len(program.missing) > 0 {
		append(&a.notes, fmt.aprintf("Not found, so not counted: %s.", strings.join(program.missing[:], ", ", context.temp_allocator)))
	}
	if main.slang != .None && !specialized(main) {
		append(&a.notes, "This Slang file has no supported shader entry. Open its .shader rather than an imported library to write tiers.")
	}
	return
}

// Whether a unit is a Slang surface: a module with a struct of ISurface, as
// Shader Graph writes beside a graph.
is_surface :: proc(u: ^hlsl.Unit) -> bool {
	if u.slang != .Surface {
		return false
	}
	for t, i in u.tokens {
		if t.text == "ISurface" && i > 0 && u.tokens[i - 1].text == ":" {
			return true
		}
	}
	return false
}

// Typed modules bind draw attributes rather than VFX combos.
specialized :: proc(u: ^hlsl.Unit) -> bool {
	return u.slang == .Post || u.slang == .Compute || u.slang == .Pass || u.slang == .Standalone || is_surface(u)
}

// The kind of shader, from its sections, attributes and file name.
shader_kind :: proc(u: ^hlsl.Unit) -> Shader_Kind {
	if u.slang == .Post {
		return .Post_Process
	}
	if u.slang == .Compute {
		return .Compute
	}
	if u.slang == .Standalone {
		for f in u.functions {
			if f.name == "MainCs" {
				return .Compute
			}
		}
	}
	lower := strings.to_lower(u.path, context.temp_allocator)
	name := lower[strings.last_index_byte(lower, '/') + 1:]
	has_ps, has_cs := false, false
	for s in u.sections {
		has_ps ||= s.name == "PS"
		has_cs ||= s.name == "CS"
	}
	for at in u.attributes {
		if at.key == "ColorBuffer" {
			return .Post_Process
		}
	}
	switch {
	case has_cs && !has_ps:
		return .Compute
	case strings.contains(lower, "postprocess") || strings.has_prefix(name, "pp_") || strings.contains(name, "post_process"):
		return .Post_Process
	case strings.contains(name, "sky"):
		return .Sky
	case strings.contains(name, "water"):
		return .Water
	case strings.has_prefix(name, "ui_") || strings.contains(lower, "/ui/") || strings.contains(name, "hud"):
		return .Ui
	}
	return .Material
}

// The function a pixel (or a compute thread) starts in.
entry_point :: proc(program: ^Program) -> string {
	entries := [?]string{"MainPs", "MainCs", "Shade", "Evaluate", "MainVs"}
	for name in entries {
		for u in program.units {
			for f in u.functions {
				if f.name == name {
					return name
				}
			}
		}
	}
	return ""
}

@(private)
Context :: struct {
	program:  ^Program,
	cost:     map[string]Cost,
	visiting: map[string]bool,
	// A tier's counts: unit and loop to how many passes.
	override: map[[2]int]int,
	// Calls and loops by unit and first token; the units indexed so far.
	call_at, loop_at: map[[2]int]int,
	indexed:  map[int]bool,
}

// What a pixel costs at each tier of a plan: its counts' passes and the
// texture reads of features that are on.
tier_costs :: proc(program: ^Program, analysis: ^Analysis, plan: Plan) -> (costs: [Tier]Cost) {
	if analysis.entry == "" {
		return
	}
	for t in Tier {
		ctx := Context{program = program, cost = make(map[string]Cost, context.temp_allocator), visiting = make(map[string]bool, context.temp_allocator), override = make(map[[2]int]int, context.temp_allocator)}
		off_taps, off_passes := 0, 0
		// The tier's counts first: a feature's or helper's reads are what they
		// cost with the loops in them already at this tier.
		for pp in plan.parts {
			for p in analysis.parts {
				if p.id != pp.id {
					continue
				}
				#partial switch p.kind {
				case .Samples, .Steps, .Octaves, .Blur_Kernel, .Parallax, .Iterations:
					for l in p.loops {
						// Literal parts count passes; the others scale the loop's passes
						// by their own value (a cap never above as written).
						v := pp.values[t]
						if p.source != .Literal && p.original > 0 {
							v = max(1, l.count * min(v, p.source == .Attribute ? p.original : v) / p.original)
						}
						ctx.override[{l.unit, l.loop}] = v
					}
				}
			}
		}
		for pp in plan.parts {
			if pp.values[t] != 0 {
				continue
			}
			for p in analysis.parts {
				if p.id != pp.id {
					continue
				}
				#partial switch p.kind {
				case .Feature:
					off := feature_cost(&ctx, p.combo)
					off_taps += off.taps
					off_passes += off.iterations
				case .Helper:
					// A tier on the twin reads the twin's, not the helper's, per call.
					for h in HELPER_TWINS {
						if h.name == p.id {
							helper := function_cost(&ctx, h.name).taps
							twin := h.code != "" ? h.reads : function_cost(&ctx, h.twin).taps
							off_taps += len(p.calls) * max(0, helper - twin)
						}
					}
				}
			}
		}
		// What a turned-off feature reads and loops is gone from both rows, its
		// parallax with it: the two stay consistent.
		c := function_cost(&ctx, analysis.entry)
		c.taps = max(0, c.taps - off_taps)
		c.iterations = max(0, c.iterations - off_passes)
		costs[t] = c
	}
	return
}


// What running something once costs: texture reads and loop passes.
Cost :: struct {
	taps, iterations: int,
}

// A loop's count, where it comes from, and whether it was found.
Count :: struct {
	value:    int,
	found:    bool,
	source:   Count_Source,
	// The #define, constant or attribute that sets it, and where.
	name:     string,
	unit:     int,
	site:     Site,
	// The bound's tokens in the condition, and what they come to; the
	// #define's or constant's own value.
	bound:    [2]int,
	bound_value:  f64,
	source_value: f64,
	start, step:  f64,
	op:           string,
	// It stops early when the counter reaches this.
	stops_at: string,
	why:      string,
}

// The value an expression's tokens give, through #defines, constants and
// attributes' defaults; the one name that sets it, when there is one.
@(private)
Value :: struct {
	value:  f64,
	ok:     bool,
	source: Count_Source,
	name:   string,
	unit:   int,
	site:   Site,
	// The named value's own value (a #define's, a constant's).
	source_value: f64,
	// Names it reads, and whether any is only known at run time.
	runtime: bool,
}

@(private)
evaluate :: proc(ctx: ^Context, unit, function: int, tokens: []hlsl.Token, from, to: int, depth := 0) -> (v: Value) {
	if depth > 8 || from >= to {
		return
	}
	p := Expression{ctx = ctx, unit = unit, function = function, tokens = tokens, at = from, to = to, depth = depth}
	v = expression(&p)
	if p.at != to {
		v.ok = false
	}
	return
}

@(private)
Expression :: struct {
	ctx:              ^Context,
	unit, function:   int,
	tokens:           []hlsl.Token,
	at, to, depth:    int,
	// The single named value the expression reads, if one.
	name:             string,
	source:           Count_Source,
	site:             Site,
	name_unit:        int,
	name_value:       f64,
	names:            int,
	runtime:          bool,
}

@(private)
expression :: proc(p: ^Expression) -> Value {
	v := term(p)
	for p.at < p.to && (p.tokens[p.at].text == "+" || p.tokens[p.at].text == "-") {
		op := p.tokens[p.at].text
		p.at += 1
		w := term(p)
		v.ok = v.ok && w.ok
		v.value = op == "+" ? v.value + w.value : v.value - w.value
	}
	return finish(p, v)
}

@(private)
finish :: proc(p: ^Expression, v: Value) -> Value {
	out := v
	out.runtime = p.runtime
	if p.names == 1 {
		out.name, out.source, out.site, out.unit, out.source_value = p.name, p.source, p.site, p.name_unit, p.name_value
	} else {
		out.name = ""
	}
	return out
}

@(private)
term :: proc(p: ^Expression) -> Value {
	v := factor(p)
	for p.at < p.to && (p.tokens[p.at].text == "*" || p.tokens[p.at].text == "/") {
		op := p.tokens[p.at].text
		p.at += 1
		w := factor(p)
		v.ok = v.ok && w.ok
		if op == "*" {
			v.value *= w.value
		} else if w.value != 0 {
			v.value /= w.value
		} else {
			v.ok = false
		}
	}
	return v
}

@(private)
factor :: proc(p: ^Expression) -> Value {
	if p.at >= p.to {
		return {}
	}
	t := p.tokens[p.at]
	switch t.kind {
	case .Number:
		p.at += 1
		n, ok := hlsl.parse_number(t.text)
		return {value = n, ok = ok, source = .Literal}
	case .Punct:
		switch t.text {
		case "(":
			close := hlsl.matching(p.tokens, p.at)
			if close < 0 || close > p.to {
				p.at = p.to
				return {}
			}
			// A cast: ( float ) x.
			if close == p.at + 2 && hlsl.is_type_name(p.tokens[p.at + 1].text) {
				p.at = close + 1
				return factor(p)
			}
			inner := Expression{ctx = p.ctx, unit = p.unit, function = p.function, tokens = p.tokens, at = p.at + 1, to = close, depth = p.depth}
			v := expression(&inner)
			v.ok = v.ok && inner.at == close
			merge(p, &inner)
			p.at = close + 1
			return v
		case "-":
			p.at += 1
			v := factor(p)
			v.value = -v.value
			return v
		case "+":
			p.at += 1
			return factor(p)
		}
	case .Identifier:
		// A cast or constructor: float( x ), int( x ).
		if hlsl.is_type_name(t.text) && p.at + 1 < p.to && p.tokens[p.at + 1].text == "(" {
			p.at += 1
			return factor(p)
		}
		if p.at + 1 < p.to && p.tokens[p.at + 1].text == "(" {
			// A call: min, max, clamp of known values; anything else is run time.
			return call_value(p, t.text)
		}
		p.at += 1
		return name_value(p, t)
	case .String, .Directive:
	}
	p.at = p.to
	return {}
}

@(private)
merge :: proc(p: ^Expression, inner: ^Expression) {
	p.runtime ||= inner.runtime
	if inner.names > 0 {
		if p.names == 0 {
			p.name, p.source, p.site, p.name_unit, p.name_value = inner.name, inner.source, inner.site, inner.name_unit, inner.name_value
		}
		p.names += inner.names
	}
}

@(private)
call_value :: proc(p: ^Expression, name: string) -> Value {
	open := p.at + 1
	close := hlsl.matching(p.tokens, open)
	if close < 0 || close > p.to {
		p.at = p.to
		return {}
	}
	p.at = close + 1
	values := make([dynamic]Value, context.temp_allocator)
	depth, start := 0, open + 1
	for k in open + 1 ..= close {
		x := p.tokens[k]
		if k == close || (x.text == "," && depth == 0) {
			inner := Expression{ctx = p.ctx, unit = p.unit, function = p.function, tokens = p.tokens, at = start, to = k, depth = p.depth}
			v := expression(&inner)
			v.ok = v.ok && inner.at == k
			merge(p, &inner)
			append(&values, v)
			start = k + 1
			continue
		}
		if x.text == "(" || x.text == "[" {
			depth += 1
		} else if x.text == ")" || x.text == "]" {
			depth -= 1
		}
	}
	all_ok := len(values) > 0
	for v in values {
		all_ok &&= v.ok
	}
	if !all_ok {
		p.runtime = true
		return {}
	}
	switch name {
	case "min":
		if len(values) == 2 {
			return {value = min(values[0].value, values[1].value), ok = true}
		}
	case "max":
		if len(values) == 2 {
			return {value = max(values[0].value, values[1].value), ok = true}
		}
	case "clamp":
		if len(values) == 3 {
			return {value = clamp(values[0].value, values[1].value, values[2].value), ok = true}
		}
	case "floor":
		if len(values) == 1 {
			return {value = f64(int(values[0].value)), ok = true}
		}
	}
	p.runtime = true
	return {}
}

// A name's value: a #define, a constant, an attribute's default, or a local
// variable set before (int samples = Quality * 4;).
@(private)
name_value :: proc(p: ^Expression, t: hlsl.Token) -> Value {
	ctx := p.ctx
	note :: proc(p: ^Expression, name: string, source: Count_Source, unit: int, site: Site, value: f64) {
		if p.names == 0 {
			p.name, p.source, p.site, p.name_unit, p.name_value = name, source, site, unit, value
		}
		p.names += 1
	}
	// A local variable: its last assignment before here in the function.
	if p.function >= 0 {
		u := &ctx.program.units[p.unit]
		f := u.functions[p.function]
		for k := p.at - 2; k >= f.first; k -= 1 {
			x := u.tokens[k]
			if x.kind != .Identifier || x.text != t.text || k + 1 >= len(u.tokens) || u.tokens[k + 1].text != "=" {
				continue
			}
			end := hlsl.statement_end(u.tokens, k + 2)
			if end <= k + 2 || end >= p.at - 1 {
				continue
			}
			inner := Expression{ctx = ctx, unit = p.unit, function = p.function, tokens = u.tokens, at = k + 2, to = end, depth = p.depth + 1}
			if p.depth > 6 {
				break
			}
			v := expression(&inner)
			v.ok = v.ok && inner.at == end
			merge(p, &inner)
			return v
		}
	}
	for &u, ui in ctx.program.units {
		for d in u.defines {
			if d.name != t.text || d.function_like {
				continue
			}
			inner_tokens := hlsl.tokenize(d.value, context.temp_allocator)
			v := evaluate(ctx, ui, -1, inner_tokens, 0, len(inner_tokens), p.depth + 1)
			if v.name != "" {
				// A define of a define: the inner one sets it.
				note(p, v.name, v.source, v.unit, v.site, v.source_value)
			} else {
				note(p, d.name, .Define, ui, {ui, d.value_start, d.value_end}, v.value)
			}
			p.runtime ||= v.runtime
			return {value = v.value, ok = v.ok}
		}
		for c in u.constants {
			if c.name != t.text || (c.function >= 0 && !(ui == p.unit && c.function == p.function)) {
				continue
			}
			inner_tokens := hlsl.tokenize(c.value, context.temp_allocator)
			v := evaluate(ctx, ui, -1, inner_tokens, 0, len(inner_tokens), p.depth + 1)
			note(p, c.name, .Constant, ui, {ui, c.value_start, c.value_end}, v.value)
			return {value = v.value, ok = v.ok}
		}
		for at in u.attributes {
			if at.name != t.text {
				continue
			}
			n, ok := hlsl.parse_number(at.default_value)
			note(p, at.name, .Attribute, ui, {}, n)
			p.runtime = true
			return {value = n, ok = ok}
		}
	}
	// A struct member, an argument, a function: known only at run time.
	p.runtime = true
	p.names += 1
	return {}
}

// How many times loop li of unit ui runs, and what sets that.
@(private)
loop_count :: proc(ctx: ^Context, ui, li: int) -> (c: Count) {
	u := &ctx.program.units[ui]
	l := u.loops[li]
	c.unit = ui
	if l.kind != .For || l.variable == "" {
		c.why = l.kind == .For ? "its counter could not be read" : "a while loop: it stops on a condition"
		return
	}
	tokens := u.tokens
	// The start: int i = START.
	start := 0.0
	for k in l.init[0] ..< l.init[1] {
		if tokens[k].text == "=" {
			v := evaluate(ctx, ui, l.function, tokens, k + 1, l.init[1])
			if !v.ok {
				c.why = "its start is set at run time"
				return
			}
			start = v.value
			break
		}
	}
	// The condition: i < BOUND, i <= BOUND, BOUND > i…
	op := ""
	bound: [2]int
	for k in l.cond[0] ..< l.cond[1] {
		x := tokens[k].text
		if x == "<" || x == "<=" || x == ">" || x == ">=" || x == "!=" {
			op = x
			if k == l.cond[0] + 1 && tokens[l.cond[0]].text == l.variable {
				bound = {k + 1, l.cond[1]}
			} else if k == l.cond[1] - 2 && tokens[l.cond[1] - 1].text == l.variable {
				bound = {l.cond[0], k}
				// BOUND > i is i < BOUND.
				switch op {
				case "<":
					op = ">"
				case "<=":
					op = ">="
				case ">":
					op = "<"
				case ">=":
					op = "<="
				}
			}
			break
		}
	}
	if op == "" || bound[0] >= bound[1] {
		c.why = "its condition is not a plain bound"
		return
	}
	c.bound = bound
	b := evaluate(ctx, ui, l.function, tokens, bound[0], bound[1])
	c.name, c.source, c.site, c.source_value = b.name, b.source, b.site, b.source_value
	if b.name != "" {
		c.unit = b.unit
	}
	// The step: i++, ++i, i += N, i--, i -= N.
	step := 0.0
	step_text := hlsl.text_of(u, l.step[0], l.step[1])
	switch {
	case strings.contains(step_text, "++"):
		step = 1
	case strings.contains(step_text, "--"):
		step = -1
	case:
		for k in l.step[0] ..< l.step[1] {
			if tokens[k].text == "+=" || tokens[k].text == "-=" {
				v := evaluate(ctx, ui, l.function, tokens, k + 1, l.step[1])
				if v.ok {
					step = tokens[k].text == "+=" ? v.value : -v.value
				}
			}
		}
	}
	if step == 0 {
		c.why = "its step could not be read"
		return
	}
	c.stops_at = early_stop(u, l)
	if !b.ok {
		c.why = fmt.aprintf("its bound (%s) is known only at run time", hlsl.text_of(u, bound[0], bound[1]))
		return
	}
	n := 0.0
	switch op {
	case "<", "!=":
		n = (b.value - start) / step
		n = f64(int(n + 0.999999))
	case "<=":
		n = f64(int((b.value - start) / step + 1e-6)) + 1
	case ">":
		n = (start - b.value) / -step
		n = f64(int(n + 0.999999))
	case ">=":
		n = f64(int((start - b.value) / -step + 1e-6)) + 1
	}
	if n < 0 {
		n = 0
	}
	c.value = int(n)
	c.bound_value, c.start, c.step, c.op = b.value, start, step, op
	c.found = true
	return
}

// `if ( i >= X ) break;` as a loop body's first statement: what X is.
@(private)
early_stop :: proc(u: ^hlsl.Unit, l: hlsl.Loop) -> string {
	tokens := u.tokens
	k := l.body[0]
	if k < len(tokens) && tokens[k].text == "{" {
		k += 1
	}
	if k + 1 >= len(tokens) || tokens[k].text != "if" || tokens[k + 1].text != "(" {
		return ""
	}
	close := hlsl.matching(tokens, k + 1)
	if close < 0 {
		return ""
	}
	after := hlsl.next_token(tokens, close)
	if after >= 0 && tokens[after].text == "{" {
		after += 1
	}
	if after < 0 || after >= len(tokens) || tokens[after].text != "break" {
		return ""
	}
	cond := hlsl.text_of(u, k + 2, close)
	ops := [?]string{">=", ">"}
	for op in ops {
		if i := strings.index(cond, op); i >= 0 && strings.trim_space(cond[:i]) == l.variable {
			return strings.trim_space(cond[i + len(op):])
		}
	}
	return ""
}

// What one call of a function costs, its loops counted.
@(private)
function_cost :: proc(ctx: ^Context, name: string, qualifier := "", caller_owner := "") -> Cost {
	key := qualifier != "" ? strings.concatenate({qualifier, "::", name}, context.temp_allocator) : caller_owner != "" ? strings.concatenate({caller_owner, ".", name}, context.temp_allocator) : name
	if c, ok := ctx.cost[key]; ok {
		return c
	}
	if ctx.visiting[key] {
		return {}
	}
	ctx.visiting[key] = true
	defer delete_key(&ctx.visiting, key)
	// Owner::Name is that owner's; a plain call prefers its own struct's
	// method, then a free function, then any of the name.
	pass_matches :: proc(f: hlsl.Function, name, qualifier, caller_owner: string, pass: int) -> bool {
		if f.name != name {
			return false
		}
		switch pass {
		case 0:
			return qualifier != "" ? f.owner == qualifier : f.owner == caller_owner && caller_owner != ""
		case 1:
			return qualifier == "" && f.owner == ""
		}
		return true
	}
	best: Cost
	found := false
	for pass in 0 ..< 3 {
		for &u, ui in ctx.program.units {
			for f, fi in u.functions {
				if !pass_matches(f, name, qualifier, caller_owner, pass) {
					continue
				}
				found = true
				c := body_cost(ctx, ui, fi, f.first, f.last, -1)
				// Overloads and #if branches: the dearest counts.
				if c.taps + c.iterations > best.taps + best.iterations {
					best = c
				}
			}
		}
		if found {
			break
		}
	}
	if found {
		ctx.cost[key] = best
	}
	return best
}

// The cost of tokens [from, to) of a function on its dearest path: its
// calls and loops, each loop's body times its count, and of an if and its
// else only the dearer branch (a pixel runs one of them, never both).
@(private)
body_cost :: proc(ctx: ^Context, ui, fi, from, to, parent: int) -> (c: Cost) {
	u := &ctx.program.units[ui]
	index_unit(ctx, ui)
	for i := from; i < to; i += 1 {
		t := u.tokens[i]
		if li, ok := ctx.loop_at[{ui, i}]; ok {
			l := u.loops[li]
			if l.function == fi && l.parent == parent && l.body[1] <= to {
				count := loop_count(ctx, ui, li)
				n := count.found ? count.value : UNKNOWN_COUNT
				if v, over := ctx.override[{ui, li}]; over {
					n = v
				}
				inner := body_cost(ctx, ui, fi, l.token, l.body[1], li)
				c.taps += n * inner.taps
				c.iterations += n * (1 + inner.iterations)
				i = l.body[1] - 1
				continue
			}
		}
		if t.kind == .Identifier && t.text == "if" {
			open := hlsl.next_token(u.tokens, i)
			close := open >= 0 && u.tokens[open].text == "(" ? hlsl.matching(u.tokens, open) : -1
			branch := close >= 0 ? hlsl.next_token(u.tokens, close) : -1
			if branch >= 0 && branch < to {
				end := min(hlsl.statement_end(u.tokens, branch), to - 1)
				c = add_cost(c, body_cost(ctx, ui, fi, open, close + 1, parent))
				dearest := body_cost(ctx, ui, fi, branch, end + 1, parent)
				// else if … chains: the rest of the chain is one statement whose own if takes its dearest.
				if e := hlsl.next_token(u.tokens, end); e >= 0 && e < to && u.tokens[e].text == "else" {
					if b := hlsl.next_token(u.tokens, e); b >= 0 && b < to {
						end = min(hlsl.statement_end(u.tokens, b), to - 1)
						other := body_cost(ctx, ui, fi, b, end + 1, parent)
						if other.taps + other.iterations > dearest.taps + dearest.iterations {
							dearest = other
						}
					}
				}
				c = add_cost(c, dearest)
				i = end
				continue
			}
		}
		ci, ok := ctx.call_at[{ui, i}]
		if !ok {
			continue
		}
		call := u.calls[ci]
		if call.function != fi || call.loop != parent {
			continue
		}
		if u.slang == .Post && call.object != "" {
			switch call.name {
			case "SceneColor", "Scene", "Depth", "WorldPosition":
				c.taps += 1
				continue
			}
		}
		reads := reads_of(call.name)
		c.taps += reads
		if reads == 0 && call.object == "" {
			c = add_cost(c, function_cost(ctx, call.name, call.qualifier, fi >= 0 ? u.functions[fi].owner : ""))
		}
	}
	return
}

@(private)
add_cost :: proc(a, b: Cost) -> Cost {
	return {a.taps + b.taps, a.iterations + b.iterations}
}

// Calls and loops of a unit by their first token, for body_cost's walk.
@(private)
index_unit :: proc(ctx: ^Context, ui: int) {
	if ctx.indexed == nil {
		ctx.indexed = make(map[int]bool, context.temp_allocator)
		ctx.call_at = make(map[[2]int]int, context.temp_allocator)
		ctx.loop_at = make(map[[2]int]int, context.temp_allocator)
	}
	if ctx.indexed[ui] {
		return
	}
	ctx.indexed[ui] = true
	u := &ctx.program.units[ui]
	for call, ci in u.calls {
		ctx.call_at[{ui, call.token}] = ci
	}
	for l, li in u.loops {
		ctx.loop_at[{ui, l.token}] = li
	}
}

reads_of :: proc(name: string) -> int {
	for r in TEXTURE_READS {
		if r.name == name {
			return r.reads
		}
	}
	return 0
}

@(private)
loop_part :: proc(ctx: ^Context, a: ^Analysis, ui, li: int, count: Count) {
	u := &ctx.program.units[ui]
	l := u.loops[li]
	function := l.function >= 0 ? u.functions[l.function].name : ""
	inner := body_cost(ctx, ui, l.function, l.token, l.body[1], li)
	where_ := fmt.aprintf("%s:%d", base_name(u.path), l.line)
	if !count.found {
		append(&a.others, fmt.aprintf("%s in %s: %s", where_, function, count.why))
		return
	}
	if count.value < SMALL_LOOP && inner.taps == 0 {
		append(&a.others, fmt.aprintf("%s in %s: %d passes, nothing costly inside", where_, function, count.value))
		return
	}
	if count.value < 2 {
		append(&a.others, fmt.aprintf("%s in %s: runs once", where_, function))
		return
	}
	nested := false
	for other in u.loops {
		nested ||= other.parent == li
	}
	id := count.name
	source := count.source
	if id == "" || source == .Literal {
		source = .Literal
		id = fmt.aprintf("%s.%s", function != "" ? function : "loop", l.variable)
	}
	pl := Part_Loop{unit = ui, loop = li, line = l.line, bound = {ui, u.tokens[count.bound[0]].start, token_end(u, count.bound[1] - 1)}, hint = l.hint, stops_at = count.stops_at, start = count.start, step = count.step, op = count.op, count = count.value}
	if l.hint_from >= 0 {
		pl.hint_site = {ui, u.tokens[l.hint_from].start, token_end(u, l.hint_to - 1)}
	}
	// Loops sharing a #define, constant or attribute are one part.
	for &p in a.parts {
		if p.id == id && p.kind != .Feature && p.kind != .Helper {
			if source == .Literal && p.original != count.value {
				break
			}
			append(&p.loops, pl)
			p.taps = max(p.taps, inner.taps)
			return
		}
	}
	// Two loops in one function with the same counter and their own numbers.
	for p in a.parts {
		if p.id == id {
			id = fmt.aprintf("%s@%d", id, l.line)
			break
		}
	}
	// A part's values are its #define's or constant's own, the bound an
	// attribute caps, or the passes of a loop with a number in it.
	original := count.value
	switch source {
	case .Define, .Constant:
		original = int(count.source_value + 0.5)
	case .Attribute:
		original = int(count.bound_value + 0.5)
	case .Literal:
	}
	p := Part{id = id, source = source, file = u.path, line = l.line, original = original, taps = inner.taps}
	if source == .Define || source == .Constant {
		p.value_site = count.site
		p.file = ctx.program.units[count.site.unit].path
		p.line = line_at(ctx.program.units[count.site.unit].source, count.site.start)
	}
	if source == .Literal {
		// The literal itself is the bound.
		p.value_site = pl.bound
	}
	append(&p.loops, pl)
	p.kind = guess_kind(function, l.variable, count.name, inner.taps, nested)
	if count.stops_at != "" {
		append(&p.notes, fmt.aprintf("Stops early once the counter reaches %s: the count caps it.", count.stops_at))
	}
	if source == .Attribute {
		append(&p.notes, fmt.aprintf("Set at run time by the attribute %s (default %d): each tier caps it.", count.name, original))
	}
	append(&a.parts, p)
}

@(private)
token_end :: proc(u: ^hlsl.Unit, token: int) -> int {
	t := u.tokens[token]
	return t.start + len(t.text)
}

base_name :: proc(path: string) -> string {
	slash := max(strings.last_index_byte(path, '/'), strings.last_index_byte(path, '\\'))
	return path[slash + 1:]
}

// The line (from 1) of a byte offset.
line_at :: proc(source: string, offset: int) -> int {
	return strings.count(source[:min(offset, len(source))], "\n") + 1
}

// What a loop does, from the words around it.
@(private)
guess_kind :: proc(function, variable, bound: string, taps: int, nested: bool) -> Part_Kind {
	words := strings.to_lower(strings.concatenate({function, " ", variable, " ", bound}, context.temp_allocator), context.temp_allocator)
	has :: proc(words: string, keys: ..string) -> bool {
		for k in keys {
			if strings.contains(words, k) {
				return true
			}
		}
		return false
	}
	switch {
	case has(words, "octave", "fbm"):
		return .Octaves
	case has(words, "pom", "parallax"):
		return .Parallax
	case has(words, "blur", "kernel", "gauss", "glow", "bloom", "tap"):
		return .Blur_Kernel
	case has(words, "step", "march", "ray", "trace"):
		return .Steps
	case taps > 0 || has(words, "sample"):
		return .Samples
	}
	return .Iterations
}

// Static combos of on/off features whose #if regions read textures or loop.
@(private)
features :: proc(ctx: ^Context, a: ^Analysis) {
	main := &ctx.program.units[0]
	for c in main.combos {
		if c.kind != .Static || c.low != 0 || c.high != 1 || render_mode(c.name) || render_mode(c.feature) {
			continue
		}
		p := Part{id = c.feature != "" ? c.feature : c.name, kind = .Feature, file = main.path, line = c.line, original = 1, combo = c.name}
		for &u, ui in ctx.program.units {
			for r in u.regions {
				if r.directive != "if" && r.directive != "elif" {
					continue
				}
				if at := word_in(r.condition, c.name); at >= 0 {
					append(&p.conditions, Site{ui, r.cond_start + at, r.cond_start + at + len(c.name)})
				}
			}
		}
		p.taps = feature_cost(ctx, c.name).taps
		if len(p.conditions) == 0 || p.taps == 0 {
			continue
		}
		// The count parts whose loops run inside it: its cost moves with theirs.
		whole := feature_cost(ctx, c.name).iterations
		for q in a.parts {
			if q.kind == .Feature || q.kind == .Helper || len(q.loops) == 0 {
				continue
			}
			probe := Context{program = ctx.program, cost = make(map[string]Cost, context.temp_allocator), visiting = make(map[string]bool, context.temp_allocator), override = make(map[[2]int]int, context.temp_allocator)}
			for l in q.loops {
				probe.override[{l.unit, l.loop}] = 1
			}
			if feature_cost(&probe, c.name).iterations != whole {
				append(&p.holds, q.id)
			}
		}
		if len(p.holds) > 0 {
			append(&p.notes, fmt.aprintf("A material turns it on with %s; %s run only while it is on, so it turns off only at the lowest tier.", p.id, strings.join(p.holds[:], ", ", context.temp_allocator)))
		} else {
			append(&p.notes, fmt.aprintf("A material turns it on with %s; the tiers below its first can turn it off.", p.id))
		}
		append(&a.parts, p)
	}
}

// What a feature's #if branches read, with the loops in them at the counts
// ctx holds.
@(private)
feature_cost :: proc(ctx: ^Context, combo: string) -> (c: Cost) {
	for &u, ui in ctx.program.units {
		for r in u.regions {
			if (r.directive == "if" || r.directive == "elif") && word_in(r.condition, combo) >= 0 {
				region := region_cost(ctx, ui, r)
				c.taps += region.taps
				c.iterations += region.iterations
			}
		}
	}
	return
}

// Combos that pick how a material draws (translucent, alpha tested, additive,
// two-sided) rather than turn on something optional: a tier never changes them.
@(private)
render_mode :: proc(name: string) -> bool {
	upper := strings.to_upper(name, context.temp_allocator)
	for key in ([?]string{"TRANSLUCENT", "ALPHA_TEST", "ALPHATEST", "ADDITIVE", "BLEND_MODE", "DOUBLE_SIDED", "TWO_SIDED", "OPAQUE"}) {
		if strings.contains(upper, key) {
			return true
		}
	}
	return false
}

// Where name stands as a whole word in text, or -1.
word_in :: proc(text, name: string) -> int {
	from := 0
	for {
		i := strings.index(text[from:], name)
		if i < 0 {
			return -1
		}
		i += from
		before := i == 0 || !hlsl.is_ident_char(text[i - 1])
		after := i + len(name) >= len(text) || !hlsl.is_ident_char(text[i + len(name)])
		if before && after {
			return i
		}
		from = i + len(name)
	}
}

// Texture reads in an #if branch: its calls, and its loops' bodies.
@(private)
region_cost :: proc(ctx: ^Context, ui: int, r: hlsl.Region) -> (c: Cost) {
	u := &ctx.program.units[ui]
	for call in u.calls {
		if call.token <= r.first || call.token >= r.last {
			continue
		}
		c.taps += reads_of(call.name)
		if reads_of(call.name) == 0 && call.object == "" {
			inner := function_cost(ctx, call.name)
			c.taps += inner.taps
			c.iterations += inner.iterations
		}
	}
	return
}

// Calls of helpers with a cheaper twin, in the shader itself.
@(private)
helpers :: proc(ctx: ^Context, a: ^Analysis) {
	for twin in HELPER_TWINS {
		p := Part{id = twin.name, kind = .Helper, original = 1, twin = twin.twin}
		for &u, ui in ctx.program.units {
			// Only the shader's own calls are rewritten; an include's stay.
			if ui != 0 {
				continue
			}
			for call in u.calls {
				if call.name != twin.name || call.object != "" {
					continue
				}
				close := call.args[1]
				hc := Helper_Call{call = {ui, u.tokens[call.token].start, close < len(u.tokens) ? u.tokens[close].start + 1 : token_end(&u, call.token)}}
				for arg in hlsl.split_arguments(&u, call.args[0], call.args[1]) {
					append(&hc.args, Site{ui, u.tokens[arg[0]].start, token_end(&u, arg[1] - 1)})
				}
				append(&p.calls, hc)
				if p.file == "" {
					p.file, p.line = u.path, call.line
				}
			}
		}
		if len(p.calls) == 0 {
			continue
		}
		c := function_cost(ctx, twin.name)
		append(&p.notes, fmt.aprintf("%d calls; a tier set to 0 calls %s instead (%d loop passes each for %s).", len(p.calls), twin.twin, c.iterations, twin.name))
		append(&a.parts, p)
	}
}

// The tutorial's pattern already there: a combo or attribute named for quality.
@(private)
existing_quality :: proc(program: ^Program, a: ^Analysis) {
	u := &program.units[0]
	for c in u.combos {
		if c.kind == .Dynamic && strings.contains(strings.to_upper(c.name, context.temp_allocator), "QUALITY") {
			append(&a.existing, fmt.aprintf("DynamicCombo %s (%d..%d)", c.name, c.low, c.high))
		}
	}
	for at in u.attributes {
		if strings.contains(strings.to_lower(at.key, context.temp_allocator), "quality") {
			append(&a.existing, fmt.aprintf("attribute %s (%s %s, default %s)", at.key, at.type, at.name, at.default_value))
		}
	}
}
