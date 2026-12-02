using System.Reflection;

namespace Toolgun.Hook;

/// <summary>
/// A toolgun-blue border around the editor's loading window (Editor.EditorSplashScreen) with a
/// "TOOLGUN" tab in its top left corner, so it shows toolgun is in. The window draws itself in
/// Pump while the project loads; after each Pump the frame is added to a window that has none
/// yet. Everything is found by name; when anything is missing the window is left as s&amp;box
/// draws it.
/// </summary>
internal static class SplashTab
{
	const string Text = "TOOLGUN";

	// The frame lies over the whole window and lets the mouse through to it.
	const string FrameStyle =
		"position: absolute; top: 0px; left: 0px; right: 0px; bottom: 0px; " +
		"border-width: 2px; border-color: #2263d7; pointer-events: none;";

	// The tab sits in the frame's top left corner, flush with both edges.
	const string TabStyle =
		"position: absolute; top: 0px; left: 0px; padding: 3px 10px 4px 8px; " +
		"border-bottom-right-radius: 5px; " +
		"background-color: #2263d7; color: #ffffff; font-size: 10px; font-weight: 700; letter-spacing: 1px;";

	// The loader's colours: the [cycl] clan tag of Call of Duty: World at War, as
	// recreated in waw-color-tags (js/cycl.js). The engine's colour codes ^1..^5 step
	// every 100 ms: the bar is cut into Segments cells, a new colour wipes in one cell
	// per step, and the next colour follows once the wipe has crossed the bar.
	static readonly string[] Palette = ["#FF3333", "#00FF00", "#FFFF00", "#0000FF", "#00FFFF"];
	static readonly string[] PaletteStyles = Array.ConvertAll( Palette, colour => $"background-color: {colour};" );
	const int StepMs = 100;
	const int Segments = 12;
	const string SegmentStyle = "flex-grow: 1; height: 100%;";

	// Kept so the detour lives as long as the program.
	static MonoMod.RuntimeDetour.Hook pumpHook;
	static FieldInfo singletonField;
	static FieldInfo progressBarField;
	static object tabbedWindow;
	static bool failed;

	static object[] segments;
	static int shownStep = -1;
	static readonly System.Diagnostics.Stopwatch clock = new();
	static bool loaderFailed;

	internal static void Install( Assembly tools )
	{
		const BindingFlags Statics = BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
		const BindingFlags Instance = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
		var splash = tools.GetType( "Editor.EditorSplashScreen" );
		var pump = splash?.GetMethod( "Pump", Statics, Type.EmptyTypes );
		singletonField = splash?.GetField( "Singleton", Statics );
		if ( pump is null || singletonField is null )
		{
			Log.Write( "loading window tab skipped: EditorSplashScreen.Pump or Singleton is gone" );
			return;
		}
		progressBarField = splash.GetField( "ProgressBar", Instance );
		loaderFailed = progressBarField is null;

		pumpHook = new MonoMod.RuntimeDetour.Hook( pump, AroundPump );
		Log.Write( "loading window tab installed" );
	}

	// Before s&box draws the window: the frame on a new window, and the loader's colours
	// for this step, so the drawing shows both.
	static void AroundPump( Action orig )
	{
		if ( !failed )
		{
			try
			{
				var window = singletonField.GetValue( null );
				if ( window is not null && !ReferenceEquals( window, tabbedWindow ) )
				{
					AddTab( window );
					tabbedWindow = window;
					segments = null;
					Log.Write( "loading window tab shown" );
				}
				if ( window is not null && !loaderFailed )
					Cycle( window );
			}
			catch ( Exception e )
			{
				// Once is enough: the window goes on as s&box draws it.
				failed = true;
				Log.Write( $"loading window tab not shown: {e}" );
			}
		}
		orig();
	}

	// cycl.js: base = the incoming colour, +1 each time the wipe crosses the bar;
	// pos = the wipe's cell, +1 per step. Cells before pos have the new colour, the
	// rest keep the one before it. The colours change only when the step does.
	static void Cycle( object window )
	{
		if ( segments is null )
		{
			segments = MakeSegments( window );
			if ( segments is null )
				return;
			clock.Restart();
			shownStep = -1;
		}
		var step = (int)(clock.ElapsedMilliseconds / StepMs);
		if ( step == shownStep )
			return;
		shownStep = step;
		var colour = step / Segments % Palette.Length;
		var pos = step % Segments;
		var previous = (colour + Palette.Length - 1) % Palette.Length;
		for ( var i = 0; i < segments.Length; i++ )
			SetStyle( segments[i], PaletteStyles[i < pos ? colour : previous] );
	}

	// The progress bar keeps its width (s&box sets it as loading goes); its fill becomes
	// a row of cells.
	static object[] MakeSegments( object window )
	{
		var bar = progressBarField.GetValue( window );
		if ( bar is null )
		{
			loaderFailed = true;
			return null;
		}
		SetStyle( bar, "flex-direction: row; background-color: transparent;" );
		var panelType = bar.GetType();
		var cells = new object[Segments];
		for ( var i = 0; i < cells.Length; i++ )
		{
			cells[i] = Activator.CreateInstance( panelType );
			AddChild( bar, cells[i], panelType );
			SetStyle( cells[i], SegmentStyle );
		}
		return cells;
	}

	// The frame goes last into window.Root, so it draws over the splash image and text.
	static void AddTab( object window )
	{
		const BindingFlags Instance = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
		var root = window.GetType().GetProperty( "Root", Instance )?.GetValue( window )
			?? throw new MissingMemberException( "PanelWindow.Root" );

		var ui = root.GetType().Assembly;
		var panelType = ui.GetType( "Sandbox.UI.Panel" ) ?? FindType( "Sandbox.UI.Panel" )
			?? throw new TypeLoadException( "Sandbox.UI.Panel" );
		var labelType = ui.GetType( "Sandbox.UI.Label" ) ?? FindType( "Sandbox.UI.Label" )
			?? throw new TypeLoadException( "Sandbox.UI.Label" );

		var frame = Activator.CreateInstance( panelType );
		AddChild( root, frame, panelType );
		SetStyle( frame, FrameStyle );

		var label = Activator.CreateInstance( labelType );
		labelType.GetProperty( "Text", Instance ).SetValue( label, Text );
		labelType.GetProperty( "Selectable", Instance )?.SetValue( label, false );
		AddChild( frame, label, labelType );
		SetStyle( label, TabStyle );
	}

	static void AddChild( object parent, object child, Type childType )
	{
		const BindingFlags Instance = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
		var addChild = parent.GetType().GetMethods( Instance )
			.First( m => m.Name == "AddChild" && m.IsGenericMethodDefinition && m.GetParameters() is [var p] && p.ParameterType.IsGenericParameter )
			.MakeGenericMethod( childType );
		addChild.Invoke( parent, [child] );
	}

	static void SetStyle( object panel, string css )
	{
		const BindingFlags Instance = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
		var style = panel.GetType().GetProperty( "Style", Instance ).GetValue( panel );
		style.GetType().GetMethod( "Set", Instance, [typeof( string )] ).Invoke( style, [css] );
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
