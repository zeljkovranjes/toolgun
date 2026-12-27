using System;
using System.Linq;
using Editor;
using Sandbox;
using Sandbox.MovieMaker;
using Button = Editor.Button;
using Label = Editor.Label;

namespace HoldItem;

/// <summary>Look at: a character's head and eyes follow the camera, someone or something.</summary>
public sealed class LookWindow : Widget
{
	private static LookWindow _open;

	private readonly Label _next, _who, _what;
	private readonly Widget _all;
	private HoldMovie _movie;
	private HoldGaze _gaze;

	[Menu( "Editor", "Toolgun/Look at", "visibility" )]
	public static void Open()
	{
		if ( _open.IsValid() && _open._movie is { } working && Pending( working ) )
		{
			_open.Raise();
			return;
		}
		if ( !_open.IsValid() )
		{
			_open = new LookWindow();
			_open.Show();
		}
		_open.Raise();
		_open.Begin();
	}

	private static bool Pending( HoldMovie movie )
	{
		try
		{
			return movie.Pending;
		}
		catch ( MovieMakerChanged )
		{
			return false;
		}
	}

	private LookWindow() : base( null )
	{
		WindowFlags = WindowFlags.Window;
		WindowTitle = "Look at";
		SetWindowIcon( "visibility" );
		DeleteOnClose = true;
		AcceptDrops = true;
		Size = new Vector2( 400, 330 );
		MinimumSize = new Vector2( 360, 300 );
		Layout = Layout.Column();
		Layout.Margin = 12;
		Layout.Spacing = 8;
		_next = Layout.Add( new Label.Subtitle( "" ) { WordWrap = true } );
		_all = Layout.Add( new Widget( this ) );
		_all.Layout = Layout.Column();
		_all.Layout.Spacing = 6;
		_who = _all.Layout.Add( new Label( "" ) );
		_what = _all.Layout.Add( new Label( "" ) );
		var row = _all.Layout.AddRow();
		row.Spacing = 6;
		row.Add( new Button( "The camera", "videocam" ) { ToolTip = "The character looks into the camera.", Clicked = () => LookAt( null ) }, 1 );
		row.Add( new Button( "Use selected", "ads_click" ) { ToolTip = "Click a character or an object in the scene, then here. You can also drag it into this window.", Clicked = () => LookAt( SceneEditorSession.Active?.Selection.OfType<GameObject>().LastOrDefault(), true ) }, 1 );
		Slider( "Head", "How far the head turns to it.", 1f, .8f, ( g, v ) => g.Head = v );
		Slider( "Eyes", "How far the eyes turn to it.", 1f, 1f, ( g, v ) => g.Eyes = v );
		Slider( "Blend time", "Seconds it takes to look there, and away again at the end.", 2f, .5f, ( g, v ) => g.Ease = v );
		Slider( "Follow", "Seconds the head takes to follow what moves. The eyes are there at once.", .5f, .12f, ( g, v ) => g.Follow = v );
		Layout.AddStretchCell();
	}

	private void Slider( string name, string tip, float high, float value, Action<HoldGaze, float> write )
	{
		var line = _all.Layout.Add( new Widget( this ) { ToolTip = tip } );
		line.Layout = Layout.Row();
		line.Layout.Spacing = 8;
		line.Layout.Add( new Label( name, line ) { FixedWidth = 84 } );
		var slider = line.Layout.Add( new FloatSlider( line ) { Minimum = 0, Maximum = high, Value = value }, 1 );
		var text = line.Layout.Add( new Label( $"{value:0.00}", line ) { FixedWidth = 44 } );
		slider.OnValueEdited = () =>
		{
			text.Text = $"{slider.Value:0.00}";
			if ( _gaze is null )
				return;
			write( _gaze, slider.Value );
			Refresh();
		};
		_set += g => write( g, slider.Value );
	}

	/// <summary>Gives another character what the sliders say.</summary>
	private Action<HoldGaze> _set;

	private void Begin()
	{
		(_movie, _gaze) = (null, null);
		Try( () =>
		{
			var movie = HoldMovie.Begin( out var selected, out var missing );
			if ( movie is null )
			{
				Say( missing );
				return;
			}
			var track = movie.CharacterOf( selected ) ?? (movie.Characters is { Count: 1 } only ? only[0] : null);
			if ( track is null || movie.Target( track ) is not SkinnedModelRenderer { Model: { } model } renderer || HoldGaze.HeadOf( model ) is not { Parent: not null } )
			{
				Say( "Click the track of a character with a head in Movie Maker first." );
				return;
			}
			_movie = movie;
			_gaze = new HoldGaze( movie, renderer, ((IReferenceTrack)track.Parent).Id, track.Id );
			_set( _gaze );
			_who.Text = $"{renderer.GameObject.Name}, {movie.Range.Start.TotalSeconds:0.0} to {movie.Range.End.TotalSeconds:0.0} s";
			_what.Text = "";
			_character = renderer.GameObject;
			Say( "What should the character look at?", true );
		} );
	}

	private GameObject _character;

	private void LookAt( GameObject target, bool chosen = false )
	{
		if ( _gaze is null )
			return;
		if ( chosen && (target is null || target == _character) )
		{
			Say( "Click someone or something else in the scene, then Use selected.", true );
			return;
		}
		Try( () =>
		{
			_gaze.LookAt( target );
			_what.Text = $"Looks at {target?.Name ?? "the camera"}";
			Refresh();
		} );
	}

	private void Refresh() => Try( () =>
	{
		if ( _what.Text == "" )
			return;
		_gaze.Show();
		Say( _gaze.Behind ? "It is behind the character at some time, and a neck does not go that far. Press Apply in Movie Maker, or choose another time." : "Looks good? Press Apply in Movie Maker.", true );
	} );

	private void Try( Action work )
	{
		try
		{
			work();
		}
		catch ( MovieMakerChanged e )
		{
			Say( e.Message.Replace( "Hold item does", "Look at does" ) );
			Log.Info( $"{e.Message} ({e.InnerException?.Message})" );
		}
	}

	private void Say( string text, bool ready = false )
	{
		_next.Text = text;
		_all.Enabled = ready;
	}

	/// <summary>Once its change is applied or cancelled there is nothing more to set.</summary>
	[EditorEvent.Frame]
	private void Tick()
	{
		if ( _gaze is not null && _what.Text != "" && !Pending( _movie ) )
			Close();
	}

	public override void OnDragHover( DragEvent ev )
	{
		if ( ev.Data.OfType<GameObject>().Any() )
			ev.Action = DropAction.Link;
	}

	public override void OnDragDrop( DragEvent ev )
	{
		if ( ev.Data.OfType<GameObject>().FirstOrDefault() is { } target )
			LookAt( target, true );
	}
}
