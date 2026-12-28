using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using Editor;
using Sandbox;
using Sandbox.MovieMaker;

namespace HoldItem;

/// <summary>
/// The movies of the project, for every Movie Maker tool of Toolgun: those in the scenes that are
/// open, and those in the scenes on disk. Opening one brings its scene to the front and shows it in
/// Movie Maker; what was open before stays open in its own tab.
/// </summary>
public static class HoldMovies
{
	public sealed record Row( string Id, string Name, string Scene, bool Current );

	/// <summary>A movie's player. Movie is the name of its file, or "" for one kept in the scene.</summary>
	private sealed record Found( string Scene, Guid Player, string Object, string Movie );

	private const string PlayerType = "Sandbox.MovieMaker.MoviePlayer";

	private static readonly Dictionary<string, (DateTime Written, string Path, Found[] Movies)> _files = new( StringComparer.OrdinalIgnoreCase );
	private static Dictionary<string, Found> _known = new();
	private static Task _reading;
	private static RealTimeSince _looked = 100f;

	private static Found _wanted;
	private static Action<string> _done;
	private static RealTimeSince _since;
	private static bool _ready;

	/// <summary>A change waits in Movie Maker to be applied or cancelled.</summary>
	public static bool Pending => Ask( () => HoldMovie.Unapplied );

	/// <summary>Without an answer where Movie Maker is not the one this was made for: the list goes on.</summary>
	private static T Ask<T>( Func<T> what )
	{
		try
		{
			return what();
		}
		catch ( MovieMakerChanged )
		{
			return default;
		}
	}

	/// <summary>The movies as they are now, the ones in the scene in front first.</summary>
	public static IReadOnlyList<Row> List()
	{
		Read();
		var playing = Ask( () => HoldMovie.Player );
		var front = SceneEditorSession.Active;
		var all = new List<(Found Movie, bool Front, bool Current)>();
		var open = new HashSet<string>( StringComparer.OrdinalIgnoreCase );
		foreach ( var session in Sessions )
		{
			var path = PathOf( session );
			if ( path != "" )
				open.Add( path );
			foreach ( var player in Players( session.Scene ) )
				all.Add( (new( path != "" ? path : session.Scene.Name, player.Id, player.GameObject.Name, MovieName( (player.Resource as MovieResource)?.ResourcePath )), session == front, player == playing) );
		}
		lock ( _files )
		{
			foreach ( var movie in _files.Where( f => !open.Contains( f.Key ) ).OrderBy( f => f.Key, StringComparer.OrdinalIgnoreCase ).SelectMany( f => f.Value.Movies ) )
				all.Add( (movie, false, false) );
		}

		var known = new Dictionary<string, Found>();
		var rows = new List<Row>();
		foreach ( var (movie, _, current) in all.OrderByDescending( m => m.Front ) )
		{
			var id = $"{(uint)movie.Scene.FastHash():x8}{movie.Player:N}";
			if ( !known.TryAdd( id, movie ) )
				continue;
			var name = movie.Movie == "" ? movie.Object : movie.Movie;
			// The same movie on two objects of a scene is told apart by them.
			if ( movie.Movie != "" && all.Count( m => m.Movie.Scene == movie.Scene && m.Movie.Movie == movie.Movie ) > 1 )
				name = $"{name} ({movie.Object})";
			rows.Add( new( id, string.IsNullOrWhiteSpace( name ) ? "Movie" : name, Path.GetFileNameWithoutExtension( movie.Scene ), current ) );
		}
		_known = known;
		return rows;
	}

	/// <summary>Opens a movie of the list. Done is told once it is open (null), or why it is not.</summary>
	public static void Open( string id, Action<string> done )
	{
		if ( !_known.TryGetValue( id, out var movie ) )
			done( "This movie is not in the project any more." );
		else if ( Game.IsPlaying )
			done( "Stop playing in s&box first." );
		else if ( Pending )
			done( "Apply or cancel the change that is pending in Movie Maker first." );
		else
		{
			var session = Sessions.Where( s => SceneOf( s ) == movie.Scene ).OrderByDescending( s => Players( s.Scene ).Any( p => p.Id == movie.Player ) ).FirstOrDefault() ?? OpenScene( movie.Scene );
			if ( session is null )
			{
				done( $"{Path.GetFileName( movie.Scene )} could not be opened." );
				return;
			}
			session.MakeActive();
			_done?.Invoke( "Another movie was opened." );
			(_wanted, _done, _since, _ready) = (movie, done, 0f, false);
		}
	}

	/// <summary>Adds a character of the scene to the movie that is open. Null, or why it cannot.</summary>
	public static string Add( string id )
	{
		if ( !Guid.TryParse( id, out var guid ) || SceneEditorSession.Active?.Scene?.GetAllComponents<SkinnedModelRenderer>().FirstOrDefault( r => r.Id == guid ) is not { } renderer )
			return "This character is not in the scene any more.";
		try
		{
			return HoldMovie.Add( renderer ) ? null : "Open your movie in Movie Maker first.";
		}
		catch ( MovieMakerChanged e )
		{
			return e.Message;
		}
	}

