using System;
using Editor;
using Sandbox;
using Sandbox.MovieMaker;
using Label = Editor.Label;

namespace HoldItem;

/// <summary>
/// A small window that changes how a character of the open movie moves in the selected time, as
/// Movie Maker's pending change. It closes once that is applied or cancelled.
/// </summary>
public abstract class MovieWindow : Widget
{
	protected HoldMovie Movie { get; private set; }
	protected SkinnedModelRenderer Character { get; private set; }

	/// <summary>The tracks of the character's object and of its model.</summary>
	protected (Guid Object, Guid Component) Tracks { get; private set; }

	/// <summary>Everything under the next step; greyed out while there is no character.</summary>
	protected Widget Body { get; }

	/// <summary>Whether something was shown in the movie.</summary>
	protected bool Shown { get; set; }

	private readonly Label _next, _who;

	protected MovieWindow( string title, string icon, Vector2 size ) : base( null )
	{
		WindowFlags = WindowFlags.Window;
		WindowTitle = title;
		SetWindowIcon( icon );
		DeleteOnClose = true;
		Size = size;
		MinimumSize = size * .9f;
		Layout = Layout.Column();
		Layout.Margin = 12;
		Layout.Spacing = 8;
		_next = Layout.Add( new Label.Subtitle( "" ) { WordWrap = true } );
		Body = Layout.Add( new Widget( this ) );
		Body.Layout = Layout.Column();
		Body.Layout.Spacing = 6;
		_who = Body.Layout.Add( new Label( "" ) );
	}

	/// <summary>Brings a window back while its change is pending; otherwise it starts with what is selected now.</summary>
	protected static void Open<T>( ref T open ) where T : MovieWindow, new()
	{
		if ( !open.IsValid() )
		{
			open = new T();
			open.Show();
		}
		open.Raise();
		if ( !open.Shown || !open.Pending )
			open.Begin();
	}

	private bool Pending
	{
		get
		{
			try
			{
				return Movie?.Pending == true;
			}
			catch ( MovieMakerChanged )
			{
				return false;
			}
		}
	}

	private void Begin()
	{
		(Movie, Character, Shown) = (null, null, false);
		Try( () =>
		{
			var movie = HoldMovie.Begin( out var selected, out var missing );
			if ( movie is null )
			{
				Say( missing );
				return;
			}
			var track = movie.CharacterOf( selected ) ?? (movie.Characters is { Count: 1 } only ? only[0] : null);
			if ( track is not { Parent: IReferenceTrack parent } || movie.Target( track ) is not SkinnedModelRenderer { Model: not null } renderer )
			{
				Say( "Click the track of a character in Movie Maker first." );
				return;
			}
			if ( movie.Moving( track.Id ) is not { } moves )
			{
				Say( "Nothing moves this character in this time. If an AnimGraph does, use \"AnimGraph Parameters to Bones\" and Apply first." );
				return;
			}
			movie.Narrow( moves );
			(Movie, Character, Tracks) = (movie, renderer, (parent.Id, track.Id));
			_who.Text = $"{renderer.GameObject.Name}, {movie.Range.Start.TotalSeconds:0.0} to {movie.Range.End.TotalSeconds:0.0} s";
			Started();
		} );
	}

	/// <summary>Whether the character is still there, and Movie Maker has no other change to be applied.</summary>
	protected bool Ours()
	{
		var ours = false;
		Try( () => ours = Character.IsValid() && Movie?.Alive == true );
		if ( !ours && Movie is not null )
		{
			Movie = null;
			Say( "The movie was changed meanwhile. Apply or cancel what is pending there, then open this again." );
		}
		return ours;
	}

	/// <summary>There is a character.</summary>
	protected abstract void Started();

	protected void Say( string text, bool ready = false )
	{
		_next.Text = text;
		Body.Enabled = ready;
	}

	protected void Try( Action work )
	{
		try
		{
			work();
		}
		catch ( MovieMakerChanged e )
		{
			Say( e.Message );
			Log.Info( $"{e.Message} ({e.InnerException?.Message})" );
		}
	}

	protected FloatSlider Slider( string name, string tip, float high, float value, Action<float> write )
	{
		var line = Body.Layout.Add( new Widget( this ) { ToolTip = tip } );
		line.Layout = Layout.Row();
		line.Layout.Spacing = 8;
		line.Layout.Add( new Label( name, line ) { FixedWidth = 84 } );
		var slider = line.Layout.Add( new FloatSlider( line ) { Minimum = 0, Maximum = high, Value = value }, 1 );
		var text = line.Layout.Add( new Label( $"{value:0.00}", line ) { FixedWidth = 44 } );
		slider.OnValueEdited = () =>
		{
			text.Text = $"{slider.Value:0.00}";
			if ( Ours() )
				write( slider.Value );
		};
		return slider;
	}

	[EditorEvent.Frame]
	private void Tick()
	{
		if ( Shown && !Pending )
			Close();
	}
}
