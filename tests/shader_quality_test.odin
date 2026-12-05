package tests

import "core:math"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import sq "../src/domain/shaderq"
import "../src/formats/hlsl"
import "../src/usecases"

// A VFX post process with what a shader's cost comes from: a #define'd blur
// kernel, a static const raymarch, a number in a loop, the tutorial's
// attribute-driven samples, an early stop and an optional feature.
@(private = "file")
SHADER :: `HEADER
{
	Description = "test";
}
FEATURES
{
	Feature( F_DETAIL, 0..1, "Detail" );
	Feature( F_MODE, 0..2, "Mode" );
}
COMMON
{
	#include "postprocess/shared.hlsl"
	static const int kSteps = 16;
}
PS
{
	StaticCombo( S_DETAIL, F_DETAIL, Sys( ALL ) );
	StaticCombo( S_MODE, F_MODE, Sys( ALL ) );
	DynamicCombo( D_FLAG, 0..1, Sys( ALL ) );
	Texture2D g_tColorBuffer < Attribute( "ColorBuffer" ); SrgbRead( true ); >;
	Texture2D g_tDetail < Attribute( "Detail" ); >;
	int Quality < Attribute( "MyQuality" ); Default( 2 ); >;
	/* a block comment with for ( int i = 0; i < 99; i++ ) in it */
	#define TAPS \
		6 // the kernel's half width

	float3 Fetch( float2 uv )
	{
		return g_tColorBuffer.SampleLevel( g_sBilinearMirror, uv, 0 ).rgb;
	}

	float March( float3 p )
	{
		float d = 0;
		[loop]
		for ( int s = 0; s < kSteps; ++s )
		{
			d += length( p ) * 0.1;
		}
		return d;
	}

	float4 MainPs( PixelInput i ) : SV_Target0
	{
		float2 uv = i.vTexCoord;
		float3 sum = Fetch( uv );
		[unroll]
		for ( int k = 1; k <= TAPS; k++ )
		{
			sum += Fetch( uv + k * 0.01 ) + Fetch( uv - k * 0.01 );
		}
		int samples = Quality * 4;
		for ( int j = 0; j < samples; j++ )
		{
			sum += g_tColorBuffer.Sample( g_sBilinearMirror, uv * j ).rgb;
		}
		for ( int n = 0; n < 128; n += 2 )
		{
			if ( n >= samples ) break;
			sum += Fetch( uv * n );
		}
		#if ( S_DETAIL )
			sum *= g_tDetail.Sample( g_sAniso, uv ).rgb;
		#endif
		#if ( S_MODE == 2 )
			sum *= g_tDetail.Sample( g_sAniso, uv * 2 ).rgb;
		#endif
		sum += March( float3( uv, 1 ) );
		return float4( sum, 1 );
	}
}
`

@(private = "file")
program_of :: proc(text: string) -> sq.Program {
	p: sq.Program
	append(&p.units, hlsl.parse(text, "/project/Assets/shaders/test_blur.shader"))
	return p
}

@(private = "file")
part_of :: proc(a: ^sq.Analysis, id: string) -> ^sq.Part {
	for &p in a.parts {
		if p.id == id {
			return &p
		}
	}
	return nil
}

// A Slang surface as Shader Graph writes it: its triplanar helper, the struct
// of ISurface, and Evaluate reading two triplanar layers blended by Voronoi noise.
@(private = "file")
GRAPH_SURFACE :: `// RockLayers: a surface ShaderGraph generated from its graph.
import sbox.surface.v1;
#include "sbox/procedural.slangh"

float4 TexTriplanar_Color( in Texture2D tTex, in SamplerState sSampler, float3 vPosition, float3 vNormal )
{
	float4 colX = tTex.Sample( sSampler, vPosition.yz );
	float4 colY = tTex.Sample( sSampler, vPosition.xz );
	float4 colZ = tTex.Sample( sSampler, vPosition.xy );
	return ( colX + colY + colZ ) / 3;
}

[Stream( Stream.SecondaryUv )]
public struct RockLayers : ISurface
{
	[Group( "Rendering" ), Feature( "F_RENDER_BACKFACES" ), TwoSided] bool RenderBackfaces;
	Texture2D g_tRock;
	Texture2D g_tMoss;
	SamplerState g_sSampler0;

	public void Evaluate( SurfaceInput i, inout SurfaceOutput o )
	{
		float4 l_0 = TexTriplanar_Color( g_tRock, g_sSampler0, ( i.WorldPosition ) / 39.3701, normalize( i.WorldNormal.xyz ) );
		float4 l_1 = TexTriplanar_Color( g_tMoss, g_sSampler0, ( i.WorldPosition ) / 39.3701, normalize( i.WorldNormal.xyz ) );
		float l_2 = VoronoiNoise( i.TexCoord.xy, 3.1415926, 6 );
		SurfaceOutput m = o;
		m.Albedo = lerp( l_0, l_1, l_2 ).xyz;
		o = m;
	}
}
`

