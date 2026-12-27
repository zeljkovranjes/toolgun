using System;
using System.Linq;
using Editor;
using Sandbox;
using Menu = Editor.Menu;

namespace HoldItem;

/// <summary>
/// The holds over time. Click to go there, drag a border to move it, right-click to change what
/// the hands do.
/// </summary>
public sealed class HoldStrip : Widget
{
	public static readonly (string Kind, string Name, string Icon)[] Kinds =
	{
		("left", "Left hand", "pan_tool_alt"),
		("right", "Right hand", "pan_tool_alt"),
		("both", "Both hands", "back_hand"),
		("use", "Use", "adjust"),
		("free", "Let go", "do_not_touch"),
	};

	private const float Pad = 6f, Top = 4f, Tall = 26f;

	private readonly HoldWindow _window;
	private int _border = -1;
	private float _drawn = -1f;

	public HoldStrip( HoldWindow window ) : base( window )
	{
		_window = window;
		FixedHeight = 48;
		MouseTracking = true;
		ToolTip = "Click to go there. Drag a border to move it. Right-click to change it.";
	}

	private HoldCharacter Character => _window.Character;
	private float X( float seconds ) => Pad + seconds / Math.Max( Character.Seconds, .01f ) * (Width - Pad * 2);
	private float Time( float x ) => Math.Clamp( (x - Pad) / Math.Max( Width - Pad * 2, 1f ), 0f, 1f ) * Character.Seconds;

	public static Color ColorOf( string kind ) => kind switch
	{
		"left" => Theme.Blue,
		"right" => Theme.Pink,
		"both" => Theme.Green,
		"use" => Theme.Red,
		_ => Theme.TextLight,
	};

	public void Tick()
	{
		if ( Character is { } c && c.Playhead != _drawn )
			Update();
	}

	protected override void OnPaint()
	{
		Paint.Antialiasing = true;
		Paint.ClearPen();
		Paint.SetBrush( Theme.ControlBackground );
		Paint.DrawRect( LocalRect, 3 );
		if ( Character is not { } character )
			return;
		_drawn = character.Playhead;
		var from = 0f;
		Paint.SetDefaultFont( 8 );
		foreach ( var block in character.Blocks )
		{
			var to = Math.Min( block.To, character.Seconds );
			var rect = new Rect( X( from ), Top, Math.Max( X( to ) - X( from ) - 1, 1 ), Tall );
			var here = _drawn >= from && _drawn < to;
			Paint.SetPen( here ? Color.White.WithAlpha( .7f ) : Color.Transparent, 1 );
			Paint.SetBrush( ColorOf( block.Kind ).WithAlpha( here ? .55f : .35f ) );
			Paint.DrawRect( rect.Shrink( .5f ), 3 );
			if ( rect.Width > 44 )
			{
				Paint.SetPen( Theme.Text );
				Paint.DrawText( rect.Shrink( 6, 0 ), Kinds.FirstOrDefault( k => k.Kind == block.Kind ).Name, TextFlag.LeftCenter | TextFlag.SingleLine );
			}
			from = block.To;
		}
		// Places worth a look, and the adjusted moments.
		Paint.ClearPen();
		foreach ( var mark in character.Frames?.Info.Marks ?? new() )
		{
			Paint.SetBrush( Theme.Yellow );
			Paint.DrawRect( new Rect( X( mark.From ), Top + Tall + 4, Math.Max( X( mark.To ) - X( mark.From ), 3 ), 4 ), 2 );
		}
		foreach ( var moment in character.Document.Moments )
		{
			Paint.SetBrush( Color.White );
			Paint.DrawCircle( new Vector2( X( moment.At ), Top + Tall + 6 ), 7 );
		}
		Paint.SetPen( Color.White, 1 );
		Paint.DrawLine( new Vector2( X( _drawn ), 0 ), new Vector2( X( _drawn ), Height ) );
	}

