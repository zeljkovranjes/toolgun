package shaderq

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../../jsondoc"

// The bench: editor C# that measures the tiers in play mode. For each case it
// sets the tier through the project's convar, lets it settle, and reads s&box's
// GPU profiler (Borealis's timestamp queries) frame by frame: the time of every
// pass it times, with the camera drawing into a render target of a fixed size.
// The cases are each tier, the frame without the shader, and High again (how
// far the GPU drifted meanwhile). It writes bench.json and each tier's picture
// for toolgun, which finds the passes the shader changes and what each tier
// costs in them.
BENCH_FILE :: "bench.json"

// The case measured last, at High again: how much the GPU drifted.
AGAIN :: "high_again"

// A mean, its spread (standard deviation) and how many frames it is over.
Stat :: struct {
	mean, sd: f64,
	n:        int,
}

stat_of :: proc(series: []f64) -> (s: Stat) {
	s.n = len(series)
	if s.n == 0 {
		return
	}
	for v in series {
		s.mean += v
	}
	s.mean /= f64(s.n)
	if s.n > 1 {
		for v in series {
			s.sd += (v - s.mean) * (v - s.mean)
		}
		s.sd = math.sqrt(s.sd / f64(s.n - 1))
	}
	return
}

// One pass's GPU time per frame measured, in ms (0 where it didn't run).
Pass_Series :: struct {
	path: string,
	ms:   []f64,
}

// What the bench measured for one case.
Bench_Case :: struct {
	name:   string,
	// The tier, or -1 for the frame without the shader.
	tier:   int,
	frames: int,
	image:  string,
	// The GPU's busy time per frame (every timed list added up), and each pass's.
	busy:   []f64,
	passes: [dynamic]Pass_Series,
	// The shader's passes added up per frame, and the whole frame.
	effect: Stat,
	frame:  Stat,
	// Against High's picture, once toolgun has compared them.
	diff:   Difference,
}

Bench :: struct {
	shader: string,
	width:  int,
	height: int,
	when_:  string,
	cases:  [dynamic]Bench_Case,
	// The passes whose time the shader changes (measured against the frame
	// without it, else against Lowest); empty when none changed beyond the
	// noise, and the effect is then the whole frame.
	passes: [dynamic]string,
	whole_frame: bool,
	// How far High moved between its first and last measurement.
	drift: f64,
}

// The C# of the bench. effect is the project's post process component that
// draws the shader, or "" for a material, whose renderers are turned off for
// the frame without it.
glue_bench :: proc(plan: Plan, folder: string, effect: string, allocator := context.allocator) -> string {
	context.allocator = allocator
	n := names_of(plan.name, context.temp_allocator)
	shows, shows_body: string
	if effect != "" {
		shows = fmt.tprintf("the scene's %s components", effect)
		shows_body, _ = strings.replace_all(SHOWS_EFFECT, "$EFFECT$", effect, context.temp_allocator)
	} else {
		stem := filepath.stem(plan.output)
		shows = fmt.tprintf("the ModelRenderers and SkyBox2Ds whose material uses %s", plan.output)
		shows_body, _ = strings.replace_all(SHOWS_MATERIAL, "$STEM$", stem, context.temp_allocator)
	}
	text := BENCH_TEMPLATE
	pairs := [?][2]string {
		{"$SIDECAR$", sidecar_name(plan.shader, context.temp_allocator)},
		{"$OUTPUT$", plan.output},
		{"$SHADER$", plan.shader},
		{"$FOLDER$", folder},
		{"$CLASS$", n.attribute},
		{"$CONVAR$", n.convar},
		{"$AGAIN$", AGAIN},
		{"$SHOWS_BODY$", shows_body},
		{"$SHOWS$", shows},
	}
	for p in pairs {
		text, _ = strings.replace_all(text, p[0], p[1], context.temp_allocator)
	}
	return strings.clone(text)
}

@(private)
SHOWS_EFFECT :: "\t\tvar effects = scene.GetAllComponents<$EFFECT$>().ToList();\n\t\tif ( effects.Count == 0 ) return null;\n\t\treturn on => { foreach ( var e in effects ) e.Enabled = on; };"

