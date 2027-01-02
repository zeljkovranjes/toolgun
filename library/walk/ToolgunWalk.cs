// Written by Toolgun's Walk. Exporting again replaces this file.
using System;
using System.Collections.Generic;

namespace Sandbox;

/// <summary>
/// How a model walks, made by Toolgun: its legs and the same steps its walk clip has, at every speed. Places are
/// inches ahead, left and up of Origin; turns are degrees about ahead, left and up.
/// </summary>
[AssetType( Name = "Walk", Extension = "walk", Category = "Toolgun" )]
public sealed class ToolgunWalkSet : GameResource
{
	/// <summary>The speed its legs are made for, inches a second.</summary>
	[Property] public float Speed { get; set; }

	/// <summary>How high the legs carry the body.</summary>
	[Property] public float Height { get; set; } = 1;

	[Property] public Vector3 Origin { get; set; }
	[Property] public Vector3 Ahead { get; set; } = Vector3.Forward;

	/// <summary>The middle of its weight.</summary>
	[Property] public Vector3 Center { get; set; }

	/// <summary>How much it leans into a curve.</summary>
	[Property] public float Bank { get; set; }

	/// <summary>What the neck keeps at its height when the body goes lower, from where the neck begins.</summary>
	[Property] public List<Vector3> Neck { get; set; } = new();
	/// <summary>It hangs to the ground, and the head turns with it.</summary>
	[Property] public bool Hangs { get; set; }
	/// <summary>It is turned up to the back, not to the front.</summary>
	[Property] public bool Back { get; set; }

	[Property] public string Hips { get; set; }
	[Property] public List<ToolgunWalkTrunk> Trunk { get; set; } = new();
	[Property] public List<ToolgunWalkArm> Arms { get; set; } = new();
	[Property] public List<ToolgunWalkTail> Tails { get; set; } = new();

	/// <summary>The bones that stand otherwise than in the model's own pose, as arms that hang down.</summary>
	[Property] public List<ToolgunWalkStand> Stand { get; set; } = new();

	[Property] public List<ToolgunWalkLeg> Legs { get; set; } = new();

	/// <summary>The way of a foot through the air, in even steps: its share of the way, and of the height.</summary>
	[Property] public List<float> Along { get; set; } = new();
	[Property] public List<float> High { get; set; } = new();

	/// <summary>How a foot is tipped as it stands and in the air, in even steps.</summary>
	[Property] public List<float> StandPush { get; set; } = new();
	[Property] public List<float> StandStrike { get; set; } = new();
	[Property] public List<float> AirPush { get; set; } = new();
	[Property] public List<float> AirStrike { get; set; } = new();
	[Property] public List<float> AirHang { get; set; } = new();
	[Property] public List<float> AirFlat { get; set; } = new();

	[Property] public List<ToolgunWalkPace> Paces { get; set; } = new();
}

public sealed class ToolgunWalkTrunk
{
	[Property] public string Bone { get; set; }
	/// <summary>From the hips, 0, to the chest, 1.</summary>
	[Property] public float Along { get; set; }
	/// <summary>How much it stays level, as a head does.</summary>
	[Property] public float Steady { get; set; }
}

public sealed class ToolgunWalkArm
{
	[Property] public string Upper { get; set; }
	[Property] public string Lower { get; set; }
	[Property] public bool Left { get; set; }
}

public sealed class ToolgunWalkTail
{
	[Property] public List<string> Bones { get; set; } = new();
}

public sealed class ToolgunWalkStand
{
	[Property] public string Bone { get; set; }
	/// <summary>In the model's space, from its own pose.</summary>
	[Property] public Rotation Turn { get; set; }
}

public sealed class ToolgunWalkLeg
{
	[Property] public string Name { get; set; }
	/// <summary>From where it joins the body to the bone that is held over the ground.</summary>
	[Property] public List<string> Bones { get; set; } = new();
	/// <summary>The bone that stays flat as the heel rises.</summary>
	[Property] public string Toe { get; set; }
	[Property] public bool Left { get; set; }
	[Property] public bool Front { get; set; }
	/// <summary>How much the foot rolls from heel to ball, and how far it can before its toes or heel go into the ground.</summary>
	[Property] public float Roll { get; set; }
	[Property] public float Push { get; set; }
	[Property] public float Strike { get; set; }
	[Property] public float Length { get; set; }
	/// <summary>The middle of its sole at rest; the sole's ends and the held bone from there.</summary>
	[Property] public Vector3 Home { get; set; }
	[Property] public Vector3 Heel { get; set; }
	[Property] public Vector3 Ball { get; set; }
	[Property] public Vector3 Held { get; set; }
	/// <summary>Which way it folds when it is straight.</summary>
	[Property] public Vector3 Pole { get; set; }
}

public sealed class ToolgunWalkPace
{
	[Property] public string Gait { get; set; }
	[Property] public float Speed { get; set; }
	/// <summary>Seconds.</summary>
	[Property] public float Cycle { get; set; }
	/// <summary>The share of a cycle a foot stands.</summary>
	[Property] public float Duty { get; set; }
	/// <summary>When in the cycle each leg comes down.</summary>
	[Property] public List<float> Offsets { get; set; } = new();
	[Property] public float Lift { get; set; }
	[Property] public float Strike { get; set; }
	[Property] public float Push { get; set; }
	[Property] public float Hang { get; set; }
	[Property] public float Crouch { get; set; }
	[Property] public float Lean { get; set; }
	[Property] public float Swing { get; set; }
	[Property] public float Elbow { get; set; }
	[Property] public float Tail { get; set; }
	[Property] public Vector3 Shift { get; set; }
	/// <summary>How the body goes and turns: the cosine and the sine of each of its waves.</summary>
	[Property] public List<Vector3> Move { get; set; } = new();
	[Property] public List<Vector3> HipTurn { get; set; } = new();
	[Property] public List<Vector3> ChestTurn { get; set; } = new();
}

/// <summary>
/// Makes a model walk by itself as its object moves: each foot is put on the ground that is there and stays until
/// its next step, on slopes, stairs and moving platforms. Only for show: every machine works it out from where the
/// object is, and nothing is sent. Works with an animation graph, a sequence or neither.
/// </summary>
[Title( "Walk" ), Category( "Toolgun" ), Icon( "directions_walk" )]
public sealed class ToolgunWalk : Component
{
	/// <summary>The .walk file Toolgun wrote beside the model.</summary>
	[Property] public ToolgunWalkSet Walk { get; set; }

	/// <summary>The model's renderer; the first one with a skeleton when empty.</summary>
	[Property] public SkinnedModelRenderer Body { get; set; }

	/// <summary>1: all of the walk is made here. 0: the animation plays and its feet are only put on the ground.</summary>
	[Property, Range( 0, 1 )] public float Procedural { get; set; } = 1;

	[Property, Group( "Steps" ), Range( 0, 3 )] public float StepHeight { get; set; } = 1;
	/// <summary>Longer and fewer steps, or shorter and more.</summary>
	[Property, Group( "Steps" ), Range( 0.5f, 1.2f )] public float Stride { get; set; } = 1;
	/// <summary>Ground so much higher or lower is stepped on, as a share of the legs' height.</summary>
	[Property, Group( "Steps" ), Range( 0.1f, 1 )] public float Reach { get; set; } = 0.6f;
	/// <summary>What has one of these tags is not stood on.</summary>
	[Property, Group( "Steps" )] public TagSet Ignore { get; set; } = new();
	/// <summary>
	/// The creature's own object, which is not stood on, nor is anything in it. When empty: the one above this that moves
	/// it (a player or character controller, an agent), else its prefab or physics body, else what holds this and the
	/// renderer.
	/// </summary>
	[Property, Group( "Steps" )] public GameObject Self { get; set; }

