using System;
using System.Collections;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using Editor;
using Sandbox;
using Sandbox.MovieMaker;
using Sandbox.MovieMaker.Compiled;

namespace HoldItem;

/// <summary>Movie Maker is not as this was made for.</summary>
public sealed class MovieMakerChanged : Exception
{
	public MovieMakerChanged( Exception inner ) : base( "This does not work with your version of Movie Maker yet. Update Toolgun, then Hold item in this project.", inner ) { }
}

/// <summary>
/// Everything that touches Movie Maker's window. It is looked up while running and never compiled
/// against: a library that does not compile stops the whole project from loading, so a change in
/// Movie Maker may only ever cost the link to it.
/// </summary>
public sealed class HoldMovie
{
	private const string Space = "Editor.MovieMaker.";

	private readonly dynamic _session;
	private readonly dynamic _mode;
	private object _selection;
	private dynamic _change;
	private readonly HashSet<Guid> _made = new();

	/// <summary>The time that is worked on.</summary>
	public MovieTimeRange Range { get; private set; }

	/// <summary>The part of it that is not faded.</summary>
	public MovieTimeRange Full { get; private set; }

	/// <summary>Nobody waits for it any more: what is still being fitted is not shown.</summary>
	public bool Closed { get; set; }
	public int Rate { get; }

	private static T Try<T>( Func<T> call )
	{
		try
		{
			return call();
		}
		catch ( Exception e ) when ( e is not MovieMakerChanged )
		{
			throw new MovieMakerChanged( e );
		}
	}

	private static void Try( Action call ) => Try( () => { call(); return true; } );

	private static Type Find( string name ) =>
		AppDomain.CurrentDomain.GetAssemblies().Select( a => a.GetType( Space + name ) ).LastOrDefault( t => t is not null ) ?? throw new MissingMemberException( Space + name );

	private static dynamic Open() =>
		((IEnumerable)Find( "MovieEditor" ).GetProperty( "ActiveSessions" ).GetValue( null )).Cast<object>().FirstOrDefault();

	/// <summary>
	/// The movie that is open with the selected time, or all of it. Null with a reason when there
	/// is nothing to work on yet.
	/// </summary>
	public static HoldMovie Begin( out ITrack selected, out string missing, bool switchMode = false, MovieTimeRange? usual = null, float? seconds = null )
	{
		ITrack track = null;
		string why = null;
		var movie = Try( () =>
		{
			if ( Open() is not { } session )
			{
				why = "Open your movie in Movie Maker first.";
				return null;
			}
			if ( switchMode && session.EditMode?.GetType().Name != "MotionEditMode" )
				((object)session).GetType().GetMethod( "SetEditMode", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic, new[] { typeof( Type ) } ).Invoke( (object)session, new object[] { Find( "MotionEditMode" ) } );
			dynamic mode = session.EditMode;
			if ( mode?.GetType().Name != "MotionEditMode" )
			{
				why = "Switch Movie Maker to the Motion Editor, then select the character's track and a time.";
				return null;
			}
			track = session.TrackList.LastSelected?.Track as ITrack;
			if ( mode.HasChanges )
			{
				why = "Apply or cancel the change that is pending in Movie Maker first.";
				return null;
			}
			return new HoldMovie( session, mode, usual, seconds );
		} );
		(selected, missing) = (track, why);
		return movie;
	}

	/// <summary>
	/// The characters of the movie that is open, each with its object's track. Says what is
	/// missing when there is none.
	/// </summary>
	public static string List( Action<SkinnedModelRenderer, Guid> each ) => Try( () =>
	{
		if ( Open() is not { } session )
			return "Open your movie in Movie Maker.";
		foreach ( var track in ((IEnumerable)session.Project.Tracks).OfType<IReferenceTrack<SkinnedModelRenderer>>().ToArray() )
		{
			if ( track.Parent is IReferenceTrack parent )
				each( ((TrackBinder)session.Binder).Get( track ).Value, parent.Id );
		}
		return null;
	} );

	/// <summary>The player whose movie Movie Maker shows, or null.</summary>
	public static MoviePlayer Player => Try( () => (MoviePlayer)Open()?.Player );

	/// <summary>Gives a character its tracks in the movie that is open; false when none is.</summary>
	public static bool Add( SkinnedModelRenderer renderer ) => Try( () =>
	{
		if ( Open() is not { } session )
			return false;
		// As one dragged in: a step to undo, and a change to save.
		using ( (IDisposable)session.History.Push( "Create New Track(s)" ) )
		{
			session.GetOrCreateTrack( renderer );
			session.TrackList.Update();
			Call( (object)session, "ClipModified" );
		}
		return true;
	} );

	/// <summary>Whether a change waits in Movie Maker to be applied or cancelled.</summary>
	public static bool Unapplied => Try( () =>
	{
		object mode = Open()?.EditMode;
		return mode?.GetType().Name == "MotionEditMode" && (bool)((dynamic)mode).HasChanges;
	} );

	/// <summary>Shows another movie of the scene. The one before stays as it is.</summary>
	public static void Show( MoviePlayer player ) => Try( () => { Open().Editor.Switch( player ); } );