@(private)
SHOWS_MATERIAL :: `		bool Uses( Material m ) => m?.Shader is { } shader && string.Equals( Path.GetFileNameWithoutExtension( shader.ResourcePath ?? "" ), "$STEM$", StringComparison.OrdinalIgnoreCase );
		var drawing = new List<Component>();
		foreach ( var r in scene.GetAllComponents<ModelRenderer>() )
			if ( Uses( r.MaterialOverride ) || (r.Model is { } model && model.Materials.Any( Uses )) ) drawing.Add( r );
		foreach ( var s in scene.GetAllComponents<SkyBox2D>() )
			if ( Uses( s.SkyMaterial ) ) drawing.Add( s );
		if ( drawing.Count == 0 ) return null;
		return on => { foreach ( var c in drawing ) c.Enabled = on; };`

@(private)
BENCH_TEMPLATE :: `// Made by toolgun shader quality from $SIDECAR$; it writes this file again when it runs.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text;
using System.Threading.Tasks;
using Sandbox;
using Sandbox.Diagnostics;

/// <summary>
/// Measures $OUTPUT$ at each tier in play mode, for toolgun shader quality: the GPU time of every pass s&box's GPU
/// profiler times (its timestamp queries), frame by frame, with the camera drawing into a render target of the size
/// asked; at each tier, without the shader, and at High again. Each tier's picture too. Into Folder.
/// </summary>
public static class $CLASS$Bench
{
	public const string Folder = @"$FOLDER$";

	[Editor.Menu( "Editor", "toolgun/Measure $SHADER$ levels", "speed" )]
	public static void Menu() => _ = Measure();

	/// <summary>
	/// Measures every tier over frames GPU frames each, after warmup frames. show turns what draws the shader on and
	/// off for the frame without it; by default $SHOWS$.
	/// </summary>
	public static async Task<string> Measure( Action<bool> show = null, int frames = 300, int warmup = 120, int width = 1920, int height = 1080 )
	{
		if ( !Game.IsPlaying || Game.ActiveScene is not Scene scene ) return "Press Play first: the tiers are measured in play mode.";
		var camera = scene.Camera;
		if ( camera is null ) return "The scene has no main camera.";
		const BindingFlags Hidden = BindingFlags.NonPublic | BindingFlags.Static;
		var stats = typeof( GpuProfilerStats );
		var rowCount = stats.GetProperty( "RowCount", Hidden );
		var getRow = stats.GetMethod( "GetRow", Hidden );
		var frameId = stats.GetProperty( "FrameId", Hidden );
		// The engine turns the GPU profiler on each frame only while the dev tools want its timings: ask as the MCP's perf tools do.
		var collectFor = stats.Assembly.GetType( "Sandbox.Diagnostics.DevTools" )?.GetMethod( "CollectFor", Hidden );
		if ( rowCount is null || getRow is null || frameId is null || collectFor is null ) return "This s&box's GpuProfilerStats has no RowCount, GetRow and FrameId, or its DevTools no CollectFor: there are no pass timings to read.";
		void KeepTiming() => collectFor.Invoke( null, new object[] { "rendering", 5f } );
		show ??= Shows( scene );
		Directory.CreateDirectory( Folder );
		var inv = CultureInfo.InvariantCulture;
		var before = Sandbox.ConsoleSystem.GetValue( "$CONVAR$" );
		var target = camera.RenderTarget;
		var bitmap = new Bitmap( width, height );
		var json = new StringBuilder();
		json.Append( string.Format( inv, "{{\"shader\":\"$OUTPUT$\",\"width\":{0},\"height\":{1},\"when\":\"{2:yyyy-MM-dd HH:mm:ss} UTC\",\"cases\":[", width, height, DateTime.UtcNow ) );
		var cases = new List<(string Name, int Tier)> { ("high", 3), ("medium", 2), ("low", 1), ("lowest", 0), ("off", -1), ("$AGAIN$", 3) };
		var summary = new StringBuilder();
		var first = true;
		try
		{
			camera.RenderTarget = Texture.CreateRenderTarget( "toolgun bench", ImageFormat.RGBA8888, new Vector2( width, height ) );
			KeepTiming();
			foreach ( var (name, tier) in cases )
			{
				if ( tier < 0 && show is null ) continue;
				Sandbox.ConsoleSystem.SetValue( "$CONVAR$", tier < 0 ? 3 : tier );
				show?.Invoke( tier >= 0 );
				for ( int f = 0; f < warmup; f++ )
				{
					KeepTiming();
					await GameTask.Yield();
				}
				var busy = new List<float>();
				var passes = new Dictionary<string, List<float>>();
				var frame = new Dictionary<string, float>();
				var paths = new List<string>();
				var last = frameId.GetValue( null );
				for ( int guard = 0; busy.Count < frames && guard < frames * 30; guard++ )
				{
					KeepTiming();
					await GameTask.Yield();
					var id = frameId.GetValue( null );
					if ( Equals( id, last ) ) continue;
					last = id;
					int count = (int)rowCount.GetValue( null );
					if ( count == 0 ) continue;
					frame.Clear();
					paths.Clear();
					float total = 0;
					for ( int i = 0; i < count; i++ )
					{
						var row = getRow.Invoke( null, new object[] { i } );
						var type = row.GetType();
						var rowName = (string)type.GetField( "Name" ).GetValue( row );
						var parent = (int)type.GetField( "Parent" ).GetValue( row );
						var ms = (float)type.GetField( "Duration" ).GetValue( row );
						var path = parent >= 0 && parent < paths.Count ? paths[parent] + "/" + rowName : rowName;
						paths.Add( path );
						if ( parent < 0 ) total += ms;
						frame[path] = frame.GetValueOrDefault( path ) + ms;
					}
					foreach ( var (path, ms) in frame )
					{
						if ( !passes.TryGetValue( path, out var series ) ) passes[path] = series = new List<float>();
						while ( series.Count < busy.Count ) series.Add( 0 );
						series.Add( ms );
					}
					busy.Add( total );
				}
				var image = "";
				if ( name != "$AGAIN$" )
				{
					camera.RenderToBitmap( bitmap, false );
					image = name + ".png";
					File.WriteAllBytes( Path.Combine( Folder, image ), bitmap.ToPng() );
				}
				json.Append( first ? "" : "," );
				first = false;
				json.Append( string.Format( inv, "{{\"name\":\"{0}\",\"tier\":{1},\"frames\":{2},\"image\":\"{3}\",\"busy\":[{4}],\"passes\":{{", name, tier, busy.Count, image, Numbers( busy, inv ) ) );
				var firstPass = true;
				foreach ( var (path, series) in passes )
				{
					while ( series.Count < busy.Count ) series.Add( 0 );
					if ( series.Average() < 0.0005 ) continue;
					json.Append( firstPass ? "" : "," );
					firstPass = false;
					json.Append( Quote( path ) ).Append( ":[" ).Append( Numbers( series, inv ) ).Append( ']' );
				}
				json.Append( "}}" );
				summary.AppendLine( string.Format( inv, "{0}: {1} GPU frames, {2:0.000} ms busy a frame", name, busy.Count, busy.Count > 0 ? busy.Average() : 0 ) );
			}
		}
		finally
		{
			show?.Invoke( true );
			camera.RenderTarget = target;
			Sandbox.ConsoleSystem.SetValue( "$CONVAR$", before ?? "-1" );
		}
		json.Append( "]}" );
		File.WriteAllText( Path.Combine( Folder, "bench.json" ), json.ToString() );
		Log.Info( summary.ToString() );
		return summary.ToString();
	}

	static string Numbers( List<float> series, CultureInfo inv ) => string.Join( ",", series.Select( x => x.ToString( "0.####", inv ) ) );

	static string Quote( string s ) => "\"" + s.Replace( "\\", "\\\\" ).Replace( "\"", "\\\"" ) + "\"";

	/// <summary>Turns what draws the shader on and off; null when nothing in the scene draws it.</summary>
	static Action<bool> Shows( Scene scene )
	{
$SHOWS_BODY$
	}
}
`