// A Shader Graph surface is tiered through a specialization constant: its
// triplanar reads and its Voronoi noise swap for their cheaper twins on the
// lowest tier, the twin written once beside the helper.
@(test)
shader_quality_tiers_a_slang_surface :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	p: sq.Program
	append(&p.units, hlsl.parse(GRAPH_SURFACE, "/project/Assets/shaders/rock_layers.shader"))
	testing.expect(t, sq.is_surface(&p.units[0]), "Shader Graph's output is a Slang surface")
	a := sq.analyse(&p)
	triplanar := part_of(&a, "TexTriplanar_Color")
	testing.expect(t, triplanar != nil && triplanar.kind == .Helper && len(triplanar.calls) == 2, "both triplanar reads are one helper part")
	testing.expect(t, part_of(&a, "VoronoiNoise") != nil, "the Voronoi noise is a part")
	plan := sq.make_plan(&a, "/project/Assets/shaders/rock_layers.shader", nil)
	plan.mode = .Attribute
	costs := sq.tier_costs(&p, &a, plan)
	testing.expect_value(t, costs[.High].taps, 6)
	testing.expect_value(t, costs[.Lowest].taps, 2)
	out, _ := sq.generate(&p, &a, plan, []bool{true}, []string{""})
	testing.expect_value(t, len(out), 1)
	text := out[0].text
	testing.expect(t, strings.contains(text, "public struct RockLayers : ISurface\n{\n\t// toolgun shader quality"), "the tier opens the surface")
	testing.expect(t, strings.contains(text, "[Attribute( \"RockLayersQuality\" ), Specialize] int RockLayersQuality = 3;"), "the tier is a specialization constant, High by default")
	testing.expect_value(t, strings.count(text, "float4 TexTriplanar_Color_Dominant("), 1)
	testing.expect(t, strings.index(text, "float4 TexTriplanar_Color_Dominant(") > strings.index(text, "float4 TexTriplanar_Color("), "the twin follows the helper")
	testing.expect(t, strings.contains(text, "ROCK_LAYERS_PICK( TexTriplanar_Color_Dominant( g_tRock, g_sSampler0, ( i.WorldPosition ) / 39.3701, normalize( i.WorldNormal.xyz ) ), TexTriplanar_Color( g_tRock,"), "the lowest tier reads the dominant axis only")
	testing.expect(t, strings.contains(text, "ROCK_LAYERS_PICK( ValueNoise( ( i.TexCoord.xy ) * ( 6 ) ), VoronoiNoise("), "the lowest tier's noise is value noise")
	testing.expect(t, !strings.contains(text, "DynamicCombo"), "a surface has no dynamic combo")
}

// The tokenizer keeps VFX ranges, joins continued directives and leaves
// comments out, so a commented loop is never counted.
@(test)
shader_quality_tokens_and_sections :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	u := hlsl.parse(SHADER, "x.shader")
	names := make([dynamic]string, context.temp_allocator)
	for s in u.sections {
		append(&names, s.name)
	}
	testing.expect_value(t, strings.join(names[:], ",", context.temp_allocator), "HEADER,FEATURES,COMMON,PS")
	found := false
	for d in u.defines {
		if d.name == "TAPS" {
			testing.expect_value(t, d.value, "6")
			testing.expect_value(t, u.source[d.value_start:d.value_end], "6")
			found = true
		}
	}
	testing.expect(t, found, "the continued #define TAPS was read")
	testing.expect_value(t, len(u.loops), 4)
	for c in u.combos {
		if c.name == "D_FLAG" {
			testing.expect_value(t, c.low, 0)
			testing.expect_value(t, c.high, 1)
		}
		if c.name == "S_MODE" {
			testing.expect_value(t, c.feature, "F_MODE")
			testing.expect_value(t, c.high, 2)
		}
	}
}

