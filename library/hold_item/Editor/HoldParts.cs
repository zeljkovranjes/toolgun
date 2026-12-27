using System;
using Editor;
using Sandbox;

namespace HoldItem;

/// <summary>The heading of a part of the window. A click folds what is under it.</summary>
public sealed class HoldHeading : Widget
{
	private readonly string _name;
	private readonly Widget _body;

	public HoldHeading( Widget parent, string name, Widget body ) : base( parent )
	{
		(_name, _body) = (name, body);
		FixedHeight = 24;
		Cursor = CursorShape.Finger;
	}

	protected override void OnMousePress( MouseEvent e )
	{
		_body.Visible = !_body.Visible;
		e.Accepted = true;
		Update();
	}

	protected override void OnPaint()
	{
		Paint.ClearPen();
		Paint.SetBrush( Theme.ControlBackground.Lighten( IsUnderMouse ? .3f : 0f ) );
		Paint.DrawRect( LocalRect, 3 );
		Paint.SetPen( Theme.Text );
		Paint.DrawIcon( new Rect( 4, 0, 18, Height ), _body.Visible ? "expand_more" : "chevron_right", 16 );
		Paint.SetDefaultFont( 9, 600 );
		Paint.DrawText( LocalRect.Shrink( 26, 0, 4, 0 ), _name, TextFlag.LeftCenter );
	}
}

/// <summary>One of the two items: a click works on it, an object dropped on it becomes it.</summary>
public sealed class HoldSlot : Widget
{
	private readonly HoldWindow _window;
	private readonly int _which;

	public HoldSlot( HoldWindow window, int which ) : base( window )
	{
		(_window, _which) = (window, which);
		FixedHeight = 30;
		AcceptDrops = true;
		Cursor = CursorShape.Finger;
		ToolTip = which == 0 ? "The item. Drag an object of the scene here to change it." : "An item for the other hand. Drag an object of the scene here, or select it and press Use selected.";
	}

	protected override void OnMousePress( MouseEvent e )
	{
		_window.Character?.Choose( _which );
		e.Accepted = true;
	}

	public override void OnDragHover( DragEvent ev ) => _window.OnDragHover( ev );

	public override void OnDragDrop( DragEvent ev )
	{
		_window.Character?.Choose( _which );
		_window.OnDragDrop( ev );
	}

	protected override void OnPaint()
	{
		var character = _window.Character;
		var item = character?.Items[_which];
		var chosen = character is not null && character.Which == _which;
		Paint.Antialiasing = true;
		Paint.SetPen( chosen ? Theme.Primary : Theme.Border, chosen ? 2 : 1 );
		Paint.SetBrush( chosen ? Theme.Primary.WithAlpha( .25f ) : Theme.ControlBackground.Lighten( IsUnderMouse ? .3f : 0f ) );
		Paint.DrawRect( LocalRect.Shrink( 1 ), 3 );
		var text = item.IsValid() ? item.Name : _which == 0 ? "No item yet" : chosen ? "Select it, then Use selected" : "+ Second item";
		Paint.SetPen( item.IsValid() ? Theme.Text : Theme.TextLight );
		Paint.SetDefaultFont( 9 );
		Paint.DrawText( LocalRect.Shrink( 8, 0 ), Paint.GetElidedText( text, Width - 16, ElideMode.Right ), TextFlag.Center );
	}
}

/// <summary>A row of the list of moves.</summary>
public sealed class HoldRow : Widget
{
	private readonly string _text, _icon;
	private readonly bool _chosen;
	private readonly Action _click;

	public HoldRow( Widget parent, string text, string icon, bool chosen, Action click ) : base( parent )
	{
		(_text, _icon, _chosen, _click) = (text, icon, chosen, click);
		FixedHeight = 22;
		Cursor = CursorShape.Finger;
	}

	protected override void OnMousePress( MouseEvent e )
	{
		e.Accepted = true;
		_click();
	}

	protected override void OnPaint()
	{
		Paint.ClearPen();
		Paint.SetBrush( _chosen ? Theme.Primary.WithAlpha( .35f ) : IsUnderMouse ? Theme.ControlBackground.Lighten( .3f ) : Color.Transparent );
		Paint.DrawRect( LocalRect, 3 );
		Paint.SetPen( Theme.Text );
		Paint.DrawIcon( new Rect( 4, 0, 18, Height ), _icon, 13 );
		Paint.SetDefaultFont( 8 );
		Paint.DrawText( LocalRect.Shrink( 28, 0, 4, 0 ), _text, TextFlag.LeftCenter | TextFlag.SingleLine );
	}
}