	private HoldMovie( dynamic session, dynamic mode, MovieTimeRange? usual, float? seconds )
	{
		(_session, _mode) = ((object)session, (object)mode);
		Rate = Math.Clamp( (int)session.Project.SampleRate, 1, 120 );
		// Something that has a length of its own begins at the playhead.
		object selection = seconds is null ? mode.TimeSelection : null;
		if ( selection is null )
		{
			// Without a selected time it is the one it was before, or the whole movie.
			MovieTimeRange all = (MovieTime.Zero, (MovieTime)session.Project.Duration);
			if ( usual is { } before && before.End <= all.End )
				all = before;
			if ( seconds is { } length )
				all = ((MovieTime)session.PlayheadTime, (MovieTime)session.PlayheadTime + MovieTime.FromSeconds( length ));
			selection = Selection( (object)mode, all );
		}
		Take( selection );
	}

	/// <summary>Whether the result is still Movie Maker's pending change, or can become it.</summary>
	public bool Alive => Try( () => ReferenceEquals( (object)Open(), (object)_session ) && ReferenceEquals( (object)_session.EditMode, (object)_mode )
		&& (_change is null ? !(bool)_mode.HasChanges : ReferenceEquals( (object)_mode.Modification, (object)_change )) );

	/// <summary>Its change waits to be applied or cancelled in Movie Maker.</summary>
	public bool Pending => _change is not null && Alive;

	public Scene Scene => Try( () => (Scene)_session.Player.Scene );

	/// <summary>How long the movie is.</summary>
	public MovieTime Length => Try( () => (MovieTime)_session.Project.Duration );

	public MovieTime Playhead
	{
		get => Try( () => (MovieTime)_session.PlayheadTime );
		set => Try( () => { _session.PlayheadTime = value; } );
	}

	public bool Playing
	{
		get => Try( () => (bool)_session.IsPlaying );
		set => Try( () => { _session.IsPlaying = value; } );
	}

	public void ApplyFrame( MovieTime time ) => Try( () => { _session.ApplyFrame( time ); } );

	/// <summary>The tracks of the characters in the movie.</summary>
	public IReadOnlyList<IReferenceTrack<SkinnedModelRenderer>> Characters =>
		Try( () => ((IEnumerable)_session.Project.Tracks).OfType<IReferenceTrack<SkinnedModelRenderer>>().ToArray() );

	/// <summary>What a track stands for in the scene.</summary>
	public object Target( ITrack track ) => Try( () => ((TrackBinder)_session.Binder).Get( track ).Value );

	/// <summary>The character of a track or of the ones around it.</summary>
	public IReferenceTrack<SkinnedModelRenderer> CharacterOf( ITrack track )
	{
		var all = Characters;
		for ( var above = track; above is not null; above = above.Parent )
		{
			if ( all.FirstOrDefault( c => c == above || c.Parent == above ) is { } found )
				return found;
		}
		return null;
	}

	/// <summary>An object's track with all it lies in, by the same ids; made when there is none.</summary>
	public CompiledReferenceTrack<GameObject> TrackOf( GameObject item ) => Try( () =>
	{
		var before = ((IEnumerable)_session.Project.Tracks).OfType<IReferenceTrack>().Select( t => t.Id ).ToHashSet();
		var track = (IReferenceTrack)_session.GetOrCreateTrack( item );
		foreach ( var made in ((IEnumerable)_session.Project.Tracks).OfType<IReferenceTrack>().Where( t => !before.Contains( t.Id ) ) )
			_made.Add( made.Id );
		return Reference( track );
	} );

	/// <summary>The same for what draws an item, whose bones are its parts.</summary>
	public CompiledReferenceTrack<SkinnedModelRenderer> TrackOf( SkinnedModelRenderer item )
	{
		var parent = TrackOf( item.GameObject );
		return Try( () =>
		{
			var before = ((IEnumerable)_session.Project.Tracks).OfType<IReferenceTrack>().Select( t => t.Id ).ToHashSet();
			var track = (IReferenceTrack)_session.GetOrCreateTrack( item );
			if ( !before.Contains( track.Id ) )
				_made.Add( track.Id );
			return parent.Component<SkinnedModelRenderer>( track.Id );
		} );
	}

	private static CompiledReferenceTrack<GameObject> Reference( IReferenceTrack track ) =>
		track.Parent is IReferenceTrack parent ? Reference( parent ).GameObject( track.Name, track.Id ) : MovieClip.RootGameObject( track.Name, track.Id );

