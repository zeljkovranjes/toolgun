using System.Reflection;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Live;

/// <summary>
/// toolgun inside the editor: a TOOLGUN button at the top of the editor window that opens
/// toolgun's window for this editor, and toolgun's MCP tools beside s&amp;box's own. Both are
/// C# against the editor's API (Live/Source), compiled in memory once Sandbox.Tools loads, so
/// they build against the s&amp;box that runs and an API change costs only the file it breaks.
/// The compile runs beside the editor's start; the button goes in once both are done.
/// </summary>
internal static class Extras
{
	static readonly object gate = new();
	static Compiled live;
	static object window;

	// Kept so the detour lives as long as the program.
	static Detour startupHook;

	internal static void Install( Assembly tools )
	{
		const BindingFlags Instance = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
		var startup = tools.GetType( "Editor.EditorMainWindow" )?.GetMethod( "Startup", Instance, Type.EmptyTypes );
		if ( startup is null )
		{
			Log.Write( "toolgun button and MCP tools skipped: EditorMainWindow.Startup is gone" );
			return;
		}
		startupHook = Detours.On( startup, AfterStartup );
		var thread = new Thread( () => Build( tools ) ) { Name = "toolgun live compile", IsBackground = true, Priority = ThreadPriority.BelowNormal };
		thread.Start();
	}

	static void Build( Assembly tools )
	{
		try
		{
			var compiled = Compiler.Build( tools );
			if ( compiled is null )
				return;
			compiled.Start();
			lock ( gate )
			{
				live = compiled;
				if ( window is not null )
					live.Attach( window );
			}
		}
		catch ( Exception e )
		{
			Log.Write( $"toolgun button and MCP tools not added: {e}" );
		}
	}

	static void AfterStartup( Action<object> orig, object editor )
	{
		orig( editor );
		try
		{
			lock ( gate )
			{
				window = editor;
				live?.Attach( editor );
			}
		}
		catch ( Exception e )
		{
			Log.Write( $"toolgun button not shown: {e}" );
		}
	}
}