	[Property, Group( "Body" ), Range( 0, 3 )] public float Bob { get; set; } = 1;
	[Property, Group( "Body" ), Range( -3, 3 )] public float Lean { get; set; } = 1;
	/// <summary>How far a body on three legs or more tilts with the ground.</summary>
	[Property, Group( "Body" ), Range( 0, 1 )] public float Tilt { get; set; } = 0.8f;
	/// <summary>Seconds the body takes to follow the ground.</summary>
	[Property, Group( "Body" ), Range( 0.02f, 0.5f )] public float Settle { get; set; } = 0.12f;

	/// <summary>Beyond this the ground is taken for level: no traces. Inches.</summary>
	[Property, Group( "Distance" ), Range( 0, 10000 )] public float FeelWithin { get; set; } = 1500;
	/// <summary>Beyond this, and out of view, nothing is done.</summary>
	[Property, Group( "Distance" ), Range( 0, 50000 )] public float WalkWithin { get; set; } = 6000;

	/// <summary>A foot came down: its leg, the place and what it is on (null far away). For sounds and dust.</summary>
	public Action<ToolgunWalkLeg, Vector3, Surface> FootDown { get; set; }

	private enum Stage { Stands, Steps, Hangs }

	// A foot: where the middle of its sole is, which way it faces (ahead, left and up of it) and what it is on.
	private struct Foot
	{
		public Stage Stage;
		public Vector3 At, From, Land;
		public Rotation Facing, FromFacing, LandFacing;
		public GameObject On;
		public Transform OnWas;
		public Surface Surface;
		public float Since, Takes, Peak, Tip, Flat;
		public bool Stepped;
	}

	// A leg as the model has it: bones by number.
	private struct Limb
	{
		public ToolgunWalkLeg Leg;
		public int[] Chain, After;
		public float[] Lengths;
		public float Total;
		public int Toe;
		public Rotation HeldRest, ToeRest;
		public Vector3 Goal;
		public Rotation GoalTurn;
	}

	// What repeats with the steps: how the trunk turns and goes, and the leg of each side, which the arm of the other goes with.
	private struct Sway
	{
		public Vector3 Hips, Chest, Move;
		public float Left, Right;

		public readonly Sway More( in Sway other, float times ) => new() { Hips = Hips + other.Hips * times, Chest = Chest + other.Chest * times, Move = Move + other.Move * times, Left = Left + other.Left * times, Right = Right + other.Right * times };
		public readonly Sway Less( in Sway other ) => More( other, -1 );
	}

	private Sway _sway, _left;

	private enum Part : byte { None, Trunk, Upper, Lower, Tail }

	private ToolgunWalkSet _made;
	private Model _model;
	private bool _ready;
	// Parents first. A foot that hangs on the model's root hangs on its leg here.
	private int[] _parents, _order;
	private Transform[] _bind, _local, _still, _pose;
	private Part[] _part;
	private int[] _partOf;
	private (float Share, int Late)[] _tail;
	private Limb[] _limbs;
	private Foot[] _feet;
	private int _hips;
	private Rotation _face;
	private float[] _along, _high, _standPush, _standStrike, _airPush, _airStrike, _airHang, _airFlat;
	private const int MostJoints = 16;
	private readonly Vector3[] _before = new Vector3[MostJoints], _way = new Vector3[MostJoints];
	private SceneTrace _trace;
	// What the trace was made for.
	private GameObject _self, _parent, _root;

	// What is worn on the model, and the objects that hang on its bones and attachments: looked for now and then, as
	// they come and go.
	private const float LookEvery = 0.2f;
	private readonly List<SkinnedModelRenderer> _worn = new();
	private readonly List<Hung> _hung = new();
	private int _children;
	private float _look;

	// An object the engine put where the animation has its bone, with something of the game's on it.
	private struct Hung
	{
		public GameObject Object;
		public int Bone;
		public Transform Local;
	}

	// How it goes now: two paces and how far from one to the other.
	private ToolgunWalkPace _slow, _fast;
	private int[] _fewest;
	private float _between;
	private string _gait;

	private bool _known, _went, _jumped;
	private Transform _rootWas;
	private GameObject _on;
	private Transform _onWas;
	private Vector3 _goes;
	private float _spin, _phase, _wag, _hurry, _going, _along_, _level, _levelWas, _drop, _slopeAhead, _slopeLeft, _air;

	protected override void OnEnabled()
	{
		_known = false;
		ToolgunWalkSystem.Get( Scene )?.All.Add( this );
	}

	protected override void OnDisabled() => ToolgunWalkSystem.Get( Scene )?.All.Remove( this );

	/// <summary>Reads the model again, as after Ignore changed. What it wears and holds is found by itself.</summary>
	public void Refresh() => _made = null;

	/// <summary>Puts every foot under the body at once. Done by itself when the object jumps to another place.</summary>
	public void PlaceFeet() => _known = false;

	private bool Ready()
	{
		if ( !Body.IsValid() )
			Body = GetComponentInChildren<SkinnedModelRenderer>( true );
		if ( !Body.IsValid() || Walk is null || Body.Model is null ) return false;
		if ( Walk == _made && Body.Model == _model ) return _ready;
		(_made, _model, _known) = (Walk, Body.Model, false);
		_ready = Read( out var lacks );
		if ( !_ready ) Log.Warning( $"Walk: {Walk.ResourceName} is not for {_model.Name}: {lacks}" );
		return _ready;
	}