	/// <summary>
	/// The part of its time in which the movie moves a character's bones without a pause: around the
	/// playhead, else the longest. Null when it moves none: then an AnimGraph does, or nothing.
	/// </summary>
	public MovieTimeRange? Moving( Guid component ) => Try( () =>
	{
		var ranges = new List<MovieTimeRange>();
		foreach ( var found in ((IEnumerable)_session.Project.Tracks).Cast<object>().Where( t => t is IPropertyTrack<Transform> { Parent: { Name: "Bones", Parent: IReferenceTrack of } } && of.Id == component ) )
		{
			dynamic track = found;
			foreach ( dynamic block in track.Blocks )
			{
				MovieTimeRange range = block.TimeRange;
				var (start, end) = (MovieTime.Max( range.Start, Range.Start ), MovieTime.Min( range.End, Range.End ));
				if ( end > start )
					ranges.Add( (start, end) );
			}
		}
		var joined = new List<MovieTimeRange>();
		foreach ( var range in ranges.OrderBy( r => r.Start ) )
		{
			if ( joined.Count > 0 && range.Start <= joined[^1].End )
				joined[^1] = (joined[^1].Start, MovieTime.Max( joined[^1].End, range.End ));
			else
				joined.Add( range );
		}
		if ( joined.Count == 0 )
			return (MovieTimeRange?)null;
		MovieTime at = _session.PlayheadTime;
		return joined.OrderByDescending( r => at >= r.Start && at <= r.End ).ThenByDescending( r => (r.End - r.Start).TotalSeconds ).First();
	} );

	/// <summary>Works on a part of its time only.</summary>
	public void Narrow( MovieTimeRange range )
	{
		if ( range != Range )
			// What is left of the fades at its ends stays.
			Try( () =>
			{
				Take( _selection.GetType().GetMethod( "Clamp", new[] { typeof( MovieTimeRange ) } )?.Invoke( _selection, new object[] { range } ) ?? Selection( (object)_mode, range ) );
			} );
	}

	private static object Selection( object mode, MovieTimeRange range )
	{
		var type = Nullable.GetUnderlyingType( mode.GetType().GetProperty( "TimeSelection" ).PropertyType );
		var make = type.GetConstructors().First( c => c.GetParameters() is { Length: 2 } p && p[0].ParameterType == typeof( MovieTimeRange ) );
		return make.Invoke( new[] { range, Activator.CreateInstance( make.GetParameters()[1].ParameterType ) } );
	}

	private void Take( object selection )
	{
		_selection = selection;
		Range = ((dynamic)selection).TotalTimeRange;
		Full = ((dynamic)selection).PeakTimeRange;
	}

	/// <summary>Shows tracks as Movie Maker's pending change, which Apply puts into the movie.</summary>
	public void Show( IReadOnlyList<ICompiledPropertyTrack> tracks )
	{
		try
		{
			Try( () =>
			{
				_change ??= _mode.SetModification( Find( "BlendModification" ), (dynamic)_selection );
				_change.SetFromTracks( tracks, Range, MovieTime.Zero, false );
				_mode.SelectionChanged();
			} );
		}
		catch ( MovieMakerChanged )
		{
			// Half a change is not left pending, where that can still be undone.
			try
			{
				Restart();
			}
			catch ( MovieMakerChanged )
			{
			}
			throw;
		}
	}

	/// <summary>Puts what is shown into the movie, as Movie Maker's own Apply does.</summary>
	public void Apply() => Try( () => Call( (object)_mode, "CommitChanges" ) );

	/// <summary>Takes back what was shown, to show something else.</summary>
	public void Restart()
	{
		Try( () => Call( (object)_mode, "CancelChanges" ) );
		_change = null;
		End();
	}

	/// <summary>Calls what Movie Maker keeps to itself.</summary>
	private static void Call( object on, string method )
	{
		var found = on.GetType().GetMethod( method, BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic, Type.EmptyTypes );
		(found ?? throw new MissingMemberException( method )).Invoke( on, null );
	}

	/// <summary>Removes the tracks made for it that nothing was put into, once it is cancelled.</summary>
	public void End() => Try( () =>
	{
		var removed = false;
		foreach ( dynamic track in ((IEnumerable)_session.Project.Tracks).Cast<object>().Where( t => t is IReferenceTrack r && _made.Contains( r.Id ) ).Reverse().ToArray() )
		{
			if ( !track.IsEmpty )
				continue;
			track.Remove();
			removed = true;
		}
		_made.Clear();
		if ( removed )
		{
			_session.TrackList.Update();
			Call( (object)_session, "ClipModified" );
		}
	} );

	/// <summary>Keeps the buttons in Movie Maker's bar. Without the bar there is still the menu.</summary>
	public static void KeepButton( ref Widget button, Action clicked, Action look, Action clean )
	{
		var made = button;
		Try( () =>
		{
			if ( made.IsValid() || Open()?.Editor?.TimelinePanel?.ToolBar is not { } bar )
				return;
			Widget group = bar.AddGroup( true );
			made = group.Layout.Add( new IconButton( "back_hand" ) { ToolTip = "<h3>Hold item</h3>The character of the selected track holds an item in the selected time.", IconSize = 16, OnClick = clicked } );
			group.Layout.Add( new IconButton( "visibility" ) { ToolTip = "<h3>Look at</h3>The head and eyes of the selected track's character follow the camera, someone or something.", IconSize = 16, OnClick = look } );
			group.Layout.Add( new IconButton( "cleaning_services" ) { ToolTip = "<h3>Clean up motion</h3>Sliding feet and shaking out of how the selected track's character moves.", IconSize = 16, OnClick = clean } );
		} );
		button = made;
	}
}