// Each loop's count comes from where it is set, and loops share a part when
// they share a #define, a constant or an attribute.
@(test)
shader_quality_finds_counts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	program := program_of(SHADER)
	a := sq.analyse(&program)
	testing.expect_value(t, a.kind, sq.Shader_Kind.Post_Process)
	taps := part_of(&a, "TAPS")
	testing.expect(t, taps != nil, "TAPS is a part")
	if taps != nil {
		testing.expect_value(t, taps.original, 6)
		testing.expect_value(t, taps.source, sq.Count_Source.Define)
		testing.expect_value(t, taps.kind, sq.Part_Kind.Blur_Kernel)
		testing.expect_value(t, taps.taps, 2)
	}
	steps := part_of(&a, "kSteps")
	testing.expect(t, steps != nil && steps.original == 16 && steps.kind == .Steps, "kSteps: 16 raymarch steps from the constant")
	// The tutorial's pattern: samples = Quality * 4, Quality's default 2.
	quality := part_of(&a, "Quality")
	testing.expect(t, quality != nil && quality.original == 8 && quality.source == .Attribute, "Quality drives 8 samples")
	// n += 2 below 128: 64 passes, stopping early at samples.
	stop := part_of(&a, "MainPs.n")
	testing.expect(t, stop != nil, "the number in the loop is a part")
	if stop != nil {
		testing.expect_value(t, stop.original, 64)
		testing.expect_value(t, stop.loops[0].stops_at, "samples")
	}
	detail := part_of(&a, "F_DETAIL")
	testing.expect(t, detail != nil && detail.kind == .Feature && detail.taps == 1, "F_DETAIL is an on/off feature with one read")
	testing.expect(t, part_of(&a, "F_MODE") == nil, "a three-way feature is not turned off by tier")
	testing.expect_value(t, len(a.existing), 1)
	// Fetch once, 6 x 2 Fetches, 8 samples, 64 early-stop passes of one Fetch,
	// one detail read and one mode read.
	testing.expect_value(t, a.taps, 1 + 12 + 8 + 64 + 2)
}

// The tiered shader declares the tutorial's combo and attribute, and each part
// picks its value by tier; High keeps the code as written.
@(test)
shader_quality_writes_tiers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	program := program_of(SHADER)
	a := sq.analyse(&program)
	plan := sq.make_plan(&a, "/project/Assets/shaders/test_blur.shader", nil)
	testing.expect_value(t, plan.name, "TEST_BLUR")
	testing.expect_value(t, plan.output, "test_blur_quality.shader")
	editable := []bool{true}
	renamed := []string{""}
	out, _ := sq.generate(&program, &a, plan, editable, renamed)
	testing.expect_value(t, len(out), 1)
	text := out[0].text
	testing.expect(t, strings.contains(text, "DynamicCombo( D_TEST_BLUR_QUALITY, 0..3, Sys( ALL ) );"), "the combo is declared")
	testing.expect(t, strings.contains(text, "int TestBlurQuality < Attribute( \"TestBlurQuality\" ); Default( 3 ); >;"), "the attribute is declared")
	testing.expect(t, strings.contains(text, "#define TAPS \\\n\t\tTEST_BLUR_PICK( 2, 3, 5, 6 )"), "TAPS picks by tier, High as written")
	testing.expect(t, strings.contains(text, "static const int kSteps = TEST_BLUR_PICK( 4, 8, 12, 16 );"), "the constant picks by tier")
	testing.expect(t, strings.contains(text, "j < TEST_BLUR_PICK( min( samples, 2 ), min( samples, 4 ), min( samples, 6 ), samples )"), "an attribute's count is capped, High uncapped")
	testing.expect(t, strings.contains(text, "#if ( ( S_DETAIL && D_TEST_BLUR_QUALITY >= 2 ) )"), "the feature turns off below medium")
	testing.expect(t, strings.contains(text, "[unroll]"), "combo mode keeps unrolled loops")
	// The header goes right after COMMON's brace.
	common := strings.index(text, "COMMON\n{")
	include := strings.index(text, "#include \"postprocess/shared.hlsl\"")
	combo := strings.index(text, "DynamicCombo( D_TEST_BLUR_QUALITY")
	testing.expect(t, common >= 0 && common < combo && combo < include, "the tier is declared first in COMMON")

	plan.mode = .Attribute
	out2, notes := sq.generate(&program, &a, plan, editable, renamed)
	text2 := out2[0].text
	testing.expect(t, !strings.contains(text2, "DynamicCombo( D_TEST_BLUR_QUALITY"), "attribute mode declares no combo")
	testing.expect(t, strings.contains(text2, "TestBlurQuality <= 0 ?"), "attribute mode picks at run time")
	testing.expect(t, !strings.contains(text2, "[unroll]"), "a run-time count cannot unroll")
	testing.expect(t, strings.contains(text2, "s < TEST_BLUR_PICK( 4, 8, 12, kSteps )"), "a constant's uses pick, its declaration stays")
	testing.expect(t, len(notes) > 0, "the feature that only a combo can turn off is noted")
}