	private bool Read( out string lacks )
	{
		var bones = _model.Bones.AllBones;
		var count = bones.Count;
		lacks = "it has no legs";
		if ( Walk.Legs.Count == 0 || Walk.Paces.Count == 0 ) return false;

		int Find( string name ) => string.IsNullOrEmpty( name ) ? -1 : _model.Bones.GetBone( name )?.Index ?? -1;

		_parents = new int[count];
		(_bind, _local, _still, _pose) = (new Transform[count], new Transform[count], new Transform[count], new Transform[count]);
		(_part, _partOf, _tail) = (new Part[count], new int[count], new (float, int)[count]);
		// The pose it stands in, bone by bone from its parent.
		var turns = new Dictionary<int, Rotation>();
		foreach ( var stand in Walk.Stand )
			if ( Find( stand.Bone ) is var at and >= 0 ) turns[at] = stand.Turn;
		var stands = new Transform[count];
		for ( var i = 0; i < count; i++ )
		{
			var parent = _parents[i] = bones[i].Parent?.Index ?? -1;
			var own = bones[i].LocalTransform;
			stands[i] = parent < 0 ? own : stands[parent].ToWorld( bones[parent].LocalTransform.ToLocal( own ) );
			if ( turns.TryGetValue( i, out var turn ) ) stands[i].Rotation = turn * own.Rotation;
		}
		foreach ( var leg in Walk.Legs )
			for ( var k = 1; k < leg.Bones.Count; k++ )
				if ( Find( leg.Bones[k] ) is var at and >= 0 ) _parents[at] = Find( leg.Bones[k - 1] );
		_order = new int[count];
		var placed = new bool[count];
		for ( var done = 0; done < count; )
			for ( var i = 0; i < count; i++ )
				if ( !placed[i] && (_parents[i] < 0 || placed[_parents[i]]) ) (placed[i], _order[done++]) = (true, i);
		for ( var i = 0; i < count; i++ )
			_bind[i] = _parents[i] < 0 ? stands[i] : stands[_parents[i]].ToLocal( stands[i] );

		_hips = Find( Walk.Hips );
		lacks = $"it has no bone {Walk.Hips}";
		if ( _hips < 0 ) return false;
		for ( var i = 0; i < Walk.Trunk.Count; i++ )
			if ( Find( Walk.Trunk[i].Bone ) is var at and >= 0 ) (_part[at], _partOf[at]) = (Part.Trunk, i);
		for ( var i = 0; i < Walk.Arms.Count; i++ )
		{
			if ( Find( Walk.Arms[i].Upper ) is var upper and >= 0 ) (_part[upper], _partOf[upper]) = (Part.Upper, i);
			if ( Find( Walk.Arms[i].Lower ) is var lower and >= 0 ) (_part[lower], _partOf[lower]) = (Part.Lower, i);
		}
		foreach ( var tail in Walk.Tails )
			for ( var k = 0; k < tail.Bones.Count; k++ )
				if ( Find( tail.Bones[k] ) is var at and >= 0 )
					(_part[at], _tail[at]) = (Part.Tail, ((k + 1f) / tail.Bones.Count / Math.Min( tail.Bones.Count, 4 ), k));

		_face = Rotation.LookAt( Walk.Ahead );
		_limbs = new Limb[Walk.Legs.Count];
		_feet = new Foot[Walk.Legs.Count];
		for ( var l = 0; l < _limbs.Length; l++ )
		{
			var leg = Walk.Legs[l];
			ref var limb = ref _limbs[l];
			limb.Leg = leg;
			limb.Chain = new int[leg.Bones.Count];
			limb.Lengths = new float[leg.Bones.Count];
			for ( var k = 0; k < limb.Chain.Length; k++ )
			{
				limb.Chain[k] = Find( leg.Bones[k] );
				lacks = $"it has no bone {leg.Bones[k]}";
				if ( limb.Chain[k] < 0 || limb.Chain.Length > MostJoints ) return false;
				if ( k == 0 ) continue;
				limb.Lengths[k - 1] = stands[limb.Chain[k]].Position.Distance( stands[limb.Chain[k - 1]].Position );
				limb.Total += limb.Lengths[k - 1];
			}
			limb.Toe = Find( leg.Toe );
			limb.HeldRest = stands[limb.Chain[^1]].Rotation;
			if ( limb.Toe >= 0 ) limb.ToeRest = stands[limb.Toe].Rotation;
			// What hangs on the leg and is no part of it goes along.
			var after = new List<int>();
			foreach ( var i in _order )
				if ( Array.IndexOf( limb.Chain, i ) < 0 && (Array.IndexOf( limb.Chain, _parents[i] ) >= 0 || after.Contains( _parents[i] )) ) after.Add( i );
			limb.After = after.ToArray();
		}

		(_along, _high, _standPush, _standStrike) = (Walk.Along.ToArray(), Walk.High.ToArray(), Walk.StandPush.ToArray(), Walk.StandStrike.ToArray());
		(_airPush, _airStrike, _airHang, _airFlat) = (Walk.AirPush.ToArray(), Walk.AirStrike.ToArray(), Walk.AirHang.ToArray(), Walk.AirFlat.ToArray());

		// How many stand at least in each pace: a foot waits for another to come down.
		_fewest = new int[Walk.Paces.Count];
		for ( var i = 0; i < _fewest.Length; i++ )
		{
			_fewest[i] = _feet.Length;
			for ( var k = 0; k < 96; k++ )
			{
				var down = 0;
				foreach ( var offset in Walk.Paces[i].Offsets ) down += Turn( k / 96f - offset ) < Walk.Paces[i].Duty ? 1 : 0;
				_fewest[i] = Math.Min( _fewest[i], down );
			}
		}
		_gait = Walk.Paces[0].Gait;
		(_slow, _fast, _between) = (Walk.Paces[0], Walk.Paces[0], 0);

		_look = 0;
		_root = null;
		return true;
	}

	// Traces go by what is the creature itself, which is another once it has another parent.
	private void Trace()
	{
		if ( _root.IsValid() && GameObject.Root == _root && GameObject.Parent == _parent && Self == _self ) return;
		(_root, _parent, _self) = (GameObject.Root, GameObject.Parent, Self);
		_trace = Scene.Trace.IgnoreGameObjectHierarchy( Own() ).WithoutTags( Ignore );
	}

	private GameObject Own()
	{
		if ( Self.IsValid() ) return Self;
		for ( var on = GameObject; on.IsValid() && on != Scene; on = on.Parent )
			if ( on.GetComponent<PlayerController>( true ).IsValid() || on.GetComponent<CharacterController>( true ).IsValid() || on.GetComponent<NavMeshAgent>( true ).IsValid() ) return on;
		for ( var on = GameObject; on.IsValid() && on != Scene; on = on.Parent )
			if ( on.IsPrefabInstanceRoot || on.GetComponent<Rigidbody>( true ).IsValid() ) return on;
		var both = GameObject;
		while ( both.Parent.IsValid() && both.Parent != Scene && both != Body.GameObject && !both.IsDescendant( Body.GameObject ) ) both = both.Parent;
		return both;
	}

	private void Look()
	{
		var on = Body.GameObject;
		if ( Time.Now < _look && Time.Now > _look - 2 * LookEvery && on.Children.Count == _children ) return;
		// Not all of a crowd on the same frame.
		_look = Time.Now + LookEvery * Game.Random.Float( 0.75f, 1.25f );
		_children = on.Children.Count;
		_worn.Clear();
		_hung.Clear();
		Worn( on );
		// Parents first, so that what hangs on a hand is set after what hangs on its arm.
		foreach ( var i in _order )
			if ( Body.GetBoneObject( i ) is var bone && Carries( bone ) ) _hung.Add( new Hung { Object = bone, Bone = i, Local = global::Transform.Zero } );
		var attachments = _model.Attachments.All;
		for ( var i = 0; i < attachments.Count; i++ )
			if ( attachments[i].Bone is { } at && Body.GetAttachmentObject( attachments[i] ) is var hook && Carries( hook ) ) _hung.Add( new Hung { Object = hook, Bone = at.Index, Local = attachments[i].LocalTransform } );
	}

	private void Worn( GameObject on )
	{
		for ( var i = 0; i < on.Children.Count; i++ )
		{
			var child = on.Children[i];
			if ( !child.IsValid() || child.Flags.Contains( GameObjectFlags.Bone ) ) continue;
			var other = child.GetComponent<SkinnedModelRenderer>( true );
			if ( other.IsValid() && other.BoneMergeTarget == Body ) _worn.Add( other );
			Worn( child );
		}
	}

	// Whether anything but more bones is on a bone's object. One that physics or the game moves is left to them.
	private static bool Carries( GameObject on )
	{
		if ( !on.IsValid() || (on.Flags & (GameObjectFlags.ProceduralBone | GameObjectFlags.PhysicsBone | GameObjectFlags.Absolute)) != 0 ) return false;
		if ( on.Components.Count > 0 ) return true;
		for ( var i = 0; i < on.Children.Count; i++ )
			if ( on.Children[i].IsValid() && !on.Children[i].Flags.Contains( GameObjectFlags.Bone ) ) return true;
		return false;
	}

	private static float Turn( float x ) => x - MathF.Floor( x );

	private static float Key( float[] keys, float at )
	{
		var x = Math.Clamp( at, 0, 1 ) * (keys.Length - 1);
		var i = Math.Min( (int)x, keys.Length - 2 );
		return keys[i] + (keys[i + 1] - keys[i]) * (x - i);
	}

