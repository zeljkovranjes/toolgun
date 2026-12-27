using System;
using System.Collections.Generic;
using System.Linq;
using Editor;
using Sandbox;
using Sandbox.MovieMaker;
using Sandbox.MovieMaker.Compiled;
using Sandbox.MovieMaker.Properties;

namespace HoldItem;

/// <summary>
/// A character's neck, head and eyes turned towards something in every frame of a stretch of the
/// movie, as far as a neck goes and as soon as a head follows.
/// </summary>
public sealed class HoldGaze
{
	/// <summary>How far the head comes, and the eyes, 0 to 1.</summary>
	public float Head { get; set; } = .8f;
	public float Eyes { get; set; } = 1f;

	/// <summary>Seconds it takes to look there and away again.</summary>
	public float Ease { get; set; } = .5f;

	/// <summary>Seconds the head takes to follow what moves.</summary>
	public float Follow { get; set; } = .12f;

	/// <summary>What is looked at; null for the camera.</summary>
	public GameObject Target { get; private set; }

	/// <summary>Whether it is out of reach at some time: behind the character.</summary>
	public bool Behind { get; private set; }

	private const float YawLimit = 72f, UpLimit = 48f, DownLimit = 50f, EyeLimit = 26f, Lost = 115f, Gone = 160f;

	private readonly HoldMovie _movie;
	private readonly SkinnedModelRenderer _renderer;
	private readonly Guid _object, _component;
	private readonly BoneCollection.Bone _chest, _neck, _head;
	private readonly BoneCollection.Bone[] _eyes;
	private readonly Dictionary<string, Transform>[] _pose;
	private readonly Transform[] _stands;
	private readonly Vector3[] _aim;

	public static BoneCollection.Bone HeadOf( Model model ) =>
		model.Bones.AllBones.FirstOrDefault( b => b.Name.Equals( "head", StringComparison.OrdinalIgnoreCase ) )
		?? model.Bones.AllBones.FirstOrDefault( b => b.Name.Contains( "head", StringComparison.OrdinalIgnoreCase ) && b.Parent is not null );

	public HoldGaze( HoldMovie movie, SkinnedModelRenderer renderer, Guid objectTrack, Guid componentTrack )
	{
		(_movie, _renderer, _object, _component) = (movie, renderer, objectTrack, componentTrack);
		_head = HeadOf( renderer.Model );
		_neck = _head.Parent;
		_chest = _neck.Parent ?? _neck;
		_eyes = renderer.Model.Bones.AllBones.Where( b => b.Parent == _head && b.Name.StartsWith( "eye_", StringComparison.OrdinalIgnoreCase ) && b.Name.Length == 5 ).ToArray();
		var frames = movie.Range.Duration.GetFrameCount( movie.Rate ) + 1;
		(_pose, _stands, _aim) = (new Dictionary<string, Transform>[frames], new Transform[frames], new Vector3[frames]);
		var chain = _eyes.Append( _head ).ToList();
		for ( var above = _head.Parent; above is not null; above = above.Parent )
			chain.Add( above );
		var animator = renderer.Scene.GetSystem<MovieBoneAnimatorSystem>();
		Each( f =>
		{
			_stands[f] = renderer.WorldTransform;
			_pose[f] = chain.ToDictionary( b => b.Name, b => (Transform)animator.GetParentSpaceBone( renderer, b.Index ) );
		} );
	}

	private void Each( Action<int> read )
	{
		var back = _movie.Playhead;
		try
		{
			for ( var f = 0; f < _pose.Length; f++ )
			{
				_movie.ApplyFrame( MovieTime.Min( _movie.Range.Start + MovieTime.FromFrames( f, _movie.Rate ), _movie.Range.End ) );
				read( f );
			}
		}
		finally
		{
			_movie.ApplyFrame( back );
		}
	}

	/// <summary>The body of someone: of the object itself, of what lies in it, or of who wears it.</summary>
	public static SkinnedModelRenderer BodyOf( GameObject target )
	{
		bool Has( SkinnedModelRenderer r ) => r.Model is { } model && HeadOf( model ) is not null;
		var own = target.GetComponent<SkinnedModelRenderer>();
		if ( own?.BoneMergeTarget is { } wearer )
			return wearer;
		return own is not null && Has( own ) ? own : target.GetComponentsInChildren<SkinnedModelRenderer>().FirstOrDefault( r => r.BoneMergeTarget is null && Has( r ) );
	}