// Values edited in the sidecar survive a run; untouched ones take the new
// suggestion; the sidecar reads back as written.
@(test)
shader_quality_sidecar_keeps_edits :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	program := program_of(SHADER)
	a := sq.analyse(&program)
	plan := sq.make_plan(&a, "/p/test_blur.shader", nil)
	for &p in plan.parts {
		if p.id == "TAPS" {
			p.values = {.Lowest = 1, .Low = 1, .Medium = 4, .High = 6}
		}
	}
	plan.follow = .Water
	text := sq.write_sidecar(plan)
	read, e := sq.read_sidecar(text)
	testing.expect_value(t, e, "")
	testing.expect_value(t, read.follow, sq.Follow.Water)
	testing.expect_value(t, len(read.parts), len(plan.parts))
	suggestion := make(map[string][sq.Tier]int, context.temp_allocator)
	suggestion["kSteps"] = {.Lowest = 2, .Low = 6, .Medium = 10, .High = 16}
	again := sq.make_plan(&a, "/p/test_blur.shader", read, suggestion)
	testing.expect_value(t, again.follow, sq.Follow.Water)
	for p in again.parts {
		switch p.id {
		case "TAPS":
			testing.expect_value(t, p.values, [sq.Tier]int{.Lowest = 1, .Low = 1, .Medium = 4, .High = 6})
		case "kSteps":
			testing.expect_value(t, p.values, [sq.Tier]int{.Lowest = 2, .Low = 6, .Medium = 10, .High = 16})
		}
	}
	_, bad := sq.read_sidecar("[TAPS]\nvalues = 1 2 3\n")
	testing.expect(t, strings.contains(bad, "line 2"), "a short values line names its line")
}

// SSIM is 1 and PSNR infinite for the same picture; a blurred copy is close
// but not the same, and noise is further.
@(test)
shader_quality_image_difference :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, h := 64, 48
	a := sq.Image{w, h, make([]u8, w * h * 4, context.temp_allocator)}
	b := sq.Image{w, h, make([]u8, w * h * 4, context.temp_allocator)}
	c := sq.Image{w, h, make([]u8, w * h * 4, context.temp_allocator)}
	for y in 0 ..< h {
		for x in 0 ..< w {
			i := (y * w + x) * 4
			v := u8((x * 4 + y * 2) % 256)
			if (x / 8 + y / 8) % 2 == 0 {
				v = 255 - v
			}
			a.pixels[i], a.pixels[i + 1], a.pixels[i + 2], a.pixels[i + 3] = v, v, v, 255
			near := u8(clamp(int(v) + ((x + y) % 3) - 1, 0, 255))
			b.pixels[i], b.pixels[i + 1], b.pixels[i + 2], b.pixels[i + 3] = near, near, near, 255
			noise := u8((x * 7919 + y * 104729) % 256)
			c.pixels[i], c.pixels[i + 1], c.pixels[i + 2], c.pixels[i + 3] = noise, noise, noise, 255
		}
	}
	same := sq.compare(a, a)
	testing.expect(t, same.same && same.ssim > 0.9999 && math.is_inf(same.psnr), "a picture is the same as itself")
	close := sq.compare(a, b)
	far := sq.compare(a, c)
	testing.expect(t, close.ssim > 0.95 && close.psnr > 40, "a one-level change stays close")
	testing.expect(t, far.ssim < close.ssim && far.psnr < close.psnr, "noise is further than a small change")
}

