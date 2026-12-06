using System;
using System.Reflection;
using Editor;
using Sandbox;
using Toolgun.Hook;

namespace Toolgun.Live;

/// <summary>
/// The TOOLGUN button at the top of the editor window, among the title bar's buttons (the
/// project's badge, its settings): in their row, so it covers nothing and stays put whatever
/// the docks do. A click opens toolgun's window for this editor's project, or brings it to
/// the front; a right click lists the tools to open one directly. The title bar empties that
/// row and builds it again (TitleBar.OnHotload, on a refresh and when project settings are
/// saved), so the button goes back in after each build.
/// </summary>
public class ToolgunButton : Widget
{
	// The loading window's tab (SplashTab.cs): toolgun blue, white bold capitals.
	static readonly Color Blue = Color.Parse( "#2263d7" ).Value;
	static readonly Color Hover = Color.Parse( "#3474e6" ).Value;
	static readonly Color Pressed = Color.Parse( "#1b51b3" ).Value;

	// The loader's colours (SplashTab's cycl palette), as a strip under the name.
	static readonly Color[] Palette = Array.ConvertAll( ["#FF3333", "#00FF00", "#FFFF00", "#0000FF", "#00FFFF"], x => Color.Parse( x ).Value );

	// A hair space between the letters: the tab's letter spacing.
	static readonly string Label = string.Join( "\u200A", "TOOLGUN".ToCharArray() );

	static readonly (string Key, string Name, string Icon)[] Tools =
	[
		("retargeter", "Retargeter", "directions_run"),
		("rigger", "Rigger", "accessibility_new"),
		("arm_retargeter", "Arm Retargeter", "front_hand"),
		("weapon_importer", "Weapon Importer", "hardware"),
		("ragdoll", "Ragdoll and hitboxes", "airline_seat_flat"),
		("lod", "LODs and collision", "layers"),
		("material", "Material converter", "texture"),
		("face_shapes", "Face shapes", "face"),
		("asset_check", "Asset check", "fact_check"),
		("shader_quality", "Shader quality", "tune"),
		("unity_importer", "Unity importer", "input"),
		("unreal_importer", "Unreal importer", "input"),
		("godot_importer", "Godot importer", "input"),
	];

	static ToolgunButton current;
	static bool hooked;

	public ToolgunButton() : base( null )
	{
		FixedSize = new Vector2( 92, 32 );
		Cursor = CursorShape.Finger;
		ToolTip = "toolgun: open toolgun's window on this project, or bring it to the front.\nRight-click to open one tool.";
	}

	/// <summary>
	/// Puts the button in the title bar's row of buttons, once; the first time, also after
	/// every rebuild of that row.
	/// </summary>
	public static void Place( EditorMainWindow window )
	{
		try
		{
			var titleBar = window?.MenuWidget;
			var row = titleBar?.GetType().GetProperty( "TitleBarButtons" )?.GetValue( titleBar ) as TitleBarButtons;
			if ( row is null )
			{
				Api.Log( "toolgun button not shown: the editor window has no title bar buttons" );
				return;
			}
			if ( !hooked )
			{
				hooked = true;
				var rebuild = titleBar.GetType().GetMethod( "OnHotload", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic, Type.EmptyTypes );
				if ( rebuild is not null )
					Api.Detour( rebuild, new Action<Action<Widget>, Widget>( AfterRebuild ) );
			}
			Add( row );
		}
		catch ( Exception e )
		{
			Api.Log( $"toolgun button not shown: {e}" );
		}
	}

	static void AfterRebuild( Action<Widget> orig, Widget titleBar )
	{
		orig( titleBar );
		try
		{
			if ( titleBar.GetType().GetProperty( "TitleBarButtons" )?.GetValue( titleBar ) is TitleBarButtons row )
				Add( row );
		}
		catch ( Exception e )
		{
			Api.Log( $"toolgun button not put back: {e}" );
		}
	}

	static void Add( TitleBarButtons row )
	{
		if ( current is not null && current.IsValid && current.Parent == row )
			return;
		current = new ToolgunButton();
		row.Add( current );
		Api.Log( "toolgun button shown" );
	}

	protected override void OnPaint()
	{
		var pill = new Rect( LocalRect.Left + 6, LocalRect.Top + 5, LocalRect.Width - 12, LocalRect.Height - 10 );
		Paint.Antialiasing = true;
		Paint.ClearPen();
		Paint.SetBrush( Paint.HasPressed ? Pressed : Paint.HasMouseOver ? Hover : Blue );
		Paint.DrawRect( pill, 4 );

		// The strip: one cell per colour, under the name, clear of the corners.
		var strip = new Rect( pill.Left + 6, pill.Bottom - 4, pill.Width - 12, 2 );
		var cell = strip.Width / Palette.Length;
		for ( var i = 0; i < Palette.Length; i++ )
		{
			Paint.SetBrush( Palette[i] );
			Paint.DrawRect( new Rect( strip.Left + cell * i, strip.Top, cell, strip.Height ) );
		}

		Paint.SetPen( Color.White );
		Paint.SetDefaultFont( 8, 700 );
		Paint.DrawText( new Rect( pill.Left, pill.Top, pill.Width, pill.Height - 3 ), Label, TextFlag.Center );
	}

	protected override void OnMouseClick( MouseEvent e )
	{
		if ( e.LeftMouseButton )
			Open( null );
	}

	protected override void OnMouseRightClick( MouseEvent e )
	{
		var menu = new Menu( this );
		menu.AddOption( "toolgun window", "open_in_new", () => Open( null ) );
		menu.AddSeparator();
		foreach ( var tool in Tools )
		{
			var key = tool.Key;
			menu.AddOption( tool.Name, tool.Icon, () => Open( key ) );
		}
		menu.OpenAtCursor();
		e.Accepted = true;
	}

	static void Open( string tool )
	{
		try
		{
			Api.OpenWindow( Sandbox.Project.Current?.GetRootPath(), tool );
		}
		catch ( Exception e )
		{
			Api.Log( $"toolgun window not opened: {e.Message}" );
			new Sandbox.Diagnostics.Logger( "toolgun" ).Warning( $"toolgun's window did not open: {e.Message}" );
		}
	}
}