	/// <summary>
	/// What is under a character's bone goes with it. Bone objects only follow the bones when the
	/// scene updates, so the place comes from the movie's bones.
	/// </summary>
	private static Transform PlaceOf( GameObject item, MovieBoneAnimatorSystem animator )
	{
		var offset = Transform.Zero;
		for ( var above = item; above is not null; above = above.Parent )
		{
			for ( var holder = above.Parent; holder is not null; holder = holder.Parent )
			{
				if ( holder.GetComponent<SkinnedModelRenderer>() is { Model: { } model } body && model.Bones.AllBones.FirstOrDefault( b => b.Name.Equals( above.Name, StringComparison.OrdinalIgnoreCase ) ) is { } bone )
					return body.WorldTransform.ToWorld( Up( bone, b => animator.GetParentSpaceBone( body, b.Index ) ) ).ToWorld( offset );
			}
			offset = above.LocalTransform.ToWorld( offset );
		}
		return offset;
	}

	/// <summary>Another character is looked in the eyes, an object at its middle.</summary>
	public void LookAt( GameObject target )
	{
		Target = target;
		var other = target is null ? null : BodyOf( target );
		var head = other is null ? null : HeadOf( other.Model );
		var shape = target?.GetComponent<ModelRenderer>()?.Model;
		var animator = _renderer.Scene.GetSystem<MovieBoneAnimatorSystem>();
		Each( f =>
		{
			if ( target is null )
				_aim[f] = _movie.Scene.Camera is { } camera ? PlaceOf( camera.GameObject, animator ).Position : _stands[f].PointToWorld( new Vector3( 200, 0, 60 ) );
			else if ( head is not null )
				_aim[f] = other.WorldTransform.PointToWorld( Up( head, b => animator.GetParentSpaceBone( other, b.Index ) ).PointToWorld( Eye( other.Model, head ) ) );
			else
				_aim[f] = PlaceOf( target, animator ).PointToWorld( shape?.Bounds.Center ?? Vector3.Zero );
		} );
	}

	/// <summary>Between the eyes, in the head's own space.</summary>
	private static Vector3 Eye( Model model, BoneCollection.Bone head )
	{
		var eyes = model.Bones.AllBones.Where( b => b.Parent == head && b.Name.StartsWith( "eye_", StringComparison.OrdinalIgnoreCase ) ).Select( b => head.LocalTransform.PointToLocal( b.LocalTransform.Position ) ).ToArray();
		return eyes.Length > 0 ? eyes.Aggregate( Vector3.Zero, ( a, b ) => a + b ) / eyes.Length : Vector3.Zero;
	}

	private static Transform Up( BoneCollection.Bone bone, Func<BoneCollection.Bone, Transform> local ) => bone.Parent is { } p ? Up( p, local ).ToWorld( local( bone ) ) : local( bone );

	/// <summary>Where a bone faces when the character stands as it was built, in the bone's space.</summary>
	private static Vector3 Ahead( BoneCollection.Bone bone ) => bone.LocalTransform.Rotation.Inverse * Vector3.Forward;

	private static float Smooth( float u )
	{
		u = Math.Clamp( u, 0f, 1f );
		return u * u * (3f - 2f * u);
	}

	/// <summary>Turned by no more than so many degrees.</summary>
	private static Rotation Turn( Vector3 from, Vector3 to, float most = 180f )
	{
		var turn = Rotation.FromToRotation( from, to );
		var angle = Vector3.GetAngle( from, to );
		return angle > most ? Rotation.Slerp( Rotation.Identity, turn, most / angle ) : turn;
	}

