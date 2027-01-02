using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using Editor;
using Sandbox;
using Sandbox.MovieMaker;

namespace HoldItem;

/// <summary>
/// Hold item in the editor: its button in Movie Maker, its entry in the menu, and the characters
/// that are worked on.
/// </summary>
public sealed class HoldItemTool
{
	private static Widget _button;
	private static RealTimeSince _looked;
	private static bool _off;

	private static HoldItemTool _current;

	private readonly Dictionary<SkinnedModelRenderer, HoldCharacter> _characters = new();

	public HoldMovie Movie { get; }

	/// <summary>The character the window shows. Others keep what was set for them.</summary>
	public HoldCharacter Shown { get; private set; }

	/// <summary>Names the folder of the character shown, for Toolgun's window and from it.</summary>
	private static string OpenPath => Path.Combine( HoldCharacter.Root, "open.txt" );
	private string _open;

	[EditorEvent.Frame]
	private static void KeepButton()
	{
		if ( _off || _looked < 1f )
			return;
		_looked = 0f;
		try
		{
			HoldMovie.KeepButton( ref _button, Open, LookWindow.Open, CleanWindow.Open );
		}
		catch ( MovieMakerChanged e )
		{
			_off = true;
			Log.Info( $"{e.Message} ({e.InnerException?.Message})" );
		}
	}

	/// <summary>
	/// Whether the change is still there, also when the window was closed: once it is applied or
	/// cancelled, what was only made for it is put back.
	/// </summary>
	[EditorEvent.Frame]
	private static void Watch()
	{
		if ( _current is not { } tool )
			return;
		try
		{
			if ( tool.Movie.Closed ? tool.Movie.Pending : tool.Movie.Alive && tool.Shown is { } shown && shown.Renderer.IsValid() )
				return;
		}
		catch ( MovieMakerChanged )
		{
		}
		tool.End();
		HoldWindow.Done( tool );
	}

	private void End()
	{
		if ( _current == this )
			_current = null;
		Movie.Closed = true;
		try
		{
			foreach ( var character in _characters.Values )
				character.End();
			Movie.End();
		}
		catch ( MovieMakerChanged e )
		{
			Log.Info( $"{e.Message} ({e.InnerException?.Message})" );
		}
	}

	[Menu( "Editor", "Toolgun/Hold item", "back_hand" )]
	public static void Open()
	{
		try
		{
			if ( HoldWindow.Back() )
				return;
			if ( _current is { Movie.Pending: true } waiting )
			{
				// The window was closed before the change was applied.
				waiting.Movie.Closed = false;
				HoldWindow.Open( waiting );
				return;
			}
			var movie = HoldMovie.Begin( out var selected, out var missing );
			if ( movie is null )
			{
				HoldWindow.Say( missing );
				return;
			}
			var track = movie.CharacterOf( selected ) ?? (movie.Characters is { Count: 1 } only ? only[0] : null);
			if ( track is null || movie.Target( track ) is not SkinnedModelRenderer { Model: { } model } renderer || !CanHold( model ) )
			{
				HoldWindow.Say( "Click the track of a character with two arms in Movie Maker first." );
				return;
			}
			_current?.End();
			var tool = _current = new HoldItemTool( movie );
			tool.Load( renderer, track );
			HoldWindow.Open( tool );
		}
		catch ( MovieMakerChanged e )
		{
			HoldWindow.Say( e.Message );
			Log.Info( $"{e.Message} ({e.InnerException?.Message})" );
		}
	}

	/// <summary>
	/// Opens the character Toolgun's window asks for, by its folder's name, and says why when it
	/// cannot. The window here stays behind what is in front.
	/// </summary>
	public static string OpenFor( string id )
	{
		try
		{
			if ( _current is { Shown: { } working } open && (open.Movie.Pending || working.Busy && open.Movie.Alive) )
			{
				if ( open.Find( id ) is not { } known )
					return Gone;
				open.Movie.Closed = false;
				open.Load( known.Renderer, known.Track );
				HoldWindow.Open( open, raise: false );
				return null;
			}
			var movie = HoldMovie.Begin( out _, out var missing, switchMode: true, usual: HoldCapture.RangeOf( Path.Combine( HoldCharacter.Root, id ) ) );
			if ( movie is null )
				return missing;
			var tool = new HoldItemTool( movie );
			if ( tool.Find( id ) is not { } found )
				return Gone;
			_current?.End();
			_current = tool;
			tool.Load( found.Renderer, found.Track );
			HoldWindow.Open( tool, raise: false );
			return null;
		}
		catch ( MovieMakerChanged e )
		{
			Log.Info( $"{e.Message} ({e.InnerException?.Message})" );
			return e.Message;
		}
	}

