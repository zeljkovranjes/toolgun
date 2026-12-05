package shaderq

import "core:fmt"
import "core:slice"
import "core:strings"

import "../../jsondoc"

// The bench: editor C# that measures the tiers in play mode. For each case it
// sets the tier through the project's convar, lets the frame settle, averages
// the GPU's busy time per frame (PerformanceStats.GpuFrametime, the GPU timer
// s&box's own overlay shows) and writes the camera's picture, then
// bench.json beside the pictures for toolgun to read.
BENCH_FILE :: "bench.json"

// What the bench writes for one case.
Bench_Case :: struct {
	name:      string,
	// The tier, or -1 for the frame without the shader (a post process off).
	tier:      int,
	gpu_ms:    f64,
	gpu_p50:   f64,
	frame_ms:  f64,
	frames:    int,
	image:     string,
	// Against High's picture, once toolgun has compared them.
	diff:      Difference,
}

Bench :: struct {
	shader:   string,
	renderer: string,
	gpu:      string,
	width:    int,
	height:   int,
	when_:    string,
	cases:    [dynamic]Bench_Case,
}

glue_bench :: proc(plan: Plan, folder: string, effect: string, allocator := context.allocator) -> string {
	context.allocator = allocator
	n := names_of(plan.name, context.temp_allocator)
	b := strings.builder_make()
	fmt.sbprintf(&b, "// Made by toolgun shader quality from %s; it writes this file again when it runs.\n", sidecar_name(plan.shader, context.temp_allocator))
	strings.write_string(&b, "using System;\nusing System.Collections.Generic;\nusing System.Globalization;\nusing System.IO;\nusing System.Linq;\nusing System.Text;\nusing System.Threading.Tasks;\nusing Sandbox;\nusing Sandbox.Diagnostics;\n\n")
	fmt.sbprintf(&b, "/// <summary>\n/// Measures %s at each tier in play mode: the GPU's time per frame (PerformanceStats.GpuFrametime)\n", plan.output)
	fmt.sbprintf(&b, "/// and the camera's picture, into %s for `toolgun shader quality`.\n/// </summary>\n", folder)
	fmt.sbprintf(&b, "public static class %sBench\n{{\n", n.attribute)
	fmt.sbprintf(&b, "\tpublic const string Folder = @\"%s\";\n\n", folder)
	fmt.sbprintf(&b, "\t[Editor.Menu( \"Editor\", \"toolgun/Measure %s tiers\", \"speed\" )]\n", plan.shader)
	strings.write_string(&b, "\tpublic static void Menu() => _ = Measure();\n\n")
	strings.write_string(&b, "\tpublic static async Task<string> Measure( int settle = 90, int frames = 300, int width = 1280, int height = 720 )\n\t{\n")
	strings.write_string(&b, "\t\tif ( !Game.IsPlaying || Game.ActiveScene is not Scene scene ) return \"Press Play first: the tiers are measured in play mode.\";\n")
	strings.write_string(&b, "\t\tvar camera = scene.Camera;\n")
	strings.write_string(&b, "\t\tif ( camera is null ) return \"The scene has no main camera.\";\n")
	strings.write_string(&b, "\t\tDirectory.CreateDirectory( Folder );\n")
	// The editor has a ConsoleSystem of its own: the game's is named in full.
	fmt.sbprintf(&b, "\t\tvar before = Sandbox.ConsoleSystem.GetValue( \"%s\" );\n", n.convar)
	if effect != "" {
		fmt.sbprintf(&b, "\t\tvar effects = scene.GetAllComponents<%s>().ToList();\n", effect)
	}
	strings.write_string(&b, "\t\tvar bitmap = new Bitmap( width, height );\n")
	strings.write_string(&b, "\t\tvar json = new StringBuilder();\n")
	strings.write_string(&b, "\t\tvar inv = CultureInfo.InvariantCulture;\n")
	fmt.sbprintf(&b, "\t\tjson.Append( $\"{{{{\\\"shader\\\":\\\"%s\\\",\\\"width\\\":{{width}},\\\"height\\\":{{height}},\\\"when\\\":\\\"{{DateTime.UtcNow:yyyy-MM-dd HH:mm:ss}} UTC\\\",\\\"cases\\\":[\" );\n", plan.output)
	strings.write_string(&b, "\t\tvar cases = new List<(string Name, int Tier)> { (\"high\", 3), (\"medium\", 2), (\"low\", 1), (\"lowest\", 0) };\n")
	if effect != "" {
		strings.write_string(&b, "\t\tif ( effects.Count > 0 ) cases.Add( (\"off\", -1) );\n")
	}
	strings.write_string(&b, "\t\tvar summary = new StringBuilder();\n")
	strings.write_string(&b, "\t\tfor ( int k = 0; k < cases.Count; k++ )\n\t\t{\n")
	strings.write_string(&b, "\t\t\tvar c = cases[k];\n")
	fmt.sbprintf(&b, "\t\t\tSandbox.ConsoleSystem.SetValue( \"%s\", c.Tier < 0 ? 3 : c.Tier );\n", n.convar)
	if effect != "" {
		strings.write_string(&b, "\t\t\tforeach ( var e in effects ) e.Enabled = c.Tier >= 0;\n")
	}
	strings.write_string(&b, "\t\t\tfor ( int f = 0; f < settle; f++ ) await GameTask.Yield();\n")
	strings.write_string(&b, "\t\t\tvar gpu = new List<float>();\n")
	strings.write_string(&b, "\t\t\tvar cpu = new List<double>();\n")
	strings.write_string(&b, "\t\t\tuint last = PerformanceStats.GpuFrameNumber;\n")
	strings.write_string(&b, "\t\t\tfor ( int guard = 0; gpu.Count < frames && guard < frames * 20; guard++ )\n\t\t\t{\n")
	strings.write_string(&b, "\t\t\t\tawait GameTask.Yield();\n")
	strings.write_string(&b, "\t\t\t\tcpu.Add( PerformanceStats.FrameTime * 1000.0 );\n")
	strings.write_string(&b, "\t\t\t\tif ( PerformanceStats.GpuFrameNumber == last ) continue;\n")
	strings.write_string(&b, "\t\t\t\tlast = PerformanceStats.GpuFrameNumber;\n")
	strings.write_string(&b, "\t\t\t\tgpu.Add( PerformanceStats.GpuFrametime );\n\t\t\t}\n")
	strings.write_string(&b, "\t\t\tcamera.RenderToBitmap( bitmap, false );\n")
	strings.write_string(&b, "\t\t\tFile.WriteAllBytes( Path.Combine( Folder, c.Name + \".png\" ), bitmap.ToPng() );\n")
	strings.write_string(&b, "\t\t\tvar sorted = gpu.OrderBy( x => x ).ToList();\n")
	strings.write_string(&b, "\t\t\tdouble mean = gpu.Count > 0 ? gpu.Average() : 0, median = sorted.Count > 0 ? sorted[sorted.Count / 2] : 0, frame = cpu.Count > 0 ? cpu.Average() : 0;\n")
	strings.write_string(&b, "\t\t\tif ( k > 0 ) json.Append( ',' );\n")
	strings.write_string(&b, "\t\t\tjson.Append( string.Format( inv, \"{{\\\"name\\\":\\\"{0}\\\",\\\"tier\\\":{1},\\\"gpu_ms\\\":{2:0.0000},\\\"gpu_p50\\\":{3:0.0000},\\\"frame_ms\\\":{4:0.0000},\\\"frames\\\":{5},\\\"image\\\":\\\"{0}.png\\\"}}\", c.Name, c.Tier, mean, median, frame, gpu.Count ) );\n")
	strings.write_string(&b, "\t\t\tsummary.AppendLine( string.Format( inv, \"{0}: {1:0.000} ms GPU (median {2:0.000}) over {3} frames\", c.Name, mean, median, gpu.Count ) );\n")
	strings.write_string(&b, "\t\t}\n")
	if effect != "" {
		strings.write_string(&b, "\t\tforeach ( var e in effects ) e.Enabled = true;\n")
	}
	fmt.sbprintf(&b, "\t\tSandbox.ConsoleSystem.SetValue( \"%s\", before ?? \"-1\" );\n", n.convar)
	strings.write_string(&b, "\t\tjson.Append( \"]}\" );\n")
	fmt.sbprintf(&b, "\t\tFile.WriteAllText( Path.Combine( Folder, \"%s\" ), json.ToString() );\n", BENCH_FILE)
	strings.write_string(&b, "\t\tLog.Info( summary.ToString() );\n")
	strings.write_string(&b, "\t\treturn summary.ToString();\n\t}\n}\n")
	return strings.to_string(b)
}

