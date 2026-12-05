package shaderq

import "core:fmt"
import "core:strings"

// The C# that picks the tier, as the tutorial writes it: a [ConVar] with
// [Change], the video setting read through ConsoleSystem.GetValue, and
// Attributes.SetCombo / Attributes.Set on what draws the shader.
glue_class :: proc(plan: Plan, allocator := context.allocator) -> string {
	context.allocator = allocator
	n := names_of(plan.name, context.temp_allocator)
	follow := FOLLOWS[plan.follow]
	b := strings.builder_make()
	fmt.sbprintf(&b, "// Made by toolgun shader quality from %s; it writes this file again when it runs.\n", sidecar_name(plan.shader, context.temp_allocator))
	strings.write_string(&b, "using System;\nusing Sandbox;\n\n")
	fmt.sbprintf(&b, "/// <summary>\n/// The tier %s draws at: 0 lowest, 1 low, 2 medium, 3 high (as written).\n", plan.output)
	if plan.follow == .Project {
		fmt.sbprintf(&b, "/// Set by the convar %s.\n", n.convar)
	} else {
		fmt.sbprintf(&b, "/// Follows the %s video setting (%s) unless the convar %s forces a tier.\n", follow.label, follow.convars, n.convar)
	}
	strings.write_string(&b, "/// </summary>\n")
	fmt.sbprintf(&b, "public static class %s\n{{\n", n.attribute)
	default_value := plan.follow == .Project ? 3 : -1
	fmt.sbprintf(&b, "\t/// <summary>-1 follows the video settings; 0 to 3 forces a tier.</summary>\n")
	fmt.sbprintf(&b, "\t[ConVar( \"%s\", ConVarFlags.Saved, Min = -1, Max = 3, Help = \"%s quality: -1 follows the video settings, 0 lowest to 3 high\" )]\n", n.convar, plan.shader)
	strings.write_string(&b, "\t[Change]\n")
	fmt.sbprintf(&b, "\tpublic static int Quality {{ get; set; }} = %d;\n\n", default_value)
	strings.write_string(&b, "\tprivate static void OnQualityChanged( int oldValue, int newValue )\n\t{\n")
	fmt.sbprintf(&b, "\t\tLog.Info( $\"%s quality: {{oldValue}} -> {{newValue}}\" );\n\t}}\n\n", plan.shader)
	strings.write_string(&b, "\t/// <summary>The tier now: the convar's when it forces one, else the video setting's.</summary>\n")
	strings.write_string(&b, "\tpublic static int Tier => Quality >= 0 ? Math.Clamp( Quality, 0, 3 ) : FromVideoSettings();\n\n")
	if plan.follow != .Project {
		strings.write_string(&b, "\t/// <summary>A convar's value, or null when this s&box has no such convar (it reads back empty).</summary>\n")
		strings.write_string(&b, "\tstatic string Read( string name )\n\t{\n")
		strings.write_string(&b, "\t\tstring value = ConsoleSystem.GetValue( name );\n")
		strings.write_string(&b, "\t\treturn string.IsNullOrWhiteSpace( value ) ? null : value;\n\t}\n\n")
		strings.write_string(&b, "\t/// <summary>\n")
		fmt.sbprintf(&b, "\t/// The tier of the %s video setting, from the convars it sets:\n", follow.label)
		for label, t in follow.tiers {
			if label != "" {
				fmt.sbprintf(&b, "\t/// %d: %s.\n", int(t), label)
			}
		}
		strings.write_string(&b, "\t/// High (3, the shader as written) when this s&box has no such convar.\n")
		strings.write_string(&b, "\t/// </summary>\n")
	}
	strings.write_string(&b, "\tpublic static int FromVideoSettings()\n\t{\n")
	switch plan.follow {
	case .Post_Process:
		strings.write_string(&b, "\t\tif ( Read( \"r_dof_quality\" ) is not string dof ) return 3;\n")
		strings.write_string(&b, "\t\treturn Math.Clamp( dof.ToInt(), 0, 3 );\n")
	case .Ambient_Occlusion:
		strings.write_string(&b, "\t\tif ( Read( \"r_ao_quality\" ) is not string quality || Read( \"r_ao_resolution\" ) is not string resolution ) return 3;\n")
		strings.write_string(&b, "\t\tif ( quality.ToInt() <= 0 ) return 0;\n")
		strings.write_string(&b, "\t\tint divisor = resolution.ToInt();\n")
		strings.write_string(&b, "\t\treturn divisor >= 4 ? 1 : divisor == 3 ? 2 : 3;\n")
	case .Texture:
		strings.write_string(&b, "\t\tif ( Read( \"r_max_anisotropy\" ) is not string anisotropy ) return 3;\n")
		strings.write_string(&b, "\t\tint samples = anisotropy.ToInt();\n")
		strings.write_string(&b, "\t\treturn samples <= 4 ? 1 : samples <= 8 ? 2 : 3;\n")
	case .Shadows:
		strings.write_string(&b, "\t\tif ( Read( \"r.shadows.csm.maxcascades\" ) is not string cascades ) return 3;\n")
		strings.write_string(&b, "\t\treturn Math.Clamp( cascades.ToInt() - 1, 0, 3 );\n")
	case .Fog:
		strings.write_string(&b, "\t\tif ( Read( \"r_enable_volume_fog\" ) is not string fog || Read( \"volume_fog_width\" ) is not string width ) return 3;\n")
		strings.write_string(&b, "\t\tif ( fog.ToInt() == 0 ) return 0;\n")
		strings.write_string(&b, "\t\tint froxels = width.ToInt();\n")
		strings.write_string(&b, "\t\treturn froxels <= 60 ? 1 : froxels <= 120 ? 2 : 3;\n")
	case .Water:
		strings.write_string(&b, "\t\tif ( Read( \"r.water.detail\" ) is not string detail ) return 3;\n")
		strings.write_string(&b, "\t\treturn Math.Clamp( detail.ToInt() + 1, 1, 3 );\n")
	case .Project:
		strings.write_string(&b, "\t\treturn 3;\n")
	}
	strings.write_string(&b, "\t}\n\n")
	strings.write_string(&b, "\t/// <summary>Sets the tier on what draws the shader: a post process's Attributes in Render, a scene's RenderAttributes, a SceneObject's Attributes.</summary>\n")
	strings.write_string(&b, "\tpublic static void Apply( RenderAttributes attributes )\n\t{\n")
	strings.write_string(&b, "\t\tint tier = Tier;\n")
	if plan.mode == .Combo {
		fmt.sbprintf(&b, "\t\t// The combo counts down from High, so a draw nothing sets it on stays as written.\n\t\tattributes.SetCombo( \"%s\", 3 - tier );\n", n.combo)
	}
	fmt.sbprintf(&b, "\t\tattributes.Set( \"%s\", tier );\n", n.attribute)
	strings.write_string(&b, "\t}\n}\n")
	return strings.to_string(b)
}