	/// <summary>
	/// Applies a character's change, by its folder's name, for Toolgun's window: what is set there
	/// now, which is fitted first. Says why when it cannot, else null.
	/// </summary>
	public static async Task Apply( string id, Action<string> said )
	{
		said( await Applied( id ) );
	}

	private static async Task<string> Applied( string id )
	{
		try
		{
			RealTimeSince began = 0f;
			while ( true )
			{
				if ( _current is not { } open || open._characters.Values.FirstOrDefault( c => Path.GetFileName( c.Folder ) == id ) is not { } character || !open.Movie.Alive || !open.Movie.Pending && !character.Busy )
					return "Nothing waits to be applied in Movie Maker.";
				// The window here looks for changes now and then, and not at all once it is closed.
				// Everyone's change is applied together; who carries for another has it from there.
				var ready = true;
				foreach ( var one in open._characters.Values.Where( c => c == character || c.CarriesFor is null ).ToArray() )
					ready &= one.TakeOver();
				if ( ready )
				{
					if ( character.Problem is { } problem )
						return problem;
					open.Movie.Apply();
					return open.Movie.Pending ? "Movie Maker did not take it. Press Apply there." : null;
				}
				// Toolgun gives up after 15 seconds.
				if ( began > 10f )
					return "s&box is still working on it. Try again in a moment.";
				await Task.Delay( 30 );
			}
		}
		catch ( MovieMakerChanged e )
		{
			Log.Info( $"{e.Message} ({e.InnerException?.Message})" );
			return e.Message;
		}
	}

	/// <summary>Why the character that is open has no result, or null.</summary>
	public static string Problem => _current is { Movie.Closed: false, Shown: { } shown } ? shown.Problem : null;

	private const string Gone = "This character is not in the movie any more.";

	private (SkinnedModelRenderer Renderer, IReferenceTrack<SkinnedModelRenderer> Track)? Find( string id )
	{
		foreach ( var track in Movie.Characters )
		{
			if ( track.Parent is IReferenceTrack parent && HoldCharacter.FolderName( parent.Id ) == id && Movie.Target( track ) is SkinnedModelRenderer { BoneMergeTarget: null, Model: { } model } renderer && CanHold( model ) )
				return (renderer, track);
		}
		return null;
	}

	private HoldItemTool( HoldMovie movie ) => Movie = movie;

	/// <summary>A character with two arms.</summary>
	public static bool CanHold( Model model ) => HoldBones.Hand( model, left: true ) is not null && HoldBones.Hand( model, left: false ) is not null;

	/// <summary>Shows a character by its folder's name.</summary>
	public void Load( string id )
	{
		if ( Find( id ) is { } found )
			Load( found.Renderer, found.Track );
	}

	/// <summary>Shows another character of the movie, with what it holds.</summary>
	public void Load( SkinnedModelRenderer renderer )
	{
		if ( renderer != Shown?.Renderer && Movie.Characters.FirstOrDefault( t => Movie.Target( t ) == (object)renderer ) is { } track )
			Load( renderer, track );
	}

	private HoldCharacter Get( SkinnedModelRenderer renderer, IReferenceTrack<SkinnedModelRenderer> track )
	{
		if ( !_characters.TryGetValue( renderer, out var character ) )
		{
			_characters[renderer] = character = new HoldCharacter( Movie, renderer, ((IReferenceTrack)track.Parent).Id, track.Id )
			{
				Others = id => Find( id ) is { } found ? Get( found.Renderer, found.Track ) : null,
				Restarted = () =>
				{
					foreach ( var other in _characters.Values )
						other.Show();
				},
			};
			character.Start();
		}
		return character;
	}

	private void Load( SkinnedModelRenderer renderer, IReferenceTrack<SkinnedModelRenderer> track )
	{
		var character = Shown = Get( renderer, track );
		_open = Path.GetFileName( character.Folder );
		File.WriteAllText( OpenPath, _open );
	}

	/// <summary>Shows the character chosen in Toolgun's window.</summary>
	public void Follow()
	{
		if ( !File.Exists( OpenPath ) || File.ReadAllText( OpenPath ).Trim() is not { Length: > 0 } open || open == _open )
			return;
		_open = open;
		if ( Movie.Characters.FirstOrDefault( t => t.Parent is IReferenceTrack parent && HoldCharacter.FolderName( parent.Id ) == open ) is { } track && Movie.Target( track ) is SkinnedModelRenderer renderer )
			Load( renderer, track );
	}
}
