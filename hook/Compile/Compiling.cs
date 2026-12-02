using System.Reflection;
using System.Runtime.CompilerServices;

namespace Toolgun.Hook.Compile;

/// <summary>
/// The patches that make the editor compile assets and shaders faster. Each has a name
/// TOOLGUN_SPEED_OFF can switch off (<see cref="Patches"/>), finds what it changes by name and
/// signature, leaves s&amp;box as shipped when that is gone or has another shape, and switches
/// itself off when it throws.
/// </summary>
internal static class Compiling
{
	/// <summary>
	/// Called once, when Sandbox.Tools has loaded: the engine is loaded by then, and the
	/// content build's assembly is found through the editor's own reference to it.
	/// </summary>
	[MethodImpl( MethodImplOptions.NoInlining )]
	internal static void Install( Assembly tools )
	{
		try
		{
			var build = tools.GetType( "Editor.EditorContentBuild" );
			var content = build?.GetField( "compiler", Patches.Statics )?.FieldType.Assembly;
			Assembly engine = null;
			foreach ( var assembly in AppDomain.CurrentDomain.GetAssemblies() )
			{
				if ( assembly.GetName().Name == "Sandbox.Engine" )
					engine = assembly;
			}

			// The timing goes on last in each group, so that it is outermost and times what the others changed.
			if ( build is null || content is null || content.GetName().Name != "Sandbox.ContentBuild" )
				Patches.Skipped( "compile", "Editor.EditorContentBuild.compiler (Sandbox.ContentBuild)" );
			else
			{
				Patch( AssetCache.Patch, () => AssetCache.Install( content ) );
				Patch( CompileTiming.Patch, () => CompileTiming.InstallContent( build, content ) );
			}

			if ( engine is null )
				Patches.Skipped( "compile", "Sandbox.Engine" );
			else
			{
				Patch( ShaderCache.Combos, () => ShaderCache.InstallCombos( engine ) );
				Patch( ShaderCache.Patch, () => ShaderCache.Install( engine ) );
				Patch( CompileTiming.Patch, () => CompileTiming.InstallShaders( tools, engine ) );
			}
		}
		catch ( Exception e )
		{
			Log.Write( $"compile: the compile patches were not made, s&box runs as shipped: {e}" );
		}
	}

	static void Patch( string name, Action install )
	{
		if ( !Patches.Enabled( name ) )
		{
			Log.Write( $"compile: {name} is off (TOOLGUN_SPEED_OFF)" );
			return;
		}

		try
		{
			install();
		}
		catch ( Exception e )
		{
			Log.Write( $"compile: {name} not installed, s&box runs as shipped: {e}" );
		}
	}
}