	private static SceneEditorSession OpenScene( string scene )
	{
		// One that was only just put there is not known to the editor yet.
		if ( AssetSystem.FindByPath( scene ) is null )
		{
			string path;
			lock ( _files )
				path = _files.TryGetValue( scene, out var file ) ? file.Path : null;
			if ( path is not null )
				AssetSystem.RegisterFile( path );
		}
		return SceneEditorSession.CreateFromPath( scene );
	}

	/// <summary>Movie Maker follows the scene by itself, to the first movie in it: from there it goes to the one that is wanted.</summary>
	[EditorEvent.Frame]
	private static void Follow()
	{
		if ( _wanted is not { } movie )
			return;
		string why = null;
		try
		{
			var session = SceneEditorSession.Active;
			var ready = session is { Scene: { IsLoading: false } scene } && SceneOf( session ) == movie.Scene;
			if ( ready && !_ready )
			{
				// Loading it took what it took: Movie Maker has its time from here.
				_ready = true;
				_since = 0f;
			}
			if ( ready && Players( session.Scene ).FirstOrDefault( p => p.Id == movie.Player ) is { } player )
			{
				if ( HoldMovie.Player is { } shown && shown.Scene == session.Scene )
				{
					if ( shown != player )
						HoldMovie.Show( player );
				}
				else if ( _since < 10f )
					return;
				else
					why = "Open Movie Maker in s&box: View, then Movie Maker.";
			}
			else if ( _since < (_ready ? 10f : 85f) )
				return;
			else
				why = _ready ? "This movie is not in its scene any more." : "Its scene takes too long to load.";
		}
		catch ( MovieMakerChanged e )
		{
			why = e.Message;
		}
		var done = _done;
		(_wanted, _done) = (null, null);
		done( why );
	}

	private static IEnumerable<SceneEditorSession> Sessions => SceneEditorSession.All.Where( s => !s.IsPrefabSession && s.Scene.IsValid() ).ToArray();
	private static IEnumerable<MoviePlayer> Players( Scene scene ) => scene.Components.GetAll<MoviePlayer>( FindMode.EverythingInDescendants );
	private static string PathOf( SceneEditorSession session ) => session.Scene.Source?.ResourcePath ?? "";
	private static string SceneOf( SceneEditorSession session ) => PathOf( session ) is { Length: > 0 } path ? path : session.Scene.Name;
	private static string MovieName( string path ) => string.IsNullOrEmpty( path ) ? "" : Path.GetFileNameWithoutExtension( path );

	/// <summary>Reads the scenes on disk that changed since the last time, aside from the editor.</summary>
	private static void Read()
	{
		if ( _looked < 5f || _reading is { IsCompleted: false } )
			return;
		_looked = 0f;
		var assets = Project.Current.GetAssetsPath();
		if ( !Directory.Exists( assets ) )
			return;
		_reading = Task.Run( () =>
		{
			var there = new HashSet<string>( StringComparer.OrdinalIgnoreCase );
			foreach ( var file in new DirectoryInfo( assets ).EnumerateFiles( "*.scene", new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true } ) )
			{
				var scene = Path.GetRelativePath( assets, file.FullName ).Replace( '\\', '/' ).ToLowerInvariant();
				there.Add( scene );
				lock ( _files )
				{
					if ( _files.TryGetValue( scene, out var before ) && before.Written == file.LastWriteTimeUtc )
						continue;
				}
				// One that is being written is looked at again the next time.
				if ( MoviesIn( scene, file.FullName ) is not { } movies )
					continue;
				lock ( _files )
					_files[scene] = (file.LastWriteTimeUtc, file.FullName, movies);
			}
			lock ( _files )
			{
				foreach ( var gone in _files.Keys.Where( k => !there.Contains( k ) ).ToArray() )
					_files.Remove( gone );
			}
		} );
	}

	private static Found[] MoviesIn( string scene, string path )
	{
		try
		{
			var text = File.ReadAllText( path );
			if ( !text.Contains( PlayerType, StringComparison.Ordinal ) )
				return Array.Empty<Found>();
			using var json = JsonDocument.Parse( text, new JsonDocumentOptions { MaxDepth = 512 } );
			var found = new List<Found>();
			Collect( json.RootElement, "GameObjects" );
			return found.ToArray();

			void Collect( JsonElement of, string name )
			{
				if ( !of.TryGetProperty( name, out var objects ) || objects.ValueKind != JsonValueKind.Array )
					return;
				foreach ( var o in objects.EnumerateArray() )
				{
					if ( o.TryGetProperty( "Components", out var components ) && components.ValueKind == JsonValueKind.Array )
					{
						foreach ( var c in components.EnumerateArray().Where( c => c.TryGetProperty( "__type", out var type ) && type.ValueKind == JsonValueKind.String && type.GetString() == PlayerType ) )
						{
							if ( c.TryGetProperty( "__guid", out var id ) && id.TryGetGuid( out var guid ) )
								found.Add( new( scene, guid, o.TryGetProperty( "Name", out var called ) ? called.GetString() : "", c.TryGetProperty( "Resource", out var movie ) && movie.ValueKind == JsonValueKind.String ? MovieName( movie.GetString() ) : "" ) );
						}
					}
					Collect( o, "Children" );
				}
			}
		}
		catch ( IOException )
		{
			return null;
		}
		catch ( Exception e ) when ( e is UnauthorizedAccessException or JsonException or InvalidOperationException )
		{
			// Not a scene: it is read again once it changes.
			return Array.Empty<Found>();
		}
	}
}
