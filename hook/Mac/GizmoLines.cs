using System.Reflection;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Mac;

/// <summary>
/// s&amp;box draws gizmo and debug lines with materials/gizmo/line.vmat, whose shader widens each
/// line in a geometry shader. MoltenVK has no geometry shaders: the engine leaves that stage
/// out, and Metal then refuses the pipeline, since the vertex shader writes no position and not
/// what the pixel shader reads ("Fragment input(s) user(locn1),user(locn2) mismatching vertex
/// shader output"). So no line is drawn, and the engine logs the failure every frame. Here the
/// lines load the gizmo solid material instead (materials/gizmo/solid.vmat), whose vertex and
/// pixel shaders draw line lists as they are: one pixel wide, with the line's colour, depth test
/// and depth bias, though not its thickness or dash pattern.
/// </summary>
internal static class GizmoLines
{
	const string Line = "materials/gizmo/line.vmat";
	const string Solid = "materials/gizmo/solid.vmat";

	// Kept so the detour lives as long as the program.
	static Detour hook;
	static PropertyInfo shader, shaderPath;
	static object solid;
	static int decided;

	internal static void Install( Assembly engine )
	{
		var material = engine.GetType( "Sandbox.Material" );
		var load = material?.GetMethod( "Load", BindingFlags.Public | BindingFlags.Static, [typeof( string )] );
		shader = material?.GetProperty( "Shader", BindingFlags.Public | BindingFlags.Instance );
		shaderPath = shader?.PropertyType.GetProperty( "ResourcePath", BindingFlags.Public | BindingFlags.Instance );
		if ( load is null || load.ReturnType != material || shaderPath is null )
		{
			Log.Write( "mac: gizmo lines left as shipped: no Sandbox.Material.Load(string) or Material.Shader.ResourcePath" );
			return;
		}
		hook = new Detour( load, Load );
		Log.Write( $"mac: gizmo lines load {Solid}" );
	}

	static object Load( Func<string, object> orig, string path )
	{
		if ( decided < 0 || !string.Equals( path?.TrimStart( '/', '\\' ), Line, StringComparison.OrdinalIgnoreCase ) )
			return orig( path );
		if ( decided == 0 )
		{
			// A material that is missing loads as one with the error shader.
			solid = orig( Solid );
			var name = solid is null ? null : shaderPath.GetValue( shader.GetValue( solid ) ) as string;
			var usable = !string.IsNullOrEmpty( name ) && !name.EndsWith( "error.shader", StringComparison.OrdinalIgnoreCase );
			decided = usable ? 1 : -1;
			Log.Write( usable
				? $"mac: {Line} loads as {Solid} ({name}): MoltenVK has no geometry shaders"
				: $"mac: gizmo lines left as shipped: {Solid} has shader {name ?? "none"}" );
			if ( !usable )
				return orig( path );
		}
		return solid;
	}
}
