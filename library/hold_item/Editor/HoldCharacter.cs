using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using Editor;
using Sandbox;
using Sandbox.MovieMaker;
using Sandbox.MovieMaker.Compiled;

namespace HoldItem;

/// <summary>
/// One character's hold: its motion, its item and what is set, in a folder of the project that
/// Toolgun's window can have open at the same time.
/// </summary>
public sealed class HoldCharacter
{
	public SkinnedModelRenderer Renderer { get; }
	public GameObject Item { get; private set; }
	public HoldDocument Document { get; private set; }
	public HoldFrames Frames { get; private set; }
	public string Folder { get; }

	/// <summary>Why there is no result, or null.</summary>
	public string Problem { get; private set; }

	/// <summary>What was changed in the scene for it, or null.</summary>
	public string Note { get; private set; }
	public bool Busy { get; private set; }

	/// <summary>Counts up when something the window shows changed.</summary>
	public int Changes { get; private set; }

	public float Seconds => (float)_capture.Range.Duration.TotalSeconds;

	/// <summary>Seconds from the start of the hold.</summary>
	public float Playhead
	{
		get => Math.Clamp( (float)(_movie.Playhead - _capture.Range.Start).TotalSeconds, 0f, Seconds );
		set => _movie.Playhead = _capture.Range.Start + MovieTime.FromSeconds( Math.Clamp( value, 0f, Seconds ) );
	}

	public bool Playing => _movie.Playing;

	public int Frame => Math.Clamp( (int)MathF.Round( Playhead * _capture.Rate ), 0, _capture.Frames - 1 );

	private readonly HoldMovie _movie;
	private readonly HoldCapture _capture;
	private readonly Guid _object, _component;
	private readonly HashSet<string> _shown = new();
	private readonly Stack<string> _undo = new(), _redo = new();
	private string _saved;
	private RealTimeSince _changed = 10f;
	private DateTime _seen;
	private bool _again;

	private string DocumentPath => Path.Combine( Folder, "hold.json" );

	public static string Root => Path.Combine( Project.Current.GetRootPath(), ".toolgun", "hold" );
	public static string FolderName( Guid objectTrack ) => $"{objectTrack:N}"[..12];

	public HoldCharacter( HoldMovie movie, SkinnedModelRenderer renderer, Guid objectTrack, Guid componentTrack )
	{
		_movie = movie;
		(_object, _component) = (objectTrack, componentTrack);
		Renderer = renderer;
		Folder = Path.Combine( Root, FolderName( objectTrack ) );
		Directory.CreateDirectory( Folder );
		Document = HoldJson.Read<HoldDocument>( DocumentPath ) ?? new();
		Item = HeldBy( renderer );
		_capture = HoldCapture.Read( movie, renderer, Item );
		_saved = JsonSerializer.Serialize( Document );
		if ( !_capture.Moves )
		{
			Fail( "Nothing moves in this time. If an AnimGraph moves the character, use \"AnimGraph Parameters to Bones\" first." );
			return;
		}
		// A result put into the movie before is not fitted again: the motion it came from is still here.
		if ( !_capture.Is( HoldFrames.Read( Folder ) ) )
		{
			Document.Blocks.Clear();
			Document.Moments.Clear();
			_saved = JsonSerializer.Serialize( Document );
			var hanger = Item?.Parent?.Name ?? "";
			var left = hanger.EndsWith( "_l", StringComparison.OrdinalIgnoreCase ) || hanger.Contains( "left", StringComparison.OrdinalIgnoreCase );
			_capture.Write( Folder, renderer, renderer.GameObject.Name, left ? "left" : "right" );
		}
		if ( Item is null )
		{
			Fail( "Click the item in the scene, then press Use selected." );
			return;
		}
		_ = Prepare();
	}

	/// <summary>What hangs from a hand or a hold bone and is not worn.</summary>
	private static GameObject HeldBy( SkinnedModelRenderer renderer ) =>
		renderer.GameObject.GetComponentsInChildren<ModelRenderer>()
			.Where( r => r != renderer && r.Model is not null && r is not SkinnedModelRenderer { BoneMergeTarget: not null } )
			.Select( r => r.GameObject )
			.FirstOrDefault( o => o.Parent is { } p && p != renderer.GameObject
				&& (p.Name.StartsWith( "hold", StringComparison.OrdinalIgnoreCase ) || p.Name.Contains( "hand", StringComparison.OrdinalIgnoreCase )) );

	/// <summary>Takes another object of the scene as the item.</summary>
	public void UseItem( GameObject item )
	{
		if ( item?.GetComponent<ModelRenderer>() is not { Model: not null } renderer || renderer == Renderer )
		{
			Fail( "Select an object with a model, then press Use selected." );
			return;
		}
		Item = item;
		_capture.ReadHanger( _movie, item );
		_ = Prepare();
	}