// Reads bench.json and finds the shader's passes and their cost per case.
read_bench :: proc(text: string, allocator := context.allocator) -> (bench: Bench, error: string) {
	context.allocator = allocator
	value, parse_error, ok := jsondoc.parse(text, context.temp_allocator)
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
		return strings.clone(s)
	}
	number :: proc(v: jsondoc.Value) -> f64 {
		n, _ := v.(jsondoc.Number)
		f, _ := parse_float(string(n))
		return f
	}
	number_of :: proc(o: jsondoc.Object, key: string) -> f64 {
		v, _ := jsondoc.get(o, key)
		return number(v)
	}
	series_of :: proc(v: jsondoc.Value) -> []f64 {
		list, _ := v.(jsondoc.Array)
		out := make([]f64, len(list))
		for item, i in list {
			out[i] = number(item)
		}
		return out
	}
	bench.shader = text_of(root, "shader")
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
		c := Bench_Case{name = text_of(o, "name"), tier = int(number_of(o, "tier")), frames = int(number_of(o, "frames")), image = text_of(o, "image")}
		busy, has_busy := jsondoc.get(o, "busy")
		if !has_busy {
			return bench, "bench.json was written by an older bench without pass timings: write the bench again (--bench) and run it"
		}
		c.busy = series_of(busy)
		passes, _ := jsondoc.get(o, "passes")
		members, _ := passes.(jsondoc.Object)
		for m in members {
			ms := series_of(m.value)
			if len(ms) != len(c.busy) {
				return bench, fmt.aprintf("bench.json: %s's pass %s has %d frames, the case %d", c.name, m.key, len(ms), len(c.busy))
			}
			append(&c.passes, Pass_Series{strings.clone(m.key), ms})
		}
		append(&bench.cases, c)
	}
	if len(bench.cases) == 0 {
		return bench, "bench.json has no cases"
	}
	if bench_case(&bench, 3) == nil {
		return bench, "bench.json has no High case"
	}
	for c in bench.cases {
		if len(c.busy) < 2 {
			return bench, fmt.aprintf("bench.json: %s has %d GPU frames: the GPU profiler gave no timings", c.name, len(c.busy))
		}
	}
	measure_passes(&bench)
	return bench, ""
}