	// How much of the way to something is gone after dt, for one that takes so many seconds.
	private static float Toward( float dt, float seconds ) => 1 - MathF.Exp( -dt / seconds );

	private float Mix( float slow, float fast ) => slow + (fast - slow) * _between;

	private Vector3 Wave( List<Vector3> slow, List<Vector3> fast )
	{
		var sum = Vector3.Zero;
		for ( var k = 0; k + 1 < slow.Count; k += 2 )
		{
			var (sin, cos) = MathF.SinCos( 2 * MathF.PI * (k / 2 + 1) * _phase );
			sum += (slow[k] + (fast[k] - slow[k]) * _between) * cos + (slow[k + 1] + (fast[k + 1] - slow[k + 1]) * _between) * sin;
		}
		return sum;
	}

	// The pace for a speed of the model at its own size. A gait is kept a little past its end, so that a speed
	// between two does not change them all the time.
	private void Choose( float speed )
	{
		var paces = Walk.Paces;
		var first = 0;
		while ( first < paces.Count && paces[first].Gait != _gait ) first++;
		var last = first;
		while ( last + 1 < paces.Count && paces[last + 1].Gait == _gait ) last++;
		if ( speed > paces[last].Speed * 1.04f && last + 1 < paces.Count ) ChangeTo( last + 1, ref first, ref last );
		else if ( speed < paces[first].Speed * 0.92f && first > 0 ) ChangeTo( first - 1, ref first, ref last );
		var at = first;
		while ( at + 1 < last && paces[at + 1].Speed < speed ) at++;
		(_slow, _fast) = (paces[at], paces[Math.Min( at + 1, last )]);
		_between = _fast.Speed > _slow.Speed ? Math.Clamp( (speed - _slow.Speed) / (_fast.Speed - _slow.Speed), 0, 1 ) : 0;
		Fewest = _fewest[at];
	}

	private int Fewest { get; set; }

	private void ChangeTo( int pace, ref int first, ref int last )
	{
		var paces = Walk.Paces;
		_gait = paces[pace].Gait;
		for ( first = pace; first > 0 && paces[first - 1].Gait == _gait; ) first--;
		for ( last = pace; last + 1 < paces.Count && paces[last + 1].Gait == _gait; ) last++;
		// Goes on where most feet already are at what they do.
		var (best, most) = (_phase, -1);
		for ( var k = 0; k < 32; k++ )
		{
			var same = 0;
			for ( var i = 0; i < _feet.Length; i++ )
				if ( Turn( k / 32f - paces[pace].Offsets[i] ) < paces[pace].Duty == (_feet[i].Stage == Stage.Stands) ) same++;
			if ( same > most ) (best, most) = (k / 32f, same);
		}
		_phase = best;
		_jumped = true;
	}

	/// <summary>Works out this frame. Called after the animation has posed the bones.</summary>
	internal void Step( float far, bool seen )
	{
		if ( !Ready() ) return;
		var model = Body.SceneModel;
		if ( !model.IsValid() ) return;
		if ( !seen || far > WalkWithin )
		{
			_known = false;
			return;
		}
		Trace();
		Look();
		var root = model.Transform;
		var size = root.UniformScale;
		var dt = Time.Delta;
		var up = root.Rotation.Up;
		var feels = far <= FeelWithin;
		var height = Walk.Height * size;
		// Ahead, left and up of the walk, in the world.
		var frame = new Transform( root.PointToWorld( Walk.Origin ), root.Rotation * _face, size );

		// What it stands on carries it: only what it does over that is walking.
		var carried = Carried( _on, ref _onWas );
		if ( _known )
		{
			var was = carried.ToWorld( _rootWas );
			var moved = root.Position - was.Position;
			if ( moved.Length > 3 * height ) _known = false;
			else if ( dt > 0 )
			{
				var goes = moved / dt;
				_air += (goes.Dot( up ) - _air) * Toward( dt, 0.05f );
				_goes += (goes - up * goes.Dot( up ) - _goes) * Toward( dt, 0.07f );
				var ahead = root.Rotation * _face * Vector3.Forward;
				var before = was.Rotation * _face * Vector3.Forward;
				var left = frame.Rotation * Vector3.Left;
				var spin = -MathF.Atan2( before.Dot( left ), before.Dot( ahead ) ) * (180 / MathF.PI) / dt;
				_spin += (spin - _spin) * Toward( dt, 0.07f );
				// Lifted by a platform the body keeps its height over it; lifted by a stair it takes its time.
				_level += (was.Position - _rootWas.Position).Dot( up );
			}
		}
		_rootWas = root;
		if ( !_known ) Begin( frame, root, up );

		// A model twice the size walks as the same model at a lower speed does.
		var pace = MathF.Sqrt( size );
		var round = 0f;
		foreach ( var limb in _limbs ) round += limb.Leg.Home.WithZ( 0 ).Length * size / _limbs.Length;
		var flat = _goes.Length;
		var speed = MathF.Max( flat, MathF.Abs( _spin ) * (MathF.PI / 180) * round );
		Choose( speed / pace );
		var least = Walk.Paces[0].Speed * pace;
		var going = Math.Clamp( speed / least, 0, 1 );
		var goesOn = speed > 0.3f * least;
		_going += ((goesOn ? going : 0) - _going) * Toward( dt, goesOn ? 0.12f : 0.2f );
		_along_ += ((flat > 0.01f ? _goes.Dot( frame.Rotation * Vector3.Forward ) / MathF.Max( flat, least ) : 0) - _along_) * Toward( dt, 0.1f );
		var top = Walk.Paces[^1].Speed * pace;
		var cycle = Mix( _slow.Cycle, _fast.Cycle ) * pace * Stride * (speed > top ? top / speed : 1);
		var hurry = 0f;
		if ( goesOn )
		{
			// Starting off, the first foot goes at once.
			if ( !_went && _going < 0.3f ) Start( frame, up );
			hurry = Hurry( frame, up, cycle );
		}
		_hurry += (hurry - _hurry) * Toward( dt, 0.06f );
		var passes = dt / cycle * (1 + _hurry);
		if ( goesOn ) _phase = Turn( _phase + passes );
		_wag = Turn( _wag + passes );
		_went = goesOn;

		Feet( frame, up, height, size, cycle, goesOn, feels, dt );
		Ground( frame, root, up, height, feels, dt );
		Pose( model, root, frame, up, height, size, cycle, feels, dt );
	}

	// The foot farthest behind, the way the body goes, is the first to step.
	private void Start( Transform frame, Vector3 up )
	{
		var (first, most) = (0, float.MinValue);
		for ( var i = 0; i < _feet.Length; i++ )
		{
			_feet[i].Stepped = false;
			// Those at the back have the least room behind them.
			var behind = Behind( frame, up, i, out var goes ) - 0.01f * (_limbs[i].Leg.Home * frame.UniformScale).Dot( frame.Rotation.Inverse * goes.Normal );
			if ( _feet[i].Stage == Stage.Stands && behind > most ) (first, most) = (i, behind);
		}
		_phase = Turn( _slow.Offsets[first] + Mix( _slow.Duty, _fast.Duty ) );
		_jumped = true;
	}

	// How far a foot that stands is behind its place, and how that place goes over the ground.
	private float Behind( Transform frame, Vector3 up, int i, out Vector3 goes )
	{
		var home = frame.PointToWorld( _limbs[i].Leg.Home );
		goes = _goes + up.Cross( home - frame.Position ) * (_spin * (MathF.PI / 180));
		return (home - _feet[i].At).Dot( goes.Normal );
	}

