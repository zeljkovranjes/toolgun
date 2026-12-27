using System;
using System.Linq;
using Editor;
using Sandbox;
using Label = Editor.Label;

namespace HoldItem;

/// <summary>Look at: a character's head and eyes follow the camera, someone or something.</summary>
public sealed class LookWindow : MovieWindow
{
	private static LookWindow _open;

	private readonly Label _what;
	private readonly FloatSlider _head, _eyes, _blend, _follow;
	private HoldGaze _gaze;

	[Menu( "Editor", "Toolgun/Look at", "visibility" )]
	public static void Open() => Open( ref _open );

	public LookWindow() : base( "Look at", "visibility", new Vector2( 400, 330 ) )
	{
		AcceptDrops = true;
		_what = Body.Layout.Add( new Label( "" ) );
		var row = Body.Layout.AddRow();
		row.Spacing = 6;
		row.Add( new Button( "The camera", "videocam" ) { ToolTip = "The character looks into the camera.", Clicked = () => LookAt( null ) }, 1 );
		row.Add( new Button( "Use selected", "ads_click" ) { ToolTip = "Click a character or an object in the scene, then here. You can also drag it into this window.", Clicked = () => LookAt( SceneEditorSession.Active?.Selection.OfType<GameObject>().LastOrDefault(), true ) }, 1 );
		_head = Slider( "Head", "How far the head turns to it.", 1f, .8f, _ => Refresh() );
		_eyes = Slider( "Eyes", "How far the eyes turn to it.", 1f, 1f, _ => Refresh() );
		_blend = Slider( "Blend time", "Seconds it takes to look there, and away again at the end.", 2f, .5f, _ => Refresh() );
		_follow = Slider( "Follow", "How softly the head follows what moves, in seconds. The eyes stay on it.", .5f, .12f, _ => Refresh() );
		Layout.AddStretchCell();
	}

	protected override void Started()
	{
		_gaze = null;
		_what.Text = "";
		if ( HoldGaze.HeadOf( Character.Model ) is not { Parent: not null } )
		{
			Say( "This character has no head that can turn. Click the track of another one." );
			return;
		}
		_gaze = new HoldGaze( Movie, Character, Tracks.Object, Tracks.Component );
		Say( "What should the character look at?", true );
	}

	private void LookAt( GameObject target, bool chosen = false )
	{
		if ( _gaze is null || !Ours() )
			return;
		if ( chosen && (!target.IsValid() || HoldGaze.BodyOf( target ) == Character) )
		{
			Say( "Click someone or something else in the scene, then Use selected.", true );
			return;
		}
		Try( () =>
		{
			_gaze.LookAt( target );
			_what.Text = $"Looks at {target?.Name ?? "the camera"}";
			Shown = true;
			Refresh();
		} );
	}

	private void Refresh() => Try( () =>
	{
		if ( !Shown )
			return;
		(_gaze.Head, _gaze.Eyes, _gaze.Ease, _gaze.Follow) = (_head.Value, _eyes.Value, _blend.Value, _follow.Value);
		_gaze.Show();
		Say( _gaze.Behind ? "It is behind the character at some time, and a neck does not go that far. Press Apply in Movie Maker, or choose another time." : "Looks good? Press Apply in Movie Maker.", true );
	} );

	public override void OnDragHover( DragEvent ev )
	{
		if ( ev.Data.OfType<GameObject>().Any() )
			ev.Action = Editor.DropAction.Link;
	}

	public override void OnDragDrop( DragEvent ev )
	{
		if ( ev.Data.OfType<GameObject>().FirstOrDefault() is { } target )
			LookAt( target, true );
	}
}