// The shader's passes: those whose time differs between High and the frame
// without the shader (else Lowest) by more than 0.002 ms and four standard
// errors; of nested ones only the innermost (the Sky pass, not the segment
// around it), so nothing counts twice and a parent's other children add no
// noise. Each case's effect is their time added up frame by frame.
measure_passes :: proc(bench: ^Bench) {
	high := bench_case(bench, 3)
	base := bench_case(bench, -1)
	if base == nil {
		base = bench_case(bench, 0)
	}
	clear(&bench.passes)
	if base != nil {
		paths := make(map[string]bool, context.temp_allocator)
		for c in ([2]^Bench_Case{high, base}) {
			for p in c.passes {
				paths[p.path] = true
			}
		}
		changed := make([dynamic]string, context.temp_allocator)
		for path in paths {
			a, b := stat_of(pass_ms(high, path)), stat_of(pass_ms(base, path))
			se := math.sqrt(a.sd * a.sd / f64(max(a.n, 1)) + b.sd * b.sd / f64(max(b.n, 1)))
			if abs(a.mean - b.mean) > max(0.002, 4 * se) {
				append(&changed, path)
			}
		}
		for path in changed {
			outer := false
			for other in changed {
				outer ||= len(other) > len(path) && strings.has_prefix(other, path) && other[len(path)] == '/'
			}
			if !outer {
				append(&bench.passes, strings.clone(path))
			}
		}
		slice.sort(bench.passes[:])
	}
	bench.whole_frame = len(bench.passes) == 0
	for &c in bench.cases {
		c.frame = stat_of(c.busy)
		if bench.whole_frame {
			c.effect = c.frame
			continue
		}
		sum := make([]f64, len(c.busy), context.temp_allocator)
		for path in bench.passes {
			for v, f in pass_ms(&c, path) {
				sum[f] += v
			}
		}
		c.effect = stat_of(sum)
	}
	bench.drift = 0
	for c in bench.cases {
		if c.name == AGAIN {
			bench.drift = abs(c.effect.mean - high.effect.mean)
		}
	}
}