// Reads bench.json.
read_bench :: proc(text: string, allocator := context.allocator) -> (bench: Bench, error: string) {
	context.allocator = allocator
	value, parse_error, ok := jsondoc.parse(text)
	if !ok {
		return bench, fmt.aprintf("bench.json is not valid JSON: %s", parse_error)
	}
	root, is_object := value.(jsondoc.Object)
	if !is_object {
		return bench, "bench.json does not hold an object"
	}
	text_of :: proc(o: jsondoc.Object, key: string) -> string {
		v, _ := jsondoc.get(o, key)
		s, _ := v.(string)
		return s
	}
	number_of :: proc(o: jsondoc.Object, key: string) -> f64 {
		v, _ := jsondoc.get(o, key)
		n, _ := v.(jsondoc.Number)
		f, _ := parse_float(string(n))
		return f
	}
	bench.shader = text_of(root, "shader")
	bench.renderer = text_of(root, "renderer")
	bench.gpu = text_of(root, "gpu")
	bench.when_ = text_of(root, "when")
	bench.width = int(number_of(root, "width"))
	bench.height = int(number_of(root, "height"))
	cases, _ := jsondoc.get(root, "cases")
	list, _ := cases.(jsondoc.Array)
	for item in list {
		o, is_case := item.(jsondoc.Object)
		if !is_case {
			continue
		}
		append(&bench.cases, Bench_Case{name = text_of(o, "name"), tier = int(number_of(o, "tier")), gpu_ms = number_of(o, "gpu_ms"), gpu_p50 = number_of(o, "gpu_p50"), frame_ms = number_of(o, "frame_ms"), frames = int(number_of(o, "frames")), image = text_of(o, "image")})
	}
	if len(bench.cases) == 0 {
		return bench, "bench.json has no cases"
	}
	return bench, ""
}