	// Steps come quicker while a foot is farther behind than it should be by now, as after a start: none was ahead then.
	private float Hurry( Transform frame, Vector3 up, float cycle )
	{
		var duty = Mix( _slow.Duty, _fast.Duty );
		var most = 0f;
		for ( var i = 0; i < _feet.Length; i++ )
		{
			if ( _feet[i].Stage != Stage.Stands ) continue;
			var behind = Behind( frame, up, i, out var goes );
			var half = goes.Length * cycle * duty * 0.5f;
			if ( half < 0.02f * Walk.Height * frame.UniformScale ) continue;
			var at = MathF.Min( Turn( _phase - _slow.Offsets[i] ) / duty, 1 );
			most = MathF.Max( most, behind / half - (2 * at - 1) );
		}
		return 0.9f * Math.Clamp( most - 0.15f, 0, 1 );
	}

	// How something has moved since the last frame, as what it does to a place on it.
	private static Transform Carried( GameObject on, ref Transform was )
	{
		if ( !on.IsValid() ) return global::Transform.Zero;
		var now = on.WorldTransform.WithScale( 1 );
		if ( now == was ) return global::Transform.Zero;
		var turn = now.Rotation * was.Rotation.Inverse;
		var moved = new Transform( now.Position - turn * was.Position, turn, 1 );
		was = now;
		return moved;
	}

	private void Stand( ref Foot foot, GameObject on )
	{
		foot.On = on;
		if ( on.IsValid() ) foot.OnWas = on.WorldTransform.WithScale( 1 );
	}

	private void Begin( Transform frame, Transform root, Vector3 up )
	{
		_known = true;
		(_sway, _left, _hurry) = (default, default, 0);
		(_goes, _spin, _going, _along_, _drop, _slopeAhead, _slopeLeft, _air) = (Vector3.Zero, 0, 0, 0, 0, 0, 0, 0);
		_level = root.Position.Dot( up );
		_on = null;
		for ( var i = 0; i < _feet.Length; i++ )
		{
			_feet[i] = new Foot { At = frame.PointToWorld( _limbs[i].Leg.Home ), Facing = frame.Rotation, Stage = Stage.Stands };
			if ( !Feel( _feet[i].At, up, Walk.Height * frame.UniformScale, out var ground ) ) continue;
			_feet[i].At = ground.HitPosition;
			_feet[i].Facing = Laid( frame.Rotation, up, ground.Normal );
			_feet[i].Surface = ground.Surface;
			Stand( ref _feet[i], ground.GameObject );
		}
		_level += Over( frame, up );
		_levelWas = _level;
	}

	private bool Feel( Vector3 place, Vector3 up, float height, out SceneTraceResult ground )
	{
		ground = _trace.Ray( place + up * (height * Reach), place - up * (height * Reach) ).Run();
		return ground.Hit && !ground.StartedSolid;
	}

	// A foot laid on a slope, as far as an ankle goes.
	private static Rotation Laid( Rotation facing, Vector3 up, Vector3 normal )
	{
		var steep = MathF.Acos( Math.Clamp( up.Dot( normal ), -1, 1 ) ) * (180 / MathF.PI);
		if ( steep < 0.1f ) return facing;
		return Rotation.Slerp( Rotation.Identity, Rotation.FromToRotation( up, normal ), MathF.Min( 1, 35 / steep ) ) * facing;
	}

	// Where a place of the body will be in so many seconds if it goes on as it does.
	private Vector3 Later( Transform frame, Vector3 up, Vector3 home, float seconds )
	{
		var turned = _spin * seconds;
		return frame.Position + Rotation.FromAxis( up, turned * 0.5f ) * _goes * seconds + Rotation.FromAxis( up, turned ) * (frame.Rotation * home * frame.UniformScale);
	}

	private void Feet( Transform frame, Vector3 up, float height, float size, float cycle, bool goesOn, bool feels, float dt )
	{
		var duty = Mix( _slow.Duty, _fast.Duty );
		var standing = 0;
		for ( var i = 0; i < _feet.Length; i++ )
		{
			ref var foot = ref _feet[i];
			if ( foot.On is not null )
			{
				var by = Carried( foot.On, ref foot.OnWas );
				if ( by != global::Transform.Zero )
				{
					(foot.At, foot.From, foot.Land) = (by.PointToWorld( foot.At ), by.PointToWorld( foot.From ), by.PointToWorld( foot.Land ));
					(foot.Facing, foot.FromFacing, foot.LandFacing) = (by.Rotation * foot.Facing, by.Rotation * foot.FromFacing, by.Rotation * foot.LandFacing);
				}
			}
			if ( foot.Stage == Stage.Stands ) standing++;
		}

		// Nothing near under any foot nor under the body: it jumps or falls.
		var flies = false;
		if ( feels )
		{
			var highest = float.MinValue;
			if ( Feel( frame.Position, up, height, out var below ) ) highest = (below.HitPosition - frame.Position).Dot( up );
			foreach ( var foot in _feet )
				if ( foot.Stage == Stage.Stands ) highest = MathF.Max( highest, (foot.At - frame.Position).Dot( up ) );
			flies = highest < -0.15f * height;
		}

		// Standing still, the foot farthest from its place steps, while enough others stand.
		var (astray, farthest) = (-1, 0.1f * height);
		if ( !goesOn )
			for ( var i = 0; i < _feet.Length; i++ )
			{
				var off = frame.PointToWorld( _limbs[i].Leg.Home ) - _feet[i].At;
				var away = (off - up * off.Dot( up )).Length;
				if ( _feet[i].Stage == Stage.Stands && away > farthest ) (astray, farthest) = (i, away);
			}
		var fewest = goesOn ? Fewest : _feet.Length - Math.Max( 1, _feet.Length / 3 );

		// One that missed its turn, for another was not down yet, goes as soon as it can, before all others.
		var (late, last) = (-1, 1.1f);
		if ( goesOn )
			for ( var i = 0; i < _feet.Length; i++ )
			{
				if ( _feet[i].Stage != Stage.Stands ) continue;
				var behind = (Behind( frame, up, i, out var goes ) - 0.03f * height) / MathF.Max( goes.Length * cycle * duty * 0.5f, 0.01f * height );
				if ( behind > last ) (late, last) = (i, behind);
			}

		for ( var i = 0; i < _feet.Length; i++ )
		{
			ref var foot = ref _feet[i];
			ref var limb = ref _limbs[i];
			var at = Turn( _phase - _slow.Offsets[i] );
			var home = limb.Leg.Home;
			if ( flies && foot.Stage != Stage.Hangs ) (foot.Stage, foot.On) = (Stage.Hangs, null);
			switch ( foot.Stage )
			{
				case Stage.Stands:
				{
					if ( at < duty ) foot.Stepped = false;
					var turn = goesOn && at >= duty && at < duty + 0.6f * (1 - duty) && !foot.Stepped;
					if ( !(turn || i == late || i == astray) || standing - 1 < fewest || (late >= 0 && i != late && standing - 1 == fewest) ) break;
					standing--;
					foot.Stage = Stage.Steps;
					foot.Stepped = true;
					(foot.From, foot.FromFacing, foot.Since) = (foot.At, foot.Facing, 0);
					foot.Takes = turn ? (1 - at) * cycle : goesOn ? (1 - duty) * cycle : 0.9f * MathF.Sqrt( height / 386 );
					foot.Peak = 0;
					Aim( ref foot, frame, up, home, height, size, goesOn ? duty * cycle * 0.5f : 0, feels, true );
					break;
				}

				case Stage.Steps:
				{
					foot.Since += dt * (1 + _hurry);
					var s = foot.Since / foot.Takes;
					if ( s < 0.75f ) Aim( ref foot, frame, up, home, height, size, goesOn ? duty * cycle * 0.5f : 0, feels, false );
					if ( s >= 1 )
					{
						(foot.Stage, foot.At, foot.Facing) = (Stage.Stands, foot.Land, foot.LandFacing);
						standing++;
						Down( limb.Leg, foot.At, foot.Surface );
						break;
					}
					var along = Key( _along, s );
					var lift = MathF.Max( Mix( _slow.Lift, _fast.Lift ) * size * StepHeight * (goesOn ? 1 : 0.6f), foot.Peak );
					foot.At = Vector3.Lerp( foot.From, foot.Land, along ) + up * (lift * Key( _high, s ));
					foot.Facing = Rotation.Slerp( foot.FromFacing, foot.LandFacing, along );
					break;
				}

				case Stage.Hangs:
				{
					var place = frame.PointToWorld( home );
					foot.At += (place - foot.At) * Toward( dt, 0.07f ) + _goes * dt + up * (_air * dt);
					foot.Facing = Rotation.Slerp( foot.Facing, frame.Rotation, Toward( dt, 0.1f ) );
					if ( flies || (feels && !Feel( place, up, height, out _ )) ) break;
					// The ground is there again, or too far away to be looked for.
					foot.Stage = Stage.Steps;
					(foot.From, foot.FromFacing, foot.Since, foot.Takes, foot.Peak) = (foot.At, foot.Facing, 0, 0.08f, 0);
					Aim( ref foot, frame, up, home, height, size, goesOn ? duty * cycle * 0.5f : 0, feels, false );
					break;
				}
			}

			// How the foot is tipped: it rolls from the heel to the ball, and hangs in the air.
			var (push, strike) = (MathF.Min( Mix( _slow.Push, _fast.Push ), limb.Leg.Push ), MathF.Min( Mix( _slow.Strike, _fast.Strike ), limb.Leg.Strike ));
			var tip = 0f;
			if ( foot.Stage == Stage.Steps )
			{
				var s = foot.Since / foot.Takes;
				tip = limb.Leg.Roll * (push * Key( _airPush, s ) - strike * Key( _airStrike, s )) + (1 - limb.Leg.Roll) * Mix( _slow.Hang, _fast.Hang ) * Key( _airHang, s );
				foot.Flat = Key( _airFlat, s );
			}
			else if ( foot.Stage == Stage.Stands && goesOn )
			{
				var s = at / duty;
				tip = limb.Leg.Roll * (push * Key( _standPush, s ) - strike * Key( _standStrike, s ));
				foot.Flat = 1;
			}
			foot.Tip += (tip * _going * MathF.Abs( _along_ ) - foot.Tip) * Toward( dt, 0.02f );
		}

		// What most of it stands on carries the body.
		GameObject on = null;
		foreach ( var foot in _feet )
			if ( foot.Stage == Stage.Stands && foot.On.IsValid() ) { on = foot.On; break; }
		if ( on != _on )
		{
			_on = on;
			if ( on.IsValid() ) _onWas = on.WorldTransform.WithScale( 1 );
		}
	}

