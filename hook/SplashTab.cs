using System.Reflection;

namespace Toolgun.Hook;

/// <summary>
/// A "TOOLGUN" tab at the top right of the editor's loading window (Editor.EditorSplashScreen),
/// so it shows toolgun is in. The window draws itself in Pump while the project loads; after
/// each Pump the tab is added to a window that has none yet. Everything is found by name;
/// when anything is missing the window is left as s&amp;box draws it.
/// </summary>
internal static class SplashTab
{
	const string Text = "TOOLGUN";

	// The tab hangs from the top edge of the splash image, in toolgun's blue.
	const string TabStyle =
		"position: absolute; top: 0px; right: 16px; padding: 4px 10px 5px 10px; " +
		"border-bottom-left-radius: 5px; border-bottom-right-radius: 5px; " +
		"background-color: #2263d7; color: #ffffff; font-size: 10px; font-weight: 700; letter-spacing: 1px;";

	// Kept so the detour lives as long as the program.
	static MonoMod.RuntimeDetour.Hook pumpHook;
	static FieldInfo singletonField;
	static object tabbedWindow;
	static bool failed;

	internal static void Install( Assembly tools )
	{
		const BindingFlags Statics = BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
		var splash = tools.GetType( "Editor.EditorSplashScreen" );
		var pump = splash?.GetMethod( "Pump", Statics, Type.EmptyTypes );
		singletonField = splash?.GetField( "Singleton", Statics );
		if ( pump is null || singletonField is null )
		{
			Log.Write( "loading window tab skipped: EditorSplashScreen.Pump or Singleton is gone" );
			return;
		}

		pumpHook = new MonoMod.RuntimeDetour.Hook( pump, AfterPump );
		Log.Write( "loading window tab installed" );
	}

	static void AfterPump( Action orig )
	{
		orig();
		if ( failed )
			return;

		try
		{
			var window = singletonField.GetValue( null );
			if ( window is null || ReferenceEquals( window, tabbedWindow ) )
				return;

			AddTab( window );
			tabbedWindow = window;
			Log.Write( "loading window tab shown" );
		}
		catch ( Exception e )
		{
			// Once is enough: the window goes on without the tab.
			failed = true;
			Log.Write( $"loading window tab not shown: {e}" );
		}
	}

	// window.Root's first child is the splash image panel (position: relative), which the
	// tab is placed in.
	static void AddTab( object window )
	{
		const BindingFlags Instance = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
		var root = window.GetType().GetProperty( "Root", Instance )?.GetValue( window )
			?? throw new MissingMemberException( "PanelWindow.Root" );
		var children = (System.Collections.IEnumerable)root.GetType().GetProperty( "Children", Instance )?.GetValue( root )
			?? throw new MissingMemberException( "Panel.Children" );
		object image = null;
		foreach ( var child in children )
		{
			image = child;
			break;
		}
		if ( image is null )
			throw new InvalidOperationException( "the loading window has no image panel yet" );

		var labelType = image.GetType().Assembly.GetType( "Sandbox.UI.Label" )
			?? FindType( "Sandbox.UI.Label" )
			?? throw new TypeLoadException( "Sandbox.UI.Label" );
		var label = Activator.CreateInstance( labelType );
		labelType.GetProperty( "Text", Instance ).SetValue( label, Text );
		labelType.GetProperty( "Selectable", Instance )?.SetValue( label, false );

		var addChild = image.GetType().GetMethods( Instance )
			.First( m => m.Name == "AddChild" && m.IsGenericMethodDefinition && m.GetParameters() is [var p] && p.ParameterType.IsGenericParameter )
			.MakeGenericMethod( labelType );
		addChild.Invoke( image, [label] );

		var style = labelType.GetProperty( "Style", Instance ).GetValue( label );
		style.GetType().GetMethod( "Set", Instance, [typeof( string )] ).Invoke( style, [TabStyle] );
	}

	static Type FindType( string name )
	{
		foreach ( var assembly in AppDomain.CurrentDomain.GetAssemblies() )
		{
			if ( assembly.GetType( name ) is { } type )
				return type;
		}
		return null;
	}
}