// For a material shader: a scene system that sets the tier on the scene's
// render attributes every frame, so every material drawing it follows.
glue_system :: proc(plan: Plan, allocator := context.allocator) -> string {
	context.allocator = allocator
	n := names_of(plan.name, context.temp_allocator)
	b := strings.builder_make()
	fmt.sbprintf(&b, "// Made by toolgun shader quality from %s; it writes this file again when it runs.\n", sidecar_name(plan.shader, context.temp_allocator))
	strings.write_string(&b, "using Sandbox;\n\n")
	fmt.sbprintf(&b, "/// <summary>Sets %s's tier on every scene, so each material drawing %s follows the video settings live.</summary>\n", n.attribute, plan.output)
	fmt.sbprintf(&b, "public sealed class %sSystem : GameObjectSystem\n{{\n", n.attribute)
	fmt.sbprintf(&b, "\tpublic %sSystem( Scene scene ) : base( scene )\n\t{{\n", n.attribute)
	fmt.sbprintf(&b, "\t\tListen( Stage.StartUpdate, 0, Apply, \"%s\" );\n\t}}\n\n", n.attribute)
	fmt.sbprintf(&b, "\tvoid Apply() => %s.Apply( Scene.RenderAttributes );\n}}\n", n.attribute)
	return strings.to_string(b)
}

// For a post-process shader no component draws yet: one that does, as the
// tutorial's Render does, the tier set before the blit.
glue_effect :: proc(plan: Plan, shader_asset: string, allocator := context.allocator) -> string {
	context.allocator = allocator
	n := names_of(plan.name, context.temp_allocator)
	class := strings.trim_suffix(n.attribute, "Quality")
	b := strings.builder_make()
	fmt.sbprintf(&b, "// Made by toolgun shader quality from %s; it writes this file again when it runs.\n", sidecar_name(plan.shader, context.temp_allocator))
	strings.write_string(&b, "using Sandbox;\nusing Sandbox.Rendering;\n\n")
	fmt.sbprintf(&b, "/// <summary>Draws %s over the camera at the tier %s picks.</summary>\n", plan.output, n.attribute)
	fmt.sbprintf(&b, "[Title( \"%s (quality tiers)\" ), Category( \"Post Processing\" ), Icon( \"tune\" )]\n", class)
	fmt.sbprintf(&b, "public sealed class %sEffect : BasePostProcess<%sEffect>\n{{\n", class, class)
	fmt.sbprintf(&b, "\tstatic Material Shader = Material.FromShader( \"%s\" );\n\n", shader_asset)
	strings.write_string(&b, "\tpublic override void Render()\n\t{\n")
	fmt.sbprintf(&b, "\t\t%s.Apply( Attributes );\n", n.attribute)
	strings.write_string(&b, "\t\tvar blit = BlitMode.WithBackbuffer( Shader, Stage.AfterPostProcess, 100, false );\n")
	fmt.sbprintf(&b, "\t\tBlit( blit, \"%s\" );\n\t}}\n}}\n", class)
	return strings.to_string(b)
}

// The line a post process's Render gets, and the comment that marks it.
APPLY_MARK :: "// toolgun shader quality"

// Adds `<Name>Quality.Apply( Attributes );` as the first line of Render() in
// C# that draws the shader. ok is false when the file has no Render; changed
// is false when the line is there already.
patch_render :: proc(source: string, plan: Plan, allocator := context.allocator) -> (text: string, changed, ok: bool) {
	n := names_of(plan.name, context.temp_allocator)
	line := fmt.tprintf("%s.Apply( Attributes ); %s", n.attribute, APPLY_MARK)
	if strings.contains(source, line) {
		return source, false, true
	}
	at := strings.index(source, "void Render()")
	if at < 0 {
		return source, false, false
	}
	brace := strings.index_byte(source[at:], '{')
	if brace < 0 {
		return source, false, false
	}
	brace += at
	// The body's indent: the Render line's own, one tab more.
	line_start := strings.last_index_byte(source[:at], '\n') + 1
	indent := source[line_start:at]
	for len(indent) > 0 && indent[len(indent) - 1] != ' ' && indent[len(indent) - 1] != '\t' {
		indent = indent[:len(indent) - 1]
	}
	lead := len(indent) - len(strings.trim_left_space(indent))
	text = strings.concatenate({source[:brace + 1], "\n", indent[:lead], "\t", line, source[brace + 1:]}, allocator)
	return text, true, true
}