	// The game's own code, which may fail: the walk goes on.
	private void Down( ToolgunWalkLeg leg, Vector3 at, Surface surface )
	{
		try
		{
			FootDown?.Invoke( leg, at, surface );
		}
		catch ( Exception e )
		{
			Log.Error( e, $"Walk: FootDown of {GameObject.Name} failed" );
		}
	}

	// Where a step ends: half a stand ahead of where the body will have the foot by then, on the ground there.
	private void Aim( ref Foot foot, Transform frame, Vector3 up, Vector3 home, float height, float size, float ahead, bool feels, bool begins )
	{
		var seconds = MathF.Max( foot.Takes - foot.Since, 0 ) / (1 + _hurry) + ahead;
		var place = Later( frame, up, home, seconds );
		foot.LandFacing = Rotation.FromAxis( up, _spin * seconds ) * frame.Rotation;
		foot.Land = place;
		foot.Surface = null;
		if ( !feels )
		{
			foot.On = null;
			return;
		}
		if ( Feel( place, up, height, out var ground ) )
		{
			foot.Land = ground.HitPosition;
			foot.LandFacing = Laid( foot.LandFacing, up, ground.Normal );
			foot.Surface = ground.Surface;
			if ( foot.On != ground.GameObject ) Stand( ref foot, ground.GameObject );
		}
		if ( !begins ) return;
		// Over what is between, as the edge of a stair.
		var half = Vector3.Lerp( foot.From, foot.Land, 0.5f );
		var over = MathF.Max( (foot.Land - foot.From).Dot( up ) * 0.5f, 0 );
		if ( Feel( half, up, height, out var middle ) ) over = MathF.Max( over, (middle.HitPosition - half).Dot( up ) );
		if ( over > 0.02f * height ) foot.Peak = over + Mix( _slow.Lift, _fast.Lift ) * size * 0.7f;
	}

	// How far the ground under the feet is over the root's, on average.
	private float Over( Transform frame, Vector3 up )
	{
		var sum = 0f;
		var count = 0;
		foreach ( var foot in _feet )
		{
			if ( foot.Stage == Stage.Hangs ) continue;
			sum += ((foot.Stage == Stage.Steps ? Vector3.Lerp( foot.From, foot.Land, Key( _along, foot.Since / foot.Takes ) ) : foot.At) - frame.Position).Dot( up );
			count++;
		}
		return count > 0 ? sum / count : 0;
	}

	// The body's height and tilt, from the ground its feet are on.
	private void Ground( Transform frame, Transform root, Vector3 up, float height, bool feels, float dt )
	{
		var wanted = root.Position.Dot( up ) + Over( frame, up );
		_level += (wanted - _level) * Toward( dt, Settle );
		// Never so far off that it looks lifted out of its legs.
		var off = Math.Clamp( _level - root.Position.Dot( up ), -0.5f * height, 0.5f * height );
		_level = root.Position.Dot( up ) + off;

		var (ahead, left) = (0f, 0f);
		if ( _feet.Length > 2 )
		{
			float x = 0, y = 0, z = 0, xx = 0, yy = 0, xz = 0, yz = 0;
			for ( var pass = 0; pass < 2; pass++ )
				for ( var i = 0; i < _feet.Length; i++ )
				{
					var place = (_feet[i].Stage == Stage.Steps ? _feet[i].Land : _feet[i].At) - frame.Position;
					var (a, b, c) = (_limbs[i].Leg.Home.x * frame.UniformScale, _limbs[i].Leg.Home.y * frame.UniformScale, _feet[i].Stage == Stage.Hangs ? 0 : place.Dot( up ));
					if ( pass == 0 ) (x, y, z) = (x + a / _feet.Length, y + b / _feet.Length, z + c / _feet.Length);
					else (xx, yy, xz, yz) = (xx + (a - x) * (a - x), yy + (b - y) * (b - y), xz + (a - x) * (c - z), yz + (b - y) * (c - z));
				}
			// Feet close together say little about a slope.
			var narrow = 0.05f * height * height;
			(ahead, left) = (Tilt * MathF.Atan( xz / (xx + narrow) ), Tilt * MathF.Atan( yz / (yy + narrow) ));
		}
		_slopeAhead += (ahead * (180 / MathF.PI) - _slopeAhead) * Toward( dt, Settle * 1.3f );
		_slopeLeft += (left * (180 / MathF.PI) - _slopeLeft) * Toward( dt, Settle * 1.3f );
	}

