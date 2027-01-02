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
using Sandbox.MovieMaker.Properties;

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
	public Func<string, HoldCharacter> Others { get; init; }

	/// <summary>Whose item this one carries too, or null. Everything is set there.</summary>
	public HoldCharacter CarriesFor { get; private set; }

	/// <summary>Its own document says who carries with it.</summary>
	private bool _leads;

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
	private readonly List<Rigidbody>[] _bodies = { new(), new() };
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
				foreach ( var settings in new[] { Document, Document.Other } )
				{
					settings?.Blocks.Clear();
					settings?.Moments.Clear();
					settings?.Actions.Clear();
					settings?.Parts.Clear();
				}
				if ( JsonSerializer.Serialize( Document ) is var cleared && cleared != _saved )
				{
					_undo.Push( _saved );
					_saved = cleared;
				}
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
	}

	/// <summary>Fits what was read, once others can be found.</summary>
	public void Start()
	{
		if ( Problem is null )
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

	private static bool OnLeft( GameObject item ) => HoldBones.OnLeft( item?.Parent?.Name ?? "" );

	/// <summary>Works on the first or the second item. Without a second one the next chosen object becomes it.</summary>
	public void Choose( int which )
	{
		Which = which;
		Changes++;
	}

	/// <summary>Someone else takes the other end of the item; null for nobody.</summary>
	public void CarryWith( string id )
	{
		if ( CarriesFor is not null || Document.With == id || id is not null && (Others?.Invoke( id ) is not { } other || other == this) )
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
		_leads = false;
		other.CarriesFor = null;
		other.Frames = null;
		_movie.Restart();
		Restarted?.Invoke();
		_ = other.Alone( this );
	}

	/// <summary>By itself again: what it has set is as it was, and does not name who let it go.</summary>
	private async Task Alone( HoldCharacter from )
	{
		// What is being made for both is written into its folder too.
		while ( from.Busy )
			await Task.Delay( 30 );
		if ( CarriesFor is not null || Over )
			return;
		if ( HoldJson.Read<HoldDocument>( DocumentPath ) is { } own )
			Document = own;
		KeepPrepared();
		var named = Document.With == Path.GetFileName( from.Folder );
		if ( named )
			Document.With = null;
		// Who carries already, or with someone else, is not taken away from there.
		if ( With is { } next && (next._leads || next.CarriesFor is not null) )
			(Document.With, named) = (null, true);
		if ( _items[0] is null )
			Fail( ChooseFirst );
		else if ( named )
			Write();
		else
			await Fit();
	}

	private void ShowWith()
	{
		if ( With is not { } other || other.CarriesFor != this )
			return;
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
		if ( CarriesFor is not null || Document.Other is null )
			return;
		Which = 0;
		TakeOther();
		Document.Other = null;
		Save();
	}

	private void TakeOther()
	{
		TakeBack();
		PhysicsBack( 1 );
		_away = (_items[1], _prepared[1]);
		_items[1] = null;
		_prepared[1] = null;
		KeepItems();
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
	private static readonly Regex NoPart = new( "root|bip01|clavicle|arm_|hand|finger|hold_|muzzle|eject|camera|_ik|ik_|attach|twist", RegexOptions.IgnoreCase );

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
				&& HoldBones.Holds( p.Name ) );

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
		if ( CarriesFor is not null )
			return;
		if ( item == _items[1 - Which] )
		{
			Fail( "The other hand has this one already. Select another object." );
			return;
		}
		var main = Frames?.Info.Main;
		// Where it lies is read without the hands around it.
		TakeBack();
		if ( item != Item )
			PhysicsBack( Which );
		if ( Which == 1 )
		{
			// The first stays in the hand it is in.
			Document.Main ??= Document.Blocks.FirstOrDefault( b => b.Kind is "left" or "right" )?.Kind ?? main;
			Document.Other ??= new();
		}
		_items[Which] = item;
		_prepared[Which] = null;
		Settings.Lies = _lies[Which] = _capture.LiesOf( _movie, Renderer, item );
		KeepItems();
		_capture.ReadHanger( _movie, item, Which );
		_ = Prepare();
	}

	/// <summary>Where each item is before anyone takes it. The scene says it, as it says what they are.</summary>
	private readonly float[][] _lies = new float[2][];

	/// <summary>The pending change was taken back: others have to show theirs again.</summary>
	public Action Restarted { get; init; }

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
		PhysicsOff( item, which );
		foreach ( var ragdoll in Renderer.GameObject.GetComponents<ModelPhysics>().Where( p => p.Enabled ).ToArray() )
		{
			ragdoll.Enabled = false;
			_ragdolls.Add( ragdoll );
		}
		var off = _ragdolls.Select( _ => $"the ragdoll of {Renderer.GameObject.Name}" ).Concat( _bodies.SelectMany( b => b ).Select( b => $"the physics of {b.GameObject.Name}" ) ).Distinct().ToArray();
		Note = off.Length == 0 ? null : $"Turned off, because it pulls the item away: {string.Join( ", ", off )}. Cancel turns it on again.";
		var settings = which == 1 ? Document.Other : Document;
		settings.Item = _prepared[which] = prepared;
		// It or the character can have been moved in the scene since.
		if ( _fresh && Frames is null && _capture.LiesOf( _movie, Renderer, item ) is var lies && !IsHeld( lies, settings, which ) )
			settings.Lies = lies;
		_lies[which] = settings.Lies;
		return true;
	}

	/// <summary>Where a result that was applied before puts it says nothing about where it lies.</summary>
	private bool IsHeld( float[] lies, HoldSettings settings, int which ) =>
		lies is not null && settings.Lies is not null && HoldFrames.Read( Folder ) is { Frames: > 0 } old && old.Of( which ) is not null && Same( lies, HoldCapture.Floats( old.Item( 0, which ) ) );

	/// <summary>Toolgun rounds what it reads, and a turn has two ways to be written.</summary>
	private static bool Same( float[] a, float[] b )
	{
		if ( a is not { Length: 7 } || b is not { Length: 7 } )
			return a is null && b is null;
		var (x, y) = (new Rotation( a[3], a[4], a[5], a[6] ), new Rotation( b[3], b[4], b[5], b[6] ));
		return new Vector3( a[0], a[1], a[2] ).Distance( new Vector3( b[0], b[1], b[2] ) ) < .01f && MathF.Abs( x.x * y.x + x.y * y.y + x.z * y.z + x.w * y.w ) > .99999f;
	}

	private void PhysicsOff( GameObject item, int which )
	{
		foreach ( var body in item.GetComponents<Rigidbody>().Where( b => b.MotionEnabled ).ToArray() )
		{
			body.MotionEnabled = false;
			_bodies[which].Add( body );
		}
	}

	private void PhysicsBack( int which )
	{
		foreach ( var body in _bodies[which].Where( b => b.IsValid() ) )
			body.MotionEnabled = true;
		_bodies[which].Clear();
	}

	/// <summary>
	/// The change was applied, cancelled or left behind. Unless it is in the movie now, the scene
	/// gets its physics back.
	/// </summary>
	public void End()
	{
		if ( _bodies.Sum( b => b.Count ) + _ragdolls.Count == 0 && _place.All( p => p is null ) || Applied() )
			return;
		PutBack();
		PhysicsBack( 0 );
		PhysicsBack( 1 );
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
			// Its parts have no track any more that would say where they are.
			if ( _shownParts[i].Count > 0 && _items[i].IsValid() && _items[i].GetComponent<SkinnedModelRenderer>() is { } parts )
				Renderer.Scene.GetSystem<MovieBoneAnimatorSystem>()?.ClearBones( parts );
			_shownParts[i].Clear();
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
	public async Task<bool> Keep()
	{
		if ( Busy || Frames is null || Document.With is not null || CarriesFor is not null )
			return false;
		Busy = _keeping = true;
		Changes++;
		var problem = await HoldToolgun.Run( "hold", "keep", Folder, "--item", Which == 1 ? "2" : "1" );
		Busy = _keeping = false;
		if ( problem is not null )
			Fail( problem );
		else
			// The hands are in the item's file now and not in the document.
			Watch();
		if ( _again && !Busy )
			_ = Fit();
		Changes++;
		return problem is null;
	}

	private bool _keeping;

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
		// Everything is read again in a moment, or set at the other end.
		if ( _keeping || CarriesFor is not null )
			return;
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
		if ( from.Count == 0 || _keeping || CarriesFor is not null )
			return;
		to.Push( _saved );
		var next = JsonSerializer.Deserialize<HoldDocument>( from.Pop() );
		next.Revision = Document.Revision;
		Take( next );
		KeepPrepared();
		_changed = 10f;
		Write();
	}

	/// <summary>Another document from now on; who does not carry with it any more is let go.</summary>
	private void Take( HoldDocument next )
	{
		if ( next.With != Document.With )
			LetGo();
		Document = next;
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
		// With the hands kept in the item's file, going back would add them once more.
		if ( document.Kept != Document.Kept )
			_undo.Clear();
		else
			_undo.Push( _saved );
		_redo.Clear();
		_changed = 10f;
		Take( document );
		if ( KeepPrepared() )
		{
			Write();
			return;
		}
		_saved = JsonSerializer.Serialize( Document );
		_ = Fit();
	}

	/// <summary>The same, and whether what is set there is what is shown here by now.</summary>
	public bool TakeOver()
	{
		Watch();
		return !Busy && (!_capture.Moves || !File.Exists( DocumentPath ) || File.GetLastWriteTimeUtc( DocumentPath ) == _seen);
	}

	/// <summary>The scene says what the items are, whatever a document says. Whether that changed it.</summary>
	private bool KeepPrepared()
	{
		var changed = false;
		if ( _items[1] is not null && Document.Other is null )
		{
			// Taken away in Toolgun or by undo: it is not shown in the hand any more.
			TakeOther();
			Which = 0;
		}
		else if ( _items[1] is null && Document.Other is not null )
		{
			// Back again by undo, if the scene still has it.
			if ( _away.Item.IsValid() && _away.Item != _items[0] )
			{
				(_items[1], _prepared[1]) = _away;
				_capture.ReadHanger( _movie, _items[1], 1 );
				KeepItems();
				// Taken away before it was ready, it is made ready now.
				if ( _prepared[1] is null )
					_ = Prepare();
				else
					PhysicsOff( _items[1], 1 );
			}
			else
			{
				Document.Other = null;
				changed = true;
			}
		}
		for ( var i = 0; i < 2; i++ )
		{
			if ( (i == 0 ? Document : Document.Other) is not { } settings || _prepared[i] is not { } prepared )
				continue;
			if ( settings.Item == prepared && Same( settings.Lies, _lies[i] ) )
				continue;
			(settings.Item, settings.Lies) = (prepared, _lies[i]);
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
		_leads = Document.With is not null && CarriesFor is null;
		if ( _leads && With is { _leads: true } first && first.Document.With == Path.GetFileName( Folder ) )
		{
			// Each says the other: who was opened first has the item.
			_leads = false;
			CarriesFor = first;
			Changes++;
		}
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
			if ( Document.With is not null )
			{
				if ( With is not { } other || other == this )
				{
					Fail( "Who carries it too is not in this movie any more. Press Carried with and choose Nobody or someone else." );
					return;
				}
				if ( other.CarriesFor != this )
				{
					// What it did for itself, or with a third one, is over.
					other.LetGo();
					other.CarriesFor = this;
					while ( other.Busy )
						await Task.Delay( 30 );
					if ( other.CarriesFor != this )
						continue;
					other.TakeBack();
				}
			}
			var problem = await HoldToolgun.Run( "hold", "fit", Folder );
			if ( Over || CarriesFor is not null )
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
		// With the end of someone else's item in its hands, what it has itself stays as it is.
		var items = CarriesFor is null ? _items : new GameObject[2];
		for ( var i = 0; i < 2; i++ )
		{
			if ( items[i].IsValid() && Frames.Of( i ) is not null )
				_place[i] ??= items[i].LocalTransform;
		}
		_movie.Show( _capture.Tracks( Frames, _shown, Renderer, _object, _component, _movie, items, _shownParts ) );
	}

	/// <summary>The item's own axes in the scene, which adjustments are along: forward, left, up.</summary>
	public Transform ItemAxes => Renderer.WorldTransform.ToWorld( Frames.Axes( Math.Min( Frame, Frames.Frames - 1 ), Info is null ? 0 : Which ) );
}