// A pass's time per frame in a case: zeros where it never ran.
@(private)
pass_ms :: proc(c: ^Bench_Case, path: string) -> []f64 {
	for p in c.passes {
		if p.path == path {
			return p.ms
		}
	}
	return make([]f64, len(c.busy), context.temp_allocator)
}

// What a case's tier costs in the shader's passes: against the frame without
// the shader when there is one, else their whole time.
case_cost :: proc(bench: ^Bench, c: ^Bench_Case) -> f64 {
	if off := bench_case(bench, -1); off != nil && !bench.whole_frame {
		return c.effect.mean - off.effect.mean
	}
	return c.effect.mean
}

// What going from one case to a cheaper one saves, and the noise it has to
// beat: the larger of the 95% interval of the difference of the means and
// how far High drifted between its two measurements.
Saving :: struct {
	ms, noise:  f64,
	measurable: bool,
}

saving :: proc(bench: ^Bench, from, to: ^Bench_Case) -> (s: Saving) {
	a, b := from.effect, to.effect
	s.ms = a.mean - b.mean
	s.noise = max(1.96 * math.sqrt(a.sd * a.sd / f64(max(a.n, 1)) + b.sd * b.sd / f64(max(b.n, 1))), bench.drift)
	s.measurable = s.ms > s.noise
	return
}

// The case measured at a tier (its first measurement), or nil.
bench_case :: proc(bench: ^Bench, tier: int) -> ^Bench_Case {
	for &c in bench.cases {
		if c.tier == tier && c.name != AGAIN {
			return &c
		}
	}
	return nil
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

// One tuning step from a bench measured with the plan as it is, by what each
// tier saves against the tier above it:
//   - a tier further from High than its SSIM floor allows takes the next rung up;
//   - a tier that saves nothing measurable but looks different takes the next
//     rung up too: its loss buys nothing;
//   - a tier that saves measurably and stays well inside its floor takes the
//     next rung down, to save more.
// Values edited by hand are left alone. settled is true when no tier moves.
tune :: proc(plan: ^Plan, bench: ^Bench, allocator := context.allocator) -> (changes: [dynamic]string, settled: bool) {
	context.allocator = allocator
	settled = true
	if bench_case(bench, 3) == nil {
		append(&changes, "The bench has no High case to compare against.")
		return
	}
	lower := [?]Tier{.Medium, .Low, .Lowest}
	for t in lower {
		c := bench_case(bench, int(t))
		above := bench_case(bench, int(t) + 1)
		if c == nil || above == nil || !c.diff.comparable {
			continue
		}
		floor := SSIM_FLOOR[t]
		s := saving(bench, above, c)
		direction := 0
		why: string
		switch {
		case c.diff.ssim < floor:
			direction, why = 1, fmt.tprintf("SSIM %.4f under its floor %.2f", c.diff.ssim, floor)
		case !s.measurable && c.diff.ssim < 0.999:
			direction, why = 1, fmt.tprintf("saves %.3f ms against %s, within the noise of %.3f ms, for SSIM %.4f", s.ms, TIER_NAMES[Tier(int(t) + 1)], s.noise, c.diff.ssim)
		case s.measurable && c.diff.ssim > floor + (1 - floor) * 0.5:
			direction, why = -1, fmt.tprintf("saves %.3f ms (noise %.3f) against %s at SSIM %.4f, well inside its floor %.2f", s.ms, s.noise, TIER_NAMES[Tier(int(t) + 1)], c.diff.ssim, floor)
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
			for r, k in LADDER {
				if r <= share + 1e-3 {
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
			append(&changes, fmt.aprintf("%s %s: %d -> %d (%s)", p.id, TIER_NAMES[t], p.values[t], v, why))
			p.values[t] = v
			p.suggested[t] = v
			settled = false
		}
	}
	return
}
