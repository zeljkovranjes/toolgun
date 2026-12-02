using System.Reflection;

namespace Toolgun.Hook;

/// <summary>
/// A small "toolgun" mark at the right end of the editor's status bar, once the editor window
/// is up (Editor.EditorMainWindow.Startup): out of the way, beside the console counters.
/// Everything is found by name; when anything is missing the editor is left as it is.
/// </summary>
internal static class EditorBadge
{
	// Qt rich text: toolgun blue, the weight of the status bar's own labels.
	const string Text = "<span style=\"color:#2263d7; font-weight:600;\">toolgun</span>";
	const string Tip = "toolgun is in this editor. Turn it off with: toolgun hook off";

	// Kept so the detour lives as long as the program.
	static MonoMod.RuntimeDetour.Hook startupHook;

	internal static void Install( Assembly tools )
	{
		const BindingFlags Instance = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
		var window = tools.GetType( "Editor.EditorMainWindow" );
		var startup = window?.GetMethod( "Startup", Instance, Type.EmptyTypes );
		if ( startup is null )
		{
			Log.Write( "editor badge skipped: EditorMainWindow.Startup is gone" );
			return;
		}
		startupHook = new MonoMod.RuntimeDetour.Hook( startup, AfterStartup );
	}

	static void AfterStartup( Action<object> orig, object window )
	{
		orig( window );
		try
		{
			AddBadge( window );
			Log.Write( "editor badge shown" );
		}
		catch ( Exception e )
		{
			Log.Write( $"editor badge not shown: {e}" );
		}
	}

	static void AddBadge( object window )
	{
		const BindingFlags Instance = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
		var statusBar = window.GetType().GetProperty( "StatusBar", Instance )?.GetValue( window )
			?? throw new MissingMemberException( "Window.StatusBar" );
		var tools = statusBar.GetType().Assembly;
		var labelType = tools.GetType( "Editor.Label" ) ?? throw new TypeLoadException( "Editor.Label" );
		var widgetType = tools.GetType( "Editor.Widget" ) ?? throw new TypeLoadException( "Editor.Widget" );

		var label = labelType.GetConstructor( [typeof( string ), widgetType] )?.Invoke( [Text, null] )
			?? throw new MissingMethodException( "Label(string, Widget)" );
		labelType.GetProperty( "ToolTip", Instance )?.SetValue( label, Tip );
		statusBar.GetType().GetMethod( "AddWidgetRight", Instance )?.Invoke( statusBar, [label, 0] );
	}
}