	private float Side( bool left )
	{
		for ( var l = 0; l < _limbs.Length; l++ )
			if ( _limbs[l].Leg.Left == left ) return MathF.Cos( 2 * MathF.PI * (_phase - _slow.Offsets[l]) );
		return 0;
	}

	private static Rotation Turned( Vector3 turn ) => Rotation.FromAxis( Vector3.Up, turn.z ) * Rotation.FromAxis( Vector3.Left, turn.y ) * Rotation.FromAxis( Vector3.Forward, turn.x );

	private void Pose( SceneModel model, Transform root, Transform frame, Vector3 up, float height, float size, float cycle, bool feels, float dt )
	{
		var made = Math.Clamp( Procedural, 0, 1 );
		var count = _local.Length;
		// The animation's pose, only where it is wanted.
		if ( made < 1 )
			for ( var i = 0; i < count; i++ ) _still[i] = model.GetBoneWorldTransform( i );
		for ( var i = 0; i < count; i++ )
		{
			_local[i] = _bind[i];
			if ( made >= 1 ) continue;
			var clip = (_parents[i] < 0 ? root : _still[_parents[i]]).ToLocal( _still[i] );
			_local[i] = made <= 0 ? clip : global::Transform.Lerp( clip, _bind[i], made, true );
		}
		// The feet of the animation, put on the ground below them.
		if ( made < 1 )
			for ( var l = 0; l < _limbs.Length; l++ )
			{
				ref var limb = ref _limbs[l];
				var held = _still[limb.Chain[^1]];
				(limb.Goal, limb.GoalTurn) = (held.Position, held.Rotation);
				if ( !feels ) continue;
				var over = (held.Position - frame.Position).Dot( up );
				if ( !Feel( held.Position - up * over, up, height, out var ground ) ) continue;
				// A foot in the air goes less with the slope than one on the ground.
				var near = Math.Clamp( 1 - (over / size - limb.Leg.Held.z) / (0.2f * Walk.Height), 0, 1 );
				limb.Goal += up * (ground.HitPosition - frame.Position).Dot( up );
				limb.GoalTurn = Rotation.Slerp( Rotation.Identity, Laid( Rotation.Identity, up, ground.Normal ), near ) * held.Rotation;
			}

		// The frame the body is in: over its feet, tilted with the ground. Turning the nose down is positive.
		var tilt = frame.Rotation * Rotation.FromAxis( Vector3.Left, -_slopeAhead ) * Rotation.FromAxis( Vector3.Forward, _slopeLeft ) * frame.Rotation.Inverse;
		var offset = up * (_level - root.Position.Dot( up ) - _drop);
		var body = new Transform( frame.Position + offset + tilt * (root.Position - frame.Position), tilt * root.Rotation, root.Scale );
		var axes = tilt * frame.Rotation;
		var inner = axes.Inverse;

		var amount = made * _going;
		var bank = -MathF.Atan( _goes.Length * _spin * (MathF.PI / 180) / 386 ) * (180 / MathF.PI) * Walk.Bank * Lean * made;
		var lean = Mix( _slow.Lean, _fast.Lean ) * Lean * amount * _along_;
		var way = new Vector3( amount, amount, amount * _along_ );
		var now = new Sway { Hips = Wave( _slow.HipTurn, _fast.HipTurn ), Chest = Wave( _slow.ChestTurn, _fast.ChestTurn ), Move = Wave( _slow.Move, _fast.Move ), Left = Side( true ), Right = Side( false ) };
		// Where the steps went on from another place, what was fades out.
		if ( _jumped ) _left = _sway.Less( now );
		_jumped = false;
		_sway = now = now.More( _left, 1 );
		_left = default( Sway ).More( _left, MathF.Exp( -dt / 0.12f ) );
		var hips = now.Hips * way + new Vector3( bank, 0.4f * lean, 0 );
		var chest = now.Chest * way + new Vector3( bank, lean, 0 );
		var move = (now.Move * new Vector3( 1, 1, Bob ) + _slow.Shift + (_fast.Shift - _slow.Shift) * _between - Vector3.Up * Mix( _slow.Crouch, _fast.Crouch )) * amount * size;

		var (raised, raise) = (false, 0f);
		foreach ( var i in _order )
		{
			_still[i] = (_parents[i] < 0 ? body : _still[_parents[i]]).ToWorld( _local[i] );
			ref var bone = ref _pose[i];
			bone = (_parents[i] < 0 ? body : _pose[_parents[i]]).ToWorld( _local[i] );
			if ( i == _hips )
			{
				var center = body.Position + tilt * (frame.Position - root.Position) + axes * Walk.Center * size;
				bone.Position = center + axes * (move + Turned( hips ) * (inner * (bone.Position - center)));
			}
			switch ( _part[i] )
			{
				case Part.Trunk:
				{
					var part = Walk.Trunk[_partOf[i]];
					var turn = Turned( Vector3.Lerp( hips, chest, part.Along ) * (1 - part.Steady) );
					if ( part.Steady > 0 && (part.Steady < 1 || Walk.Hangs) && Walk.Neck.Count > 0 )
					{
						// As much lower or higher as the body is, the neck is turned back.
						if ( !raised ) (raised, raise) = (true, Raise( (_still[i].Position - bone.Position).Dot( axes * Vector3.Up ) / size ));
						turn = Rotation.FromAxis( Vector3.Left, Walk.Back ? raise : -raise ) * turn;
					}
					bone.Rotation = axes * turn * inner * _still[i].Rotation;
					break;
				}
				case Part.Upper:
				case Part.Lower:
				{
					var side = Walk.Arms[_partOf[i]].Left ? now.Left : now.Right;
					var back = Mix( _slow.Swing, _fast.Swing ) * side * _along_;
					var elbow = Mix( _slow.Elbow, _fast.Elbow );
					var turn = _part[i] == Part.Upper ? back + 0.25f * (elbow - 12.6f) : -elbow - 0.5f * MathF.Max( -back, 0 );
					bone.Rotation = axes * Rotation.FromAxis( Vector3.Left, turn * amount ) * inner * bone.Rotation;
					break;
				}
				case Part.Tail:
				{
					var late = 2 * MathF.PI * _wag - 0.7f * _tail[i].Late;
					var wag = Mix( _slow.Tail, _fast.Tail ) * _tail[i].Share * amount;
					// It stays as high as it is when the hips nod.
					var nod = _tail[i].Late == 0 ? hips.y : 0;
					bone.Rotation = axes * Turned( new Vector3( 0, 0.15f * wag * MathF.Sin( 2 * late ) - nod, wag * MathF.Sin( late ) ) ) * inner * bone.Rotation;
					break;
				}
			}
		}

		// The legs, to where their feet are.
		var lacks = 0f;
		for ( var l = 0; l < _limbs.Length; l++ )
		{
			ref var limb = ref _limbs[l];
			ref var foot = ref _feet[l];
			if ( made > 0 )
			{
				var pivot = foot.Tip > 0 ? limb.Leg.Ball : limb.Leg.Heel;
				var tip = Rotation.FromAxis( Vector3.Left, foot.Tip );
				var at = foot.At + foot.Facing * ((pivot + tip * (limb.Leg.Held - pivot)) * size);
				var turn = foot.Facing * tip * _face.Inverse * limb.HeldRest;
				(limb.Goal, limb.GoalTurn) = made >= 1 ? (at, turn) : (Vector3.Lerp( limb.Goal, at, made ), Rotation.Slerp( limb.GoalTurn, turn, made ));
			}
			lacks = MathF.Max( lacks, Lacks( _pose[limb.Chain[0]].Position, limb.Goal, up, limb.Total * size * 0.985f ) );
			Bend( limb, axes * limb.Leg.Pole, size );
			if ( limb.Toe >= 0 && foot.Tip > 0 && made > 0 )
			{
				var flat = foot.Facing * Rotation.FromAxis( Vector3.Left, foot.Tip * (1 - foot.Flat) ) * _face.Inverse * limb.ToeRest;
				_local[limb.Toe].Rotation = Rotation.Slerp( _local[limb.Toe].Rotation, _pose[_parents[limb.Toe]].Rotation.Inverse * flat, made );
			}
			foreach ( var i in limb.After ) _pose[i] = _pose[_parents[i]].ToWorld( _local[i] );
		}
		// A leg too short for where its foot is brings the body down, quickly; it comes up again slowly.
		var drop = Math.Clamp( _drop + lacks, 0, 0.45f * height );
		if ( lacks > 0.001f * height ) _drop += (drop - _drop) * Toward( dt, 0.03f );
		else _drop *= 1 - Toward( dt, 0.35f );

		for ( var i = 0; i < count; i++ ) model.SetBoneWorldTransform( i, _pose[i] );
		foreach ( var worn in _worn )
			if ( worn.IsValid() && worn.BoneMergeTarget == Body && worn.SceneModel.IsValid() ) worn.SceneModel.MergeBones( model );
		// The engine has put these where the animation has them.
		foreach ( var hung in _hung )
			if ( hung.Object.IsValid() ) hung.Object.WorldTransform = _pose[hung.Bone].ToWorld( hung.Local );
	}