	/// <summary>Finds the hand spots of the item the first time it is used.</summary>
	private async Task Prepare()
	{
		var renderer = Item.GetComponent<ModelRenderer>();
		var name = Regex.Replace( Path.GetFileNameWithoutExtension( renderer.Model.ResourcePath ?? Item.Name ).ToLowerInvariant(), "[^a-z0-9_]+", "_" );
		var items = Path.Combine( Root, "items" );
		var prepared = Path.Combine( items, name + ".hold_item.json" );
		if ( !File.Exists( prepared ) )
		{
			Busy = true;
			Problem = null;
			Changes++;
			Directory.CreateDirectory( items );
			var shape = Path.Combine( items, name + ".glb" );
			string problem;
			try
			{
				HoldCapture.WriteShape( renderer.Model, Item.WorldScale.x / Math.Max( Renderer.WorldScale.x, .001f ), shape );
				problem = await HoldToolgun.Run( "hold", "item", shape, "--to", prepared );
			}
			catch ( Exception e ) when ( e is InvalidOperationException or IOException )
			{
				problem = e.Message;
			}
			Busy = false;
			if ( !_movie.Alive )
				return;
			if ( problem is not null )
			{
				Fail( problem );
				return;
			}
		}
		// Physics would pull it out of the hands while the movie plays, and a ragdoll the bones
		// it hangs from.
		foreach ( var body in Item.GetComponents<Rigidbody>() )
			body.MotionEnabled = false;
		foreach ( var ragdoll in Renderer.GameObject.GetComponents<ModelPhysics>().Where( p => p.Enabled ).ToArray() )
		{
			ragdoll.Enabled = false;
			Note = $"The ragdoll of {Renderer.GameObject.Name} was turned off, because it pulls the item away.";
		}
		Document.Item = prepared;
		Write();
	}

	private void Fail( string problem )
	{
		Busy = false;
		Problem = problem;
		Changes++;
	}

	/// <summary>The blocks shown: the ones set, or the ones Toolgun found.</summary>
	public IReadOnlyList<HoldBlock> Blocks => Document.Blocks.Count > 0 ? Document.Blocks : Found();

	private List<HoldBlock> Found() =>
		Frames?.Info.Blocks.Select( b => new HoldBlock { To = b.To, Kind = b.Kind, Ease = b.Ease, Sure = b.Sure } ).ToList() ?? new();

	/// <summary>The found blocks become the document's own once one of them is changed.</summary>
	public void OwnBlocks()
	{
		if ( Document.Blocks.Count == 0 )
			Document.Blocks = Found();
	}

	/// <summary>
	/// Fits again after a change. Changes in quick succession, like a drag, are one undo step.
	/// </summary>
	public void Save()
	{
		if ( _changed > .6f )
		{
			_undo.Push( _saved );
			_redo.Clear();
		}
		_changed = 0f;
		Write();
	}

	private void Write()
	{
		Document.Revision++;
		_saved = JsonSerializer.Serialize( Document );
		HoldJson.Write( DocumentPath, Document );
		_seen = File.GetLastWriteTimeUtc( DocumentPath );
		_ = Fit();
	}

	public bool CanUndo => _undo.Count > 0;
	public bool CanRedo => _redo.Count > 0;
	public void Undo() => Back( _undo, _redo );
	public void Redo() => Back( _redo, _undo );

	private void Back( Stack<string> from, Stack<string> to )
	{
		if ( from.Count == 0 )
			return;
		to.Push( _saved );
		var revision = Document.Revision;
		Document = JsonSerializer.Deserialize<HoldDocument>( from.Pop() );
		Document.Revision = revision;
		_changed = 10f;
		Write();
	}

	/// <summary>Takes over what was changed in Toolgun's window.</summary>
	public void Watch()
	{
		if ( Busy || !File.Exists( DocumentPath ) )
			return;
		var time = File.GetLastWriteTimeUtc( DocumentPath );
		if ( time == _seen )
			return;
		// Half written files are read again next time.
		if ( HoldJson.Read<HoldDocument>( DocumentPath ) is not { } document )
			return;
		_seen = time;
		if ( document.Revision == Document.Revision )
			return;
		_undo.Push( _saved );
		_redo.Clear();
		_changed = 10f;
		Document = document;
		_saved = JsonSerializer.Serialize( Document );
		_ = Fit();
	}

	private async Task Fit()
	{
		try
		{
			await FitAll();
		}
		catch ( MovieMakerChanged e )
		{
			Fail( e.Message );
		}
	}

	/// <summary>One at a time; what changes meanwhile is fitted after it.</summary>
	private async Task FitAll()
	{
		_again = true;
		if ( Busy )
			return;
		Busy = true;
		Problem = null;
		Changes++;
		while ( _again )
		{
			_again = false;
			var problem = await HoldToolgun.Run( "hold", "fit", Folder );
			if ( !_movie.Alive )
			{
				Busy = false;
				return;
			}
			if ( problem is null && HoldFrames.Read( Folder ) is { } frames )
			{
				Frames = frames;
				Show();
				Changes++;
			}
			else if ( !_again )
			{
				Fail( problem ?? "Toolgun's result could not be read." );
				return;
			}
		}
		Busy = false;
		Changes++;
	}

	/// <summary>The result as Movie Maker's pending change.</summary>
	private void Show()
	{
		_shown.UnionWith( Frames.Bones );
		var item = Item.IsValid() ? _movie.TrackOf( Item ) : null;
		_movie.Show( _capture.Tracks( Frames, _shown, Renderer, _object, _component, item, Item ) );
	}

	/// <summary>The item's own axes in the scene, which adjustments are along: forward, left, up.</summary>
	public Transform ItemAxes => Renderer.WorldTransform.ToWorld( Frames.Axes( Math.Min( Frame, Frames.Frames - 1 ) ) );
}
