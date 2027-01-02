using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Editor;
using Sandbox;

namespace HoldItem;

/// <summary>
/// Tells Toolgun's window which movies and characters there are, in characters.json, and opens the
/// one it asks for in ask.txt. The file is touched while the editor runs, so Toolgun knows it does.
/// </summary>
public static class HoldList
{
	/// <summary>Id is "" for a character of the scene that is not in the movie; Object is what it is in the scene.</summary>
	public sealed record Row( string Name, string Id, string Holds, string Why, string Object );

	private static string ListPath => Path.Combine( HoldCharacter.Root, "characters.json" );
	private static string AskPath => Path.Combine( HoldCharacter.Root, "ask.txt" );

	private static RealTimeSince _listed, _touched, _asked, _answered;
	private static string _written;

	/// <summary>The characters as they were listed last.</summary>
	public static IReadOnlyList<Row> Rows { get; private set; } = Array.Empty<Row>();

	private sealed record Answered( string Request, string Message );

	/// <summary>What was asked for lately, by one window or another, and why it is not open, or null.</summary>
	private static readonly List<Answered> _answers = new();
	/// <summary>Why the last one is not, for a while.</summary>
	private static string _answer;
	/// <summary>A clip was asked for last: what is wrong with a hold is no answer to that.</summary>
	private static bool _sent;

	[EditorEvent.Frame]
	private static void Tick()
	{
		if ( Project.Current is null )
			return;
		try
		{
			if ( _asked > .25f )
			{
				_asked = 0f;
				Answer();
			}
			if ( _listed > 1f )
			{
				_listed = 0f;
				Write();
			}
		}
		catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException )
		{
			// Toolgun has it open; the next time is soon.
		}
	}

	private static void Answer()
	{
		if ( !File.Exists( AskPath ) )
			return;
		var age = DateTime.UtcNow - File.GetLastWriteTimeUtc( AskPath );
		var request = File.ReadAllText( AskPath ).Trim();
		File.Delete( AskPath );
		var words = request.Split( ' ' );
		// One from before the editor was started is not wanted any more. Toolgun waits longer for a movie.
		if ( request.Length == 0 || age > TimeSpan.FromSeconds( words.Length > 2 && words[2] is ("movie" or "add") ? 90 : 15 ) )
			return;
		if ( words.Length > 2 && words[2] == "movie" )
		{
			// Its scene may take a while to load: it is answered once the movie is open.
			HoldMovies.Open( words[0], why => Said( request, why, sent: false ) );
			return;
		}
		if ( words.Length > 2 && words[2] == "add" )
		{
			Said( request, HoldMovies.Add( words[0] ), sent: false );
			return;
		}
		if ( words.Length > 2 && words[2] == "apply" )
		{
			_ = HoldItemTool.Apply( words[0], why => Said( request, why, sent: false ) );
			return;
		}
		var sent = words.Length > 2 && words[2] == "send";
		Said( request, sent ? HoldSend.Show( words[0] ) : HoldItemTool.OpenFor( words[0] ), sent );
	}

	private static void Said( string request, string answer, bool sent )
	{
		_answers.Add( new( request, answer ) );
		if ( _answers.Count > 8 )
			_answers.RemoveAt( 0 );
		(_answer, _sent) = (answer, sent);
		_answered = 0f;
		_listed = 10f;
	}

	private static void Write()
	{
		var found = new List<(SkinnedModelRenderer Renderer, string Id)>();
		var shown = new HashSet<object>();
		string message;
		try
		{
			message = HoldMovie.List( ( renderer, objectTrack ) =>
			{
				if ( renderer is { BoneMergeTarget: null, Model: { } model } && HoldItemTool.CanHold( model ) && shown.Add( renderer ) )
				{
					found.Add( (renderer, HoldCharacter.FolderName( objectTrack )) );
					HoldSend.WriteSkeleton( renderer, HoldCharacter.FolderName( objectTrack ) );
				}
			} );
		}
		catch ( MovieMakerChanged e )
		{
			message = e.Message;
		}
		foreach ( var renderer in SceneEditorSession.Active?.Scene?.GetAllComponents<SkinnedModelRenderer>() ?? Array.Empty<SkinnedModelRenderer>() )
		{
			if ( renderer.BoneMergeTarget is null && renderer.Model is { } model && HoldItemTool.CanHold( model ) && shown.Add( renderer ) )
				found.Add( (renderer, "") );
		}

		// Several with one name are numbered from the top of the scene tree, so each keeps its number.
		var names = new Dictionary<string, int>();
		var rows = new List<Row>();
		foreach ( var (renderer, id) in found.OrderBy( f => Place( f.Renderer.GameObject ), StringComparer.Ordinal ) )
		{
			var name = string.IsNullOrWhiteSpace( renderer.GameObject.Name ) ? "Character" : renderer.GameObject.Name;
			names[name] = names.GetValueOrDefault( name ) + 1;
			rows.Add( new( names[name] == 1 ? name : $"{name} {names[name]}", id, string.Join( ", ", HoldCharacter.HeldBy( renderer ).Select( o => o.Name ) ),
				id == "" ? "Click one to add it to the movie." : null, $"{renderer.Id:N}" ) );
		}
		rows = rows.OrderBy( r => Digits.Replace( r.Name, m => m.Value.PadLeft( 9, '0' ) ), StringComparer.OrdinalIgnoreCase ).ToList();
		Rows = rows;

		// Its cause may be gone meanwhile.
		if ( _answered > 8f )
			_answer = null;
		var list = new { Version = 1, Answers = _answers, Pending = HoldMovies.Pending, Message = _answer ?? message ?? (_sent && _answered <= 8f ? null : HoldItemTool.Problem), Characters = rows, Movies = HoldMovies.List() };
		var text = System.Text.Json.JsonSerializer.Serialize( list );
		if ( text != _written )
		{
			Directory.CreateDirectory( HoldCharacter.Root );
			HoldJson.Write( ListPath, list );
			_written = text;
			_touched = 0f;
		}
		else if ( _touched > 3f )
		{
			_touched = 0f;
			if ( File.Exists( ListPath ) )
				File.SetLastWriteTimeUtc( ListPath, DateTime.UtcNow );
			else
				_written = null;
		}
	}

	private static readonly System.Text.RegularExpressions.Regex Digits = new( @"\d+" );

	/// <summary>Where it is in the scene tree, in a form that sorts from top to bottom.</summary>
	private static string Place( GameObject o ) =>
		o.Parent is { } parent ? $"{Place( parent )}{parent.Children.IndexOf( o ):D6}/" : "";
}
