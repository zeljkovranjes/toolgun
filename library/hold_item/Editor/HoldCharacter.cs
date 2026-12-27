using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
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
	public HoldDocument Document { get; private set; }

	/// <summary>What it holds. The second one is for the hand the first leaves free.</summary>
	public IReadOnlyList<GameObject> Items => _items;
	private readonly GameObject[] _items = new GameObject[2];

	/// <summary>The item that is worked on, 0 or 1.</summary>
	public int Which { get; private set; }
	public GameObject Item => _items[Which];
	public HoldSettings Settings => Which == 1 && Document.Other is { } other ? other : Document;
	public HoldItemResult Info => Frames?.Of( Which );

	/// <summary>Finds another character of the movie by its folder's name.</summary>
	public Func<string, HoldCharacter> Others { get; set; }

	/// <summary>Whose item this one carries too, or null. Everything is set there.</summary>
	public HoldCharacter CarriesFor { get; private set; }

	/// <summary>Who carries the item too, or null.</summary>
	public HoldCharacter With => Document.With is { } id ? Others?.Invoke( id ) : null;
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

	/// <summary>The item's file for Toolgun. The scene says what the item is, not the document.</summary>
	private readonly string[] _prepared = new string[2];

	/// <summary>Whether nothing more is to be shown: a change that is pending is, also without the window.</summary>
	private bool Over => _movie.Closed ? !_movie.Pending : !_movie.Alive;

	/// <summary>Where the item was before it was shown in the hands. Movie Maker only puts back what has a track.</summary>
	private readonly Transform?[] _place = new Transform?[2];
	private readonly HashSet<string>[] _shownParts = { new(), new() };

	/// <summary>Turned off for the item, and on again when the change is cancelled.</summary>
	private readonly List<Rigidbody> _bodies = new();
	private readonly List<ModelPhysics> _ragdolls = new();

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
		FindItems();
		_capture = HoldCapture.Read( movie, renderer, _items );
		_saved = JsonSerializer.Serialize( Document );
		if ( !_capture.Moves )
		{
			Fail( Still );
			return;
		}
		// A result put into the movie before is not fitted again: the motion it came from is still here.
		if ( !_capture.Is( HoldFrames.Read( Folder ), movie.Full ) )
		{
			// What is set for a time counts only for the motion it was set for.
			if ( !_capture.Is( Folder ) )
			{
				if ( Document.Blocks.Count + Document.Moments.Count > 0 )
					_undo.Push( _saved );
				Document.Blocks.Clear();
				Document.Moments.Clear();
				_saved = JsonSerializer.Serialize( Document );
			}
			_capture.Write( Folder, renderer, renderer.GameObject.Name, OnLeft( _items[0] ) ? "left" : "right" );
			_fresh = true;
		}
		_capture.KeepRange( Folder );
		if ( _items[0] is null )
		{
			Fail( ChooseFirst );
			return;
		}
		_ = Prepare();
	}

	public const string ChooseFirst = "Click the item in the scene, then press Use selected.";

	/// <summary>The motion was read anew, not a result put into the movie before.</summary>
	private readonly bool _fresh;

	private sealed class SceneItems
	{
		public Guid[] Items { get; set; } = Array.Empty<Guid>();
	}

	private string ScenePath => Path.Combine( Folder, "scene.json" );

	/// <summary>The items chosen before, or what hangs from its hands.</summary>
	private void FindItems()
	{
		var known = HoldJson.Read<SceneItems>( ScenePath )?.Items ?? Array.Empty<Guid>();
		var hanging = HeldBy( Renderer ).Take( 2 ).ToArray();
		for ( var i = 0; i < known.Length && i < 2; i++ )
			_items[i] = Renderer.Scene.Directory.FindByGuid( known[i] );
		_items[0] ??= hanging.FirstOrDefault( o => o != _items[1] );
		if ( Document.Other is not null )
			_items[1] ??= hanging.FirstOrDefault( o => o != _items[0] );
		// One in each hand is two items, unless something else was set before.
		else if ( known.Length == 0 && Document.Revision == 0 && hanging.Length == 2 && OnLeft( hanging[0] ) != OnLeft( hanging[1] ) )
		{
			_items[1] = hanging[1];
			Document.Other = new();
		}
		if ( _items[1] is null )
			Document.Other = null;
	}

	private static bool OnLeft( GameObject item )
	{
		var hanger = item?.Parent?.Name ?? "";
		return hanger.EndsWith( "_l", StringComparison.OrdinalIgnoreCase ) || hanger.Contains( "left", StringComparison.OrdinalIgnoreCase );
	}

	/// <summary>Works on the first or the second item. Without a second one the next chosen object becomes it.</summary>
	public void Choose( int which )
	{
		Which = which;
		Changes++;
	}

	/// <summary>Someone else takes the other end of the item; null for nobody.</summary>
	public void CarryWith( string id )
	{
		if ( Document.With == id || id is not null && (Others?.Invoke( id ) is not { } other || other == this) )
			return;
		LetGo();
		Document.With = id;
		Which = 0;
		Save();
	}

	/// <summary>The one at the other end has its own motion back.</summary>
	private void LetGo()
	{
		if ( With is not { } other || other.CarriesFor != this )
			return;
		other.CarriesFor = null;
		other.Frames = null;
		_movie.Restart();
		Restarted?.Invoke();
		_ = other.Fit();
	}

	private void ShowWith()
	{
		if ( With is not { } other )
			return;
		other.CarriesFor = this;
		other.Problem = null;
		other.Frames = HoldFrames.Read( other.Folder );
		other.Show();
		other.Changes++;
	}

	/// <summary>The second item that was taken away last, for undo.</summary>
	private (GameObject Item, string Prepared) _away;

	/// <summary>Holds only one item again.</summary>
	public void RemoveOther()
	{
		Which = 0;
		if ( Document.Other is null )
			return;
		TakeBack();
		_away = (_items[1], _prepared[1]);
		Document.Other = null;
		_items[1] = null;
		_prepared[1] = null;
		KeepItems();
		Save();
	}

	/// <summary>The items before keep their own motion.</summary>
	private void TakeBack()
	{
		if ( Frames is null )
			return;
		Frames = null;
		_movie.Restart();
		PutBack();
		Restarted?.Invoke();
	}

	private void KeepItems() =>
		HoldJson.Write( ScenePath, new SceneItems { Items = _items.Where( i => i.IsValid() ).Select( i => i.Id ).ToArray() } );

	/// <summary>The parts of the item that can move by themselves.</summary>
	public IReadOnlyList<string> Parts => Item.IsValid() ? PartsOf( Item ).Select( b => b.Name ).ToArray() : Array.Empty<string>();

	private static IEnumerable<BoneCollection.Bone> PartsOf( GameObject item ) =>
		item.GetComponent<SkinnedModelRenderer>() is { Model: { } model }
			? model.Bones.AllBones.Where( b => b.Parent is not null && !NoPart.IsMatch( b.Name ) ) : Array.Empty<BoneCollection.Bone>();

	/// <summary>A weapon for the first person has the arms' bones too, and points that only mark a place.</summary>
	private static readonly Regex NoPart = new( "root|clavicle|arm_|hand|finger|hold_|muzzle|eject|camera|_ik|ik_|attach|twist", RegexOptions.IgnoreCase );

	/// <summary>Where a part is on the item, along the item's own axes, a little down from where it is fixed.</summary>
	public float[] SpotOf( string part )
	{
		if ( Info is not { } info || Item.GetComponent<SkinnedModelRenderer>()?.Model?.Bones.AllBones.FirstOrDefault( b => b.Name == part ) is not { } bone )
			return new float[3];
		var p = info.Placed;
		var placed = new Transform( new Vector3( p[0], p[1], p[2] ), new Rotation( p[3], p[4], p[5], p[6] ) );
		var at = placed.PointToWorld( bone.LocalTransform.Position * HoldCapture.SizeOf( Renderer, Item ) ) + Vector3.Down * 2.5f;
		return new[] { at.x, at.y, at.z };
	}

	private const string Still = "Nothing moves in this time. If an AnimGraph moves the character, use \"AnimGraph Parameters to Bones\" and Apply first.";

	/// <summary>What hangs from a hand or a hold bone and is not worn.</summary>
	public static IEnumerable<GameObject> HeldBy( SkinnedModelRenderer renderer ) =>
		renderer.GameObject.GetComponentsInChildren<ModelRenderer>()
			.Where( r => r != renderer && r.Model is not null && r is not SkinnedModelRenderer { BoneMergeTarget: not null } )
			.Select( r => r.GameObject )
			.Where( o => o.Parent is { } p && p != renderer.GameObject
				&& (p.Name.StartsWith( "hold", StringComparison.OrdinalIgnoreCase ) || p.Name.Contains( "hand", StringComparison.OrdinalIgnoreCase )) );

	/// <summary>Takes another object of the scene as the item.</summary>
	public void UseItem( GameObject item )
	{
		if ( item?.GetComponent<ModelRenderer>() is not { Model: not null } renderer || renderer == Renderer )
		{
			Fail( "Select an object with a model, then press Use selected." );
			return;
		}
		if ( !_capture.Moves )
		{
			Fail( Still );
			return;
		}
		if ( item == _items[1 - Which] )
		{
			Fail( "The other hand has this one already. Select another object." );
			return;
		}
		var main = Frames?.Info.Main;
		if ( item != Item )
		{
			TakeBack();
			PhysicsBack( _bodies );
		}
		if ( Which == 1 )
		{
			// The first stays in the hand it is in.
			Document.Main ??= main;
			Document.Other ??= new();
		}
		_items[Which] = item;
		_prepared[Which] = null;
		Settings.Lies = _capture.LiesOf( _movie, Renderer, item );
		KeepItems();
		_capture.ReadHanger( _movie, item, Which );
		_ = Prepare();
	}

	/// <summary>The pending change was taken back: others have to show theirs again.</summary>
	public Action Restarted { get; set; }

	/// <summary>Finds the hand spots of the item the first time it is used.</summary>
	private async Task Prepare()
	{
		try
		{
			for ( var which = 0; which < 2; which++ )
			{
				if ( _items[which].IsValid() && _prepared[which] is null && !await PrepareItem( _items[which], which ) )
					return;
			}
			Write();
		}
		catch ( Exception e )
		{
			Broken( e );
		}
	}

	/// <summary>False when there is nothing to go on with.</summary>
	private async Task<bool> PrepareItem( GameObject item, int which )
	{
		var renderer = item.GetComponent<ModelRenderer>();
		var scale = HoldCapture.SizeOf( Renderer, item );
		var path = renderer.Model.ResourcePath ?? item.Name;
		var name = Path.GetFileNameWithoutExtension( path );
		// An object can be stretched one way only.
		var even = scale.x.AlmostEqual( scale.y, .0005f ) && scale.x.AlmostEqual( scale.z, .0005f );
		var size = even ? FormattableString.Invariant( $"{scale.x:0.###}" ) : FormattableString.Invariant( $"{scale.x:0.###},{scale.y:0.###},{scale.z:0.###}" );
		// Models in two folders can have one name, and one model two sizes.
		var id = Convert.ToHexString( SHA256.HashData( Encoding.UTF8.GetBytes( $"{path}|{size}" ) ) )[..6].ToLowerInvariant();
		var file = $"{Regex.Replace( name.ToLowerInvariant(), "[^a-z0-9_]+", "_" )}_{id}";
		var items = Path.Combine( Root, "items" );
		var prepared = Path.Combine( items, file + ".hold_item.json" );
		if ( !File.Exists( prepared ) )
		{
			Busy = true;
			Problem = null;
			Changes++;
			Directory.CreateDirectory( items );
			var shape = Path.Combine( items, file + ".glb" );
			string problem;
			try
			{
				HoldCapture.WriteShape( renderer.Model, scale, shape );
				problem = await HoldToolgun.Run( "hold", "item", shape, "--to", prepared, "--name", name );
			}
			catch ( Exception e ) when ( e is InvalidOperationException or IOException )
			{
				problem = e.Message;
			}
			if ( _items[which] != item )
			{
				// Another one was chosen meanwhile, and may wait for this.
				if ( _again )
				{
					Busy = false;
					_ = Fit();
				}
				return false;
			}
			Busy = false;
			if ( Over )
				return false;
			if ( problem is not null )
			{
				Fail( problem );
				return false;
			}
		}
		// Toolgun shows the item whole and learns here what of it can move.
		HoldJson.Write( Path.Combine( items, file + ".parts.json" ), new ItemParts { Parts = PartsOf( item ).Select( b => new ItemPart { Name = b.Name, At = HoldJson.Three( b.LocalTransform.Position * scale ) } ).ToArray() } );
		// Physics would pull it out of the hands while the movie plays, and a ragdoll the bones
		// it hangs from.
		foreach ( var body in item.GetComponents<Rigidbody>().Where( b => b.MotionEnabled ).ToArray() )
		{
			body.MotionEnabled = false;
			_bodies.Add( body );
		}
		foreach ( var ragdoll in Renderer.GameObject.GetComponents<ModelPhysics>().Where( p => p.Enabled ).ToArray() )
		{
			ragdoll.Enabled = false;
			_ragdolls.Add( ragdoll );
		}
		var off = _ragdolls.Select( _ => $"the ragdoll of {Renderer.GameObject.Name}" ).Concat( _bodies.Select( b => $"the physics of {b.GameObject.Name}" ) ).Distinct().ToArray();
		Note = off.Length == 0 ? null : $"Turned off, because it pulls the item away: {string.Join( ", ", off )}. Cancel turns it on again.";
		var settings = which == 1 ? Document.Other : Document;
		settings.Item = _prepared[which] = prepared;
		if ( _fresh )
			settings.Lies ??= _capture.LiesOf( _movie, Renderer, item );
		return true;
	}

	private static void PhysicsBack( List<Rigidbody> bodies )
	{
		foreach ( var body in bodies.Where( b => b.IsValid() ) )
			body.MotionEnabled = true;
		bodies.Clear();
	}

	/// <summary>
	/// The change was applied, cancelled or left behind. Unless it is in the movie now, the scene
	/// gets its physics back.
	/// </summary>
	public void End()
	{
		if ( _bodies.Count + _ragdolls.Count == 0 && _place.All( p => p is null ) || Applied() )
			return;
		PutBack();
		PhysicsBack( _bodies );
		foreach ( var ragdoll in _ragdolls.Where( r => r.IsValid() ) )
			ragdoll.Enabled = true;
		_ragdolls.Clear();
	}

	private void PutBack()
	{
		for ( var i = 0; i < 2; i++ )
		{
			if ( _place[i] is { } place && _items[i].IsValid() )
				_items[i].LocalTransform = place;
			_place[i] = null;
		}
		try
		{
			// Where it has a track of its own, that says where it is.
			_movie.ApplyFrame( _movie.Playhead );
		}
		catch ( MovieMakerChanged )
		{
		}
	}

	private bool Applied()
	{
		try
		{
			return Frames is not null && Renderer.IsValid() && _capture.Applied( _movie, Renderer, Frames );
		}
		catch ( MovieMakerChanged )
		{
			return false;
		}
	}

	/// <summary>Such as an object that was deleted meanwhile.</summary>
	private void Broken( Exception e )
	{
		if ( e is not MovieMakerChanged )
			Log.Warning( $"Hold item: {e}" );
		Fail( e is MovieMakerChanged ? e.Message : $"This did not work: {e.Message}" );
	}

	/// <summary>Saves the hands as they are set with the item, for every character that holds it.</summary>
	public async Task Keep()
	{
		if ( Busy || Frames is null )
			return;
		Busy = true;
		Changes++;
		_undo.Clear();
		_redo.Clear();
		var problem = await HoldToolgun.Run( "hold", "keep", Folder, "--item", Which == 1 ? "2" : "1" );
		Busy = false;
		if ( problem is not null )
			Fail( problem );
		Changes++;
	}

	private void Fail( string problem )
	{
		Busy = false;
		Problem = problem;
		Changes++;
	}

	/// <summary>The blocks shown: the ones set, or the ones Toolgun found.</summary>
	public IReadOnlyList<HoldBlock> Blocks => Settings.Blocks.Count > 0 ? Settings.Blocks : Found();

	private List<HoldBlock> Found() =>
		Info?.Blocks.Select( b => new HoldBlock { To = b.To, Kind = b.Kind, Rest = b.Rest, Ease = b.Ease, Sure = b.Sure } ).ToList() ?? new();

	/// <summary>The found blocks become the document's own once one of them is changed.</summary>
	public void OwnBlocks()
	{
		if ( Settings.Blocks.Count == 0 )
			Settings.Blocks = Found();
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
		var (revision, with) = (Document.Revision, Document.With);
		Document = JsonSerializer.Deserialize<HoldDocument>( from.Pop() );
		Document.Revision = revision;
		if ( Document.With != with )
		{
			(Document.With, with) = (with, Document.With);
			LetGo();
			Document.With = with;
		}
		KeepPrepared();
		_changed = 10f;
		Write();
	}

	/// <summary>Takes over what was changed in Toolgun's window.</summary>
	public void Watch()
	{
		if ( Busy || !_capture.Moves || !File.Exists( DocumentPath ) )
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
		if ( KeepPrepared() )
		{
			Write();
			return;
		}
		_saved = JsonSerializer.Serialize( Document );
		_ = Fit();
	}

	/// <summary>The scene says what the items are, whatever a document says. Whether that changed it.</summary>
	private bool KeepPrepared()
	{
		var changed = false;
		if ( _prepared[1] is not null && Document.Other is null )
		{
			// Taken away in Toolgun or by undo: it is not shown in the hand any more.
			TakeBack();
			_away = (_items[1], _prepared[1]);
			_items[1] = null;
			_prepared[1] = null;
			Which = 0;
			KeepItems();
		}
		else if ( _items[1] is null && Document.Other is not null )
		{
			// Back again by undo, if the scene still has it.
			if ( _away.Item.IsValid() && _away.Item != _items[0] )
			{
				(_items[1], _prepared[1]) = _away;
				_capture.ReadHanger( _movie, _items[1], 1 );
				KeepItems();
			}
			else
			{
				Document.Other = null;
				changed = true;
			}
		}
		foreach ( var (settings, prepared) in new[] { (Document, _prepared[0]), (Document.Other, _prepared[1]) } )
		{
			if ( settings is null || prepared is null || settings.Item == prepared )
				continue;
			settings.Item = prepared;
			changed = true;
		}
		return changed;
	}

	private async Task Fit()
	{
		try
		{
			await FitAll();
		}
		catch ( Exception e )
		{
			Broken( e );
		}
	}

	/// <summary>One at a time; what changes meanwhile is fitted after it.</summary>
	private async Task FitAll()
	{
		if ( CarriesFor is not null || _items[0] is null )
			return;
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
			if ( Over )
			{
				Busy = false;
				return;
			}
			if ( problem is null && HoldFrames.Read( Folder ) is { } frames )
			{
				Frames = frames;
				Show();
				ShowWith();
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

	/// <summary>
	/// A ragdoll that is off can leave its marks on the bones' objects. They then stay where they
	/// are while the character moves, with everything that hangs from them.
	/// </summary>
	private void FreeBones()
	{
		if ( Renderer.GameObject.GetComponents<ModelPhysics>( true ).Any( p => p.Enabled ) )
			return;
		foreach ( var bone in Renderer.Model.Bones.AllBones )
		{
			if ( Renderer.GetBoneObject( bone ) is { } o && o.Flags.Contains( GameObjectFlags.PhysicsBone ) )
				o.Flags &= ~(GameObjectFlags.PhysicsBone | GameObjectFlags.Absolute);
		}
	}

	/// <summary>The result as Movie Maker's pending change.</summary>
	public void Show()
	{
		if ( Frames is null )
			return;
		FreeBones();
		_shown.UnionWith( Frames.Bones );
		for ( var i = 0; i < 2; i++ )
		{
			if ( _items[i].IsValid() && Frames.Of( i ) is not null )
				_place[i] ??= _items[i].LocalTransform;
		}
		_movie.Show( _capture.Tracks( Frames, _shown, Renderer, _object, _component, _movie, _items, _shownParts ) );
	}

	/// <summary>The item's own axes in the scene, which adjustments are along: forward, left, up.</summary>
	public Transform ItemAxes => Renderer.WorldTransform.ToWorld( Frames.Axes( Math.Min( Frame, Frames.Frames - 1 ), Info is null ? 0 : Which ) );
}