	public IReadOnlyList<ICompiledPropertyTrack> Tracks()
	{
		var frames = _pose.Length;
		var eye = Eye( _renderer.Model, _head );
		var (chest, neck, head) = (new Transform[frames], new Transform[frames], new Transform[frames]);
		var (straight, wanted, reach) = (new Vector3[frames], new Vector3[frames], new float[frames]);
		Behind = false;
		for ( var f = 0; f < frames; f++ )
		{
			chest[f] = Up( _chest, b => _pose[f][b.Name] );
			neck[f] = Up( _neck, b => _pose[f][b.Name] );
			head[f] = Up( _head, b => _pose[f][b.Name] );
			straight[f] = (_stands[f].PointToLocal( _aim[f] ) - head[f].PointToWorld( eye )).Normal;
			// As far as a neck goes from where the chest is; what is behind is let go.
			var front = Rotation.LookAt( chest[f].Rotation * Ahead( _chest ), chest[f].Rotation * (_chest.LocalTransform.Rotation.Inverse * Vector3.Up) );
			var v = front.Inverse * straight[f];
			var (yaw, pitch) = (MathF.Atan2( v.y, v.x ).RadianToDegree(), MathF.Atan2( v.z, MathF.Sqrt( v.x * v.x + v.y * v.y ) ).RadianToDegree());
			// Straight up or down there is no side to it, and none that it could change.
			var steep = MathF.Abs( pitch );
			reach[f] = 1f - Smooth( (MathF.Abs( yaw ) - Lost) / (Gone - Lost) ) * (1f - Smooth( (steep - 70f) / 10f ));
			Behind |= reach[f] < .5f;
			yaw *= Smooth( (70f - steep) / 20f );
			(yaw, pitch) = (Math.Clamp( yaw, -YawLimit, YawLimit ).DegreeToRadian(), Math.Clamp( pitch, -DownLimit, UpLimit ).DegreeToRadian());
			wanted[f] = front * new Vector3( MathF.Cos( yaw ) * MathF.Cos( pitch ), MathF.Sin( yaw ) * MathF.Cos( pitch ), MathF.Sin( pitch ) );
		}
		wanted = Calm( wanted, Follow * _movie.Rate );
		reach = Calm( reach.Select( r => new Vector3( r, 0, 0 ) ).ToArray(), .15f * _movie.Rate ).Select( r => r.x ).ToArray();
		var outs = new[] { _neck, _head }.Concat( _eyes ).ToDictionary( b => b.Name, _ => new Transform[frames] );
		for ( var f = 0; f < frames; f++ )
		{
			var seconds = f / (float)_movie.Rate;
			var left = (frames - 1 - f) / (float)_movie.Rate;
			var w = reach[f] * (Ease <= 0f ? 1f : Smooth( Math.Min( seconds, left ) / Ease ));
			var now = head[f].Rotation * Ahead( _head );
			var turn = Rotation.Slerp( Rotation.Identity, Turn( now, wanted[f].Normal ), w * Head );
			// The neck carries a part of it.
			var bent = Rotation.Slerp( Rotation.Identity, turn, .4f ) * neck[f].Rotation;
			var faces = turn * head[f].Rotation;
			outs[_neck.Name][f] = _pose[f][_neck.Name].WithRotation( _neck == _chest ? bent : chest[f].Rotation.Inverse * bent );
			outs[_head.Name][f] = _pose[f][_head.Name].WithRotation( bent.Inverse * faces );
			foreach ( var e in _eyes )
			{
				var was = faces * _pose[f][e.Name].Rotation;
				var look = Turn( was * Ahead( e ), straight[f], EyeLimit );
				outs[e.Name][f] = _pose[f][e.Name].WithRotation( faces.Inverse * (Rotation.Slerp( Rotation.Identity, look, w * Eyes ) * was) );
			}
		}
		var track = MovieClip.RootGameObject( _renderer.GameObject.Name, _object ).Component<SkinnedModelRenderer>( _component ).Property<BoneAccessor>( "Bones" );
		return outs.Select( o => (ICompiledPropertyTrack)track.Property<Transform>( o.Key ).WithSamples( _movie.Range, _movie.Rate, o.Value ) ).ToArray();
	}

	/// <summary>Smoothed over time by a bell of so many frames, without falling behind.</summary>
	private static Vector3[] Calm( Vector3[] values, float sigma )
	{
		if ( sigma < .3f )
			return values;
		var (n, wide) = (values.Length, (int)MathF.Ceiling( sigma * 3f ));
		return values.Select( ( _, i ) =>
		{
			var (sum, total) = (Vector3.Zero, 0f);
			for ( var k = -wide; k <= wide; k++ )
			{
				var w = MathF.Exp( -k * k / (2f * sigma * sigma) );
				(sum, total) = (sum + values[Math.Clamp( i + k, 0, n - 1 )] * w, total + w);
			}
			return sum / total;
		} ).ToArray();
	}

	public void Show() => _movie.Show( Tracks() );
}