	// How far the neck has to turn up for what it carries to be so much higher, degrees.
	private float Raise( float by )
	{
		if ( Walk.Hangs && by <= 0 ) return 0;
		const float step = 0.1f;
		var lo = Walk.Hangs ? 0 : -0.9f;
		while ( lo < 0.9f && Higher( lo + step ) < by ) lo += step;
		var hi = lo + step;
		for ( var tries = 0; tries < 10; tries++ )
		{
			var a = (lo + hi) * 0.5f;
			if ( Higher( a ) < by ) lo = a;
			else hi = a;
		}
		return hi * (180 / MathF.PI);
	}

	private float Higher( float turn )
	{
		var (was, now) = (float.MaxValue, float.MaxValue);
		var (sin, cos) = MathF.SinCos( turn );
		foreach ( var p in Walk.Neck ) (was, now) = (MathF.Min( was, p.z ), MathF.Min( now, p.x * sin + p.z * cos ));
		return now - was;
	}

	// How far a hip has to come down for its leg to reach.
	private static float Lacks( Vector3 hip, Vector3 goal, Vector3 up, float reach )
	{
		var to = hip - goal;
		var high = to.Dot( up );
		var level = (to - up * high).LengthSquared;
		return level >= reach * reach ? MathF.Max( high * 0.5f, 0 ) : MathF.Max( high - MathF.Sqrt( reach * reach - level ), 0 );
	}

	// Turned from the line of the whole leg by so many times what a part of it is now.
	private static Vector3 Turned( Vector3 axis, Vector3 way, float times )
	{
		var side = axis.Cross( way );
		var sine = side.Length;
		return sine < 1e-6f ? way : Rotation.FromAxis( side / sine, times * MathF.Atan2( sine, axis.Dot( way ) ) * (180 / MathF.PI) ) * axis;
	}

	private Vector3 Span( in Limb limb, Vector3 axis, float times )
	{
		var end = Vector3.Zero;
		for ( var i = 0; i < limb.Chain.Length - 1; i++ ) end += Turned( axis, _way[i], times ) * limb.Lengths[i];
		return end;
	}

	// Folds or stretches a leg in the shape it has until it is as long as the way to its goal, and points it there:
	// every joint does its share, as in the clip Toolgun makes.
	private void Bend( in Limb limb, Vector3 pole, float size )
	{
		var chain = limb.Chain;
		var last = chain.Length - 1;
		var top = _pose[chain[0]].Position;
		// A straight leg is given the bend it would have.
		var (gone, bulge, axis) = (0f, Vector3.Zero, Vector3.Zero);
		for ( var i = 0; i < last; i++ )
		{
			_before[i] = (_pose[chain[i + 1]].Position - _pose[chain[i]].Position) / size;
			gone += limb.Lengths[i];
			var next = pole * (0.06f * limb.Total * MathF.Sin( MathF.PI * gone / limb.Total ));
			_way[i] = (_before[i] + next - bulge).Normal;
			bulge = next;
			axis += _way[i] * limb.Lengths[i];
		}
		axis = axis.Normal;
		var to = limb.Goal - top;
		var far = to.Length / size;
		// Folded flat on itself it can get no shorter.
		var widest = 0.001f;
		for ( var i = 1; i < last; i++ )
			for ( var k = 0; k < i; k++ ) widest = MathF.Max( widest, MathF.Acos( Math.Clamp( _way[i].Dot( _way[k] ), -1, 1 ) ) );
		var (lo, hi) = (0f, 3 / widest);
		for ( var tries = 0; tries < 18; tries++ )
		{
			var middle = (lo + hi) * 0.5f;
			if ( Span( limb, axis, middle ).Length > far ) lo = middle;
			else hi = middle;
		}
		var swing = Rotation.FromToRotation( Span( limb, axis, lo ).Normal, to.Normal );
		for ( var i = 0; i < last; i++ )
		{
			var way = Turned( axis, _way[i], lo );
			ref var bone = ref _pose[chain[i]];
			bone.Position = top;
			bone.Rotation = swing * Rotation.FromToRotation( _before[i].Normal, way ) * bone.Rotation;
			top += swing * way * (limb.Lengths[i] * size);
		}
		ref var held = ref _pose[chain[last]];
		(held.Position, held.Rotation) = (top, limb.GoalTurn);
	}
}

/// <summary>Steps every walk after the animations have posed their bones and before hitboxes read them.</summary>
public sealed class ToolgunWalkSystem : GameObjectSystem<ToolgunWalkSystem>
{
	internal List<ToolgunWalk> All { get; } = new();

	public ToolgunWalkSystem( Scene scene ) : base( scene )
	{
		Listen( Stage.UpdateBones, 90, Step, "Toolgun walks" );
	}

	private void Step()
	{
		if ( All.Count == 0 ) return;
		var camera = Scene.Camera;
		if ( !camera.IsValid() ) return;
		var view = camera.GetFrustum();
		var eye = camera.WorldPosition;
		for ( var i = All.Count - 1; i >= 0; i-- )
		{
			// What one of them does on a step may take others out.
			if ( i >= All.Count || All[i] is not { IsValid: true } walk ) continue;
			try
			{
				Step( walk, view, eye );
			}
			catch ( Exception e )
			{
				// One that fails is no reason for the others to stand still.
				Log.Error( e, $"Walk: {walk.GameObject?.Name} failed" );
			}
		}
	}

	private static void Step( ToolgunWalk walk, Frustum view, Vector3 eye )
	{
		if ( !walk.Body.IsValid() )
		{
			// Its renderer is found as it steps.
			walk.Step( 0, true );
			return;
		}
		// Its shadow may be seen when it is not.
		var bounds = walk.Body.Bounds;
		walk.Step( bounds.Center.Distance( eye ), view.IsInside( bounds.Grow( bounds.Size.Length ), true ) );
	}
}