@(private)
parse_float :: proc(s: string) -> (f64, bool) {
	negative := len(s) > 0 && s[0] == '-'
	body := negative ? s[1:] : s
	v, ok := number_text(body)
	return negative ? -v : v, ok
}

@(private)
number_text :: proc(s: string) -> (f64, bool) {
	mantissa, scale := 0.0, 0
	seen_dot, digits := false, 0
	k := 0
	for ; k < len(s); k += 1 {
		c := s[k]
		if c >= '0' && c <= '9' {
			mantissa = mantissa * 10 + f64(c - '0')
			digits += 1
			if seen_dot {
				scale -= 1
			}
		} else if c == '.' && !seen_dot {
			seen_dot = true
		} else {
			break
		}
	}
	if digits == 0 {
		return 0, false
	}
	exponent := 0
	if k < len(s) && (s[k] == 'e' || s[k] == 'E') {
		k += 1
		sign := 1
		if k < len(s) && (s[k] == '-' || s[k] == '+') {
			sign = s[k] == '-' ? -1 : 1
			k += 1
		}
		for ; k < len(s) && s[k] >= '0' && s[k] <= '9'; k += 1 {
			exponent = exponent * 10 + int(s[k] - '0')
		}
		exponent *= sign
	}
	v := mantissa
	for p := scale + exponent; p != 0; {
		if p > 0 {
			v *= 10
			p -= 1
		} else {
			v /= 10
			p += 1
		}
	}
	return v, true
}

// The case measured at a tier, or nil.
bench_case :: proc(bench: ^Bench, tier: int) -> ^Bench_Case {
	for &c in bench.cases {
		if c.tier == tier {
			return &c
		}
	}
	return nil
}

// How close each tier must stay to High (SSIM) for toolgun to call it a good
// trade: the lower the tier, the more it may differ.
SSIM_FLOOR := [Tier]f64 {
	.Lowest = 0.90,
	.Low    = 0.95,
	.Medium = 0.98,
	.High   = 1,
}

// The shares of High a tuned count steps through, cheapest first.
LADDER := [?]f64{0.125, 0.1667, 0.25, 0.3333, 0.5, 0.6667, 0.75, 0.875, 1}

// One tuning step from a bench measured with the plan as it is: a tier that
// differs from High more than its floor allows takes the next rung up the
// ladder for its counts; one well inside its floor and not cheaper than the
// tier above takes the next rung down. Values edited by hand are left alone.
// settled is true when no tier moves.
tune :: proc(plan: ^Plan, bench: ^Bench, allocator := context.allocator) -> (changes: [dynamic]string, settled: bool) {
	context.allocator = allocator
	settled = true
	high := bench_case(bench, 3)
	if high == nil {
		append(&changes, "The bench has no High case to compare against.")
		return
	}
	lower := [?]Tier{.Medium, .Low, .Lowest}
	for t in lower {
		c := bench_case(bench, int(t))
		if c == nil || !c.diff.comparable {
			continue
		}
		above := bench_case(bench, int(t) + 1)
		floor := SSIM_FLOOR[t]
		direction := 0
		switch {
		case c.diff.ssim < floor:
			direction = 1
		case c.diff.ssim > floor + (1 - floor) * 0.5 && above != nil && c.gpu_ms >= above.gpu_ms * 0.98:
			direction = -1
		}
		if direction == 0 {
			continue
		}
		for &p in plan.parts {
			if p.kind == .Feature || p.kind == .Helper || p.values != p.suggested || p.original <= 1 {
				continue
			}
			rung := 0
			share := f64(p.values[t]) / f64(p.original)
			for s, k in LADDER {
				if s <= share + 1e-3 {
					rung = k
				}
			}
			rung = clamp(rung + direction, 0, len(LADDER) - 1)
			v := max(1, int(f64(p.original) * LADDER[rung] + 0.5))
			// A tier never asks for more than the tier above, nor less than the one below.
			if t < .High {
				v = min(v, p.values[Tier(int(t) + 1)])
			}
			if t > .Lowest {
				v = max(v, p.values[Tier(int(t) - 1)])
			}
			if v == p.values[t] {
				continue
			}
			append(&changes, fmt.aprintf("%s %s: %d -> %d (SSIM %.4f, floor %.2f)", p.id, TIER_NAMES[t], p.values[t], v, c.diff.ssim, floor))
			p.values[t] = v
			p.suggested[t] = v
			settled = false
		}
	}
	return
}

// The cases from fastest to slowest, for a summary.
sorted_cases :: proc(bench: ^Bench, allocator := context.temp_allocator) -> []Bench_Case {
	out := slice.clone(bench.cases[:], allocator)
	slice.sort_by(out, proc(a, b: Bench_Case) -> bool {return a.tier > b.tier})
	return out
}