// A post process's Render gets the tier first, once.
@(test)
shader_quality_patches_render_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	source := "public sealed class Glow : BasePostProcess<Glow>\n{\n\tpublic override void Render()\n\t{\n\t\tBlit( x, \"Glow\" );\n\t}\n}\n"
	plan := sq.Plan{name = "HUD_GLOW", shader = "hud_glow.shader"}
	once, changed, ok := sq.patch_render(source, plan)
	testing.expect(t, ok && changed, "Render was patched")
	testing.expect(t, strings.contains(once, "\t{\n\t\tHudGlowQuality.Apply( Attributes ); // toolgun shader quality\n\t\tBlit"), "the line opens Render's body")
	twice, changed_again, _ := sq.patch_render(once, plan)
	testing.expect(t, !changed_again && twice == once, "a second run changes nothing")
}

// The whole tool on a project: the tiered shader, the sidecar, the C# that
// sets the tier (a post process's component patched), and a second run that
// keeps a value edited in the sidecar.
@(test)
shader_quality_writes_a_project :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	put_file(t, join(root, "test.sbproj"), "{}")
	shader := join(root, "Assets", "shaders", "test_blur.shader")
	put_file(t, shader, SHADER)
	component := join(root, "Code", "Blur.cs")
	put_file(t, component, "public sealed class Blur : BasePostProcess<Blur>\n{\n\tstatic Material M = Material.FromShader( \"shaders/test_blur.shader\" );\n\tpublic override void Render()\n\t{\n\t\tBlit( b, \"Blur\" );\n\t}\n}\n")
	s := adapters.os_services()
	q, e := usecases.shader_quality(s, {path = shader, write = true, bench = true})
	testing.expect_value(t, e, "")
	testing.expect_value(t, q.project, root)
	out := read_text(join(root, "Assets", "shaders", "test_blur_quality.shader"))
	testing.expect(t, strings.contains(out, "D_TEST_BLUR_QUALITY"), "the tiered shader was written")
	glue := read_text(join(root, "Code", "ShaderQuality", "TestBlurQuality.cs"))
	testing.expect(t, strings.contains(glue, "[ConVar( \"test_blur_quality\"") && strings.contains(glue, "[Change]") && strings.contains(glue, "ConsoleSystem.GetValue( \"r_dof_quality\" )"), "the convar follows post processing")
	patched := read_text(component)
	testing.expect(t, strings.contains(patched, "\"shaders/test_blur_quality.shader\"") && strings.contains(patched, "TestBlurQuality.Apply( Attributes );"), "the component draws the tiered shader at the tier")
	bench := read_text(join(root, "Editor", "ShaderQuality", "TestBlurQualityBench.cs"))
	testing.expect(t, strings.contains(bench, "GetAllComponents<Blur>()"), "the bench turns the project's component off for its baseline")
	// The C# is written as C#: braces and interpolation holes, no formatting leftovers.
	testing.expect(t, strings.contains(glue, "public static class TestBlurQuality\n{\n") && strings.contains(glue, "public static int Quality { get; set; } = -1;") && strings.contains(glue, "quality: {oldValue} -> {newValue}\" );\n\t}\n"), "the glue class is valid C#")
	testing.expect(t, strings.contains(bench, "json.Append( $\"{{\\\"shader\\\":\\\"test_blur_quality.shader\\\",\\\"width\\\":{width},\\\"height\\\":{height},\\\"when\\\":\\\"{DateTime.UtcNow:yyyy-MM-dd HH:mm:ss} UTC\\\""), "the bench's JSON header is an interpolated string")
	testing.expect(t, !strings.contains(glue, "%!") && !strings.contains(bench, "%!"), "nothing left over from formatting")

	sidecar := join(root, "Assets", "shaders", "test_blur.quality")
	text := read_text(sidecar)
	edited, _ := strings.replace(text, "values = 2 3 5 6", "values = 1 2 4 6", 1, context.temp_allocator)
	testing.expect(t, edited != text, "the sidecar holds TAPS's values")
	put_file(t, sidecar, edited)
	q2, e2 := usecases.shader_quality(s, {path = shader, write = true})
	testing.expect_value(t, e2, "")
	for p in q2.plan.parts {
		if p.id == "TAPS" {
			testing.expect_value(t, p.values, [sq.Tier]int{.Lowest = 1, .Low = 2, .Medium = 4, .High = 6})
		}
	}
	testing.expect(t, strings.contains(read_text(join(root, "Assets", "shaders", "test_blur_quality.shader")), "TEST_BLUR_PICK( 1, 2, 4, 6 )"), "the edit reaches the shader")
	testing.expect_value(t, strings.count(read_text(component), "TestBlurQuality.Apply"), 1)
}