	private int BorderAt( float x )
	{
		var blocks = Character.Blocks;
		for ( var i = 0; i < blocks.Count - 1; i++ )
		{
			if ( MathF.Abs( X( blocks[i].To ) - x ) < 5 )
				return i;
		}
		return -1;
	}

	protected override void OnMousePress( MouseEvent e )
	{
		if ( Character is null )
			return;
		e.Accepted = true;
		_border = e.LeftMouseButton ? BorderAt( e.LocalPosition.x ) : -1;
		if ( _border < 0 )
			Character.Playhead = Time( e.LocalPosition.x );
		if ( e.RightMouseButton )
			OpenMenu();
	}

	protected override void OnMouseMove( MouseEvent e )
	{
		if ( Character is not { } character )
			return;
		if ( (e.ButtonState & MouseButtons.Left) == 0 )
		{
			Cursor = BorderAt( e.LocalPosition.x ) >= 0 ? CursorShape.SizeH : CursorShape.Arrow;
			ToolTip = MarkAt( Time( e.LocalPosition.x ) ) ?? "Click to go there. Drag a border to move it. Right-click to change it.";
			return;
		}
		if ( _border < 0 )
		{
			character.Playhead = Time( e.LocalPosition.x );
			return;
		}
		character.OwnBlocks();
		var blocks = character.Document.Blocks;
		var low = _border > 0 ? blocks[_border - 1].To : 0f;
		blocks[_border].To = Math.Clamp( Time( e.LocalPosition.x ), low + .05f, Math.Max( blocks[_border + 1].To - .05f, low + .05f ) );
		character.Save();
		Update();
	}

	protected override void OnMouseReleased( MouseEvent e ) => _border = -1;

	private string MarkAt( float seconds )
	{
		var mark = Character.Frames?.Info.Marks.FirstOrDefault( m => seconds >= m.From - .05f && seconds <= m.To + .05f );
		return mark?.Kind switch
		{
			"reach" => $"The {mark.Side} hand does not reach the item here.",
			"jerk" => "The item moves in a jerk here.",
			"wrist" => $"The {mark.Side} wrist bends far here.",
			"unsure" => "Toolgun is not sure what the hands do here.",
			_ => null,
		};
	}

	private void OpenMenu()
	{
		var character = Character;
		var time = character.Playhead;
		var menu = new Menu( this );
		foreach ( var (kind, name, icon) in Kinds )
			menu.AddOption( name, icon, () => _window.SetKind( kind ) );
		menu.AddSeparator();
		menu.AddOption( "Split here", "content_cut", () =>
		{
			character.OwnBlocks();
			if ( character.Document.BlockAt( time ) is not { } block || time - character.Document.StartOf( block ) < .05f || block.To - time < .05f )
				return;
			character.Document.Blocks.Insert( character.Document.Blocks.IndexOf( block ), new HoldBlock { To = time, Kind = block.Kind, Ease = block.Ease } );
			character.Save();
		} );
		menu.AddOption( "Remove", "delete", () =>
		{
			character.OwnBlocks();
			var blocks = character.Document.Blocks;
			if ( blocks.Count < 2 || character.Document.BlockAt( time ) is not { } block )
				return;
			// The one before it takes its time, or the next when it is the first.
			var i = blocks.IndexOf( block );
			if ( i > 0 )
				blocks[i - 1].To = block.To;
			blocks.RemoveAt( i );
			character.Save();
		} );
		if ( _window.MomentAt( time ) is { } moment )
		{
			menu.AddOption( "Remove adjusted moment", "timer_off", () =>
			{
				character.Document.Moments.Remove( moment );
				character.Save();
			} );
		}
		menu.AddSeparator();
		menu.AddOption( "Find the holds again", "auto_fix_high", () =>
		{
			character.Document.Blocks.Clear();
			character.Save();
		} );
		menu.OpenAtCursor();
	}
}
