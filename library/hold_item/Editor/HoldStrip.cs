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

	public static readonly (string Id, string Name, string Icon)[] Rests =
	{
		("fall", "Falls", "arrow_downward"),
		("stay", "Stays", "pause"),
		("back", "Put back", "undo"),
		("hip", "On the hip", "straighten"),
		("shoulders", "On the back", "backpack"),
	};

	private const float Pad = 6f, Top = 4f, Tall = 26f;

	private readonly HoldWindow _window;
	private int _border = -1, _action = -1, _part = -1;
	private float _drawn = -1f;

	public HoldStrip( HoldWindow window ) : base( window )
	{
		_window = window;
		FixedHeight = 68;
		MouseTracking = true;
		FocusMode = FocusMode.Click;
		ToolTip = Help;
	}

	private const string Help = "Click to go there. Drag a border to move it. Double-click to split, right-click to change it.";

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
		foreach ( var mark in character.Info?.Marks ?? new() )
		{
			Paint.SetBrush( Theme.Yellow );
			Paint.DrawRect( new Rect( X( mark.From ), Top + Tall + 4, Math.Max( X( mark.To ) - X( mark.From ), 7 ), 5 ), 2 );
		}
		foreach ( var moment in character.Settings.Moments )
		{
			Paint.SetBrush( Color.White );
			Paint.DrawCircle( new Vector2( X( moment.At ), Top + Tall + 6 ), 7 );
		}
		// What hands and parts do for a moment.
		for ( var i = 0; i < character.Settings.Actions.Count; i++ )
		{
			var action = character.Settings.Actions[i];
			var x = X( action.At );
			Paint.SetBrush( action == _window.Action ? Color.White : ColorOf( action.Side ) );
			Paint.DrawPolygon( new Vector2( x - 5, MovesAt + 9 ), new Vector2( x + 5, MovesAt + 9 ), new Vector2( x, MovesAt ) );
		}
		for ( var i = 0; i < character.Settings.Parts.Count; i++ )
		{
			var move = character.Settings.Parts[i];
			Paint.SetBrush( move == _window.PartMove ? Color.White : Theme.TextLight );
			Paint.DrawRect( new Rect( X( move.At ) - 4, PartsAt + 1, 8, 8 ), 1 );
		}
		Paint.SetPen( Color.White, 1 );
		Paint.DrawLine( new Vector2( X( _drawn ), 0 ), new Vector2( X( _drawn ), Height ) );
	}

	/// <summary>Whether a hand move or a part was clicked last, which Delete removes then.</summary>
	private bool _onMove;

	/// <summary>Hands and parts have a row each, so that marks of one time do not hide each other.</summary>
	private const float MovesAt = Top + Tall + 13, PartsAt = MovesAt + 11;

	private int NearestOf( int count, Func<int, float> at, Vector2 point, float from )
	{
		if ( point.y < from || point.y > from + 13 )
			return -1;
		for ( var i = count - 1; i >= 0; i-- )
		{
			if ( MathF.Abs( X( at( i ) ) - point.x ) < 6 )
				return i;
		}
		return -1;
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
		var settings = Character.Settings;
		_action = NearestOf( settings.Actions.Count, i => settings.Actions[i].At, e.LocalPosition, MovesAt - 2 );
		_part = _action >= 0 ? -1 : NearestOf( settings.Parts.Count, i => settings.Parts[i].At, e.LocalPosition, PartsAt - 2 );
		if ( _action >= 0 )
			_window.ChooseAction( _action );
		else if ( _part >= 0 )
			_window.ChoosePart( _part );
		_onMove = _action >= 0 || _part >= 0;
		if ( _onMove )
		{
			if ( e.RightMouseButton )
			{
				_action = _part = -1;
				_window.OpenMoveMenu();
			}
			return;
		}
		_border = e.LeftMouseButton ? BorderAt( e.LocalPosition.x ) : -1;
		if ( e.IsDoubleClick && e.LeftMouseButton )
		{
			_border = -1;
			_window.Split( Time( e.LocalPosition.x ) );
			return;
		}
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
			ToolTip = MarkAt( Time( e.LocalPosition.x ) ) ?? Help;
			return;
		}
		if ( _action >= 0 || _part >= 0 )
		{
			_window.DragTo( Time( e.LocalPosition.x ) );
			return;
		}
		if ( _border < 0 )
		{
			character.Playhead = Time( e.LocalPosition.x );
			return;
		}
		character.OwnBlocks();
		var blocks = character.Settings.Blocks;
		var low = _border > 0 ? blocks[_border - 1].To : 0f;
		blocks[_border].To = Math.Clamp( Time( e.LocalPosition.x ), low + .05f, Math.Max( blocks[_border + 1].To - .05f, low + .05f ) );
		// The view shows the moment it is moved to.
		character.Playhead = blocks[_border].To;
		ToolTip = $"{blocks[_border].To:0.00} s";
		character.Save();
		Update();
	}

	protected override void OnMouseReleased( MouseEvent e ) => _border = _action = _part = -1;

	protected override void OnKeyPress( KeyEvent e )
	{
		if ( e.Key is KeyCode.Delete or KeyCode.Backspace )
		{
			_window.RemoveChosen( _onMove );
			e.Accepted = true;
			return;
		}
		base.OnKeyPress( e );
	}

	private string MarkAt( float seconds )
	{
		var mark = Character.Info?.Marks.FirstOrDefault( m => seconds >= m.From - .05f && seconds <= m.To + .05f );
		return mark?.Kind switch
		{
			"reach" => $"The {mark.Side} hand does not reach the item here.",
			"jerk" => "The item moves in a jerk here.",
			"wrist" => $"The {mark.Side} wrist bends far here.",
			"away" => $"The {mark.Side} hand leaves here while only it holds the item.",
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
		if ( _window.Character.Settings.BlockAt( time ) is { Kind: "free" } || character.Blocks.FirstOrDefault( b => time < b.To )?.Kind == "free" )
		{
			foreach ( var (rest, name, icon) in Rests )
				menu.AddOption( name, icon, () => _window.SetRest( rest ) );
			menu.AddSeparator();
		}
		menu.AddOption( "Split here", "content_cut", () => _window.Split( time ) );
		menu.AddOption( "Remove this hold", "delete", _window.RemoveBlock );
		_window.AddReload( menu );
		if ( _window.MomentAt( time ) is { } moment )
		{
			menu.AddOption( "Remove adjusted moment", "timer_off", () =>
			{
				character.Settings.Moments.Remove( moment );
				character.Save();
			} );
		}
		menu.AddSeparator();
		menu.AddOption( "Find the holds again", "auto_fix_high", _window.FindAgain );
		menu.OpenAtCursor();
	}
}
