using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Editor;
using Sandbox;
using Sandbox.MovieMaker;
using Sandbox.MovieMaker.Compiled;
using Sandbox.MovieMaker.Properties;

namespace HoldItem;

/// <summary>
/// A clip that Toolgun carried onto a character of the open movie: shown from the playhead on as
/// Movie Maker's pending change, for Apply or Cancel there.
/// </summary>
public static class HoldSend
{
	private sealed class Clip
	{
		public float Fps { get; set; }
		public int Frames { get; set; }
		public string Name { get; set; } = "";
		public string[] Bones { get; set; } = Array.Empty<string>();
	}

	/// <summary>Seconds a clip takes to come out of the pose before it.</summary>
	private const float Blend = .3f;

	private static readonly Dictionary<string, Model> _written = new();

	/// <summary>How a character is built, for Toolgun to carry a clip onto it.</summary>
	public static void WriteSkeleton( SkinnedModelRenderer renderer, string id )
	{
		var folder = Path.Combine( HoldCharacter.Root, id );
		var path = Path.Combine( folder, "skeleton.json" );
		if ( _written.TryGetValue( id, out var known ) && known == renderer.Model && File.Exists( path ) )
			return;
		Directory.CreateDirectory( folder );
		HoldJson.Write( path, new
		{
			Version = 1,
			Model = renderer.Model.ResourcePath ?? "",
			Bones = renderer.Model.Bones.AllBones.Select( b => new
			{
				b.Name,
				Parent = b.Parent?.Name ?? "",
				Rest = HoldCapture.Floats( b.Parent is { } p ? p.LocalTransform.ToLocal( b.LocalTransform ) : b.LocalTransform ),
			} ).ToArray(),
		} );
		_written[id] = renderer.Model;
	}

	/// <summary>Shows the clip in a character's folder. Null, or why it cannot be shown.</summary>
	public static string Show( string id )
	{
		var folder = Path.Combine( HoldCharacter.Root, id );
		if ( HoldJson.Read<Clip>( Path.Combine( folder, "send.json" ) ) is not { Frames: > 0, Fps: > 0 } clip )
			return "The clip from Toolgun could not be read. Send it again.";
		var data = File.ReadAllBytes( Path.Combine( folder, "send.f32" ) );
		if ( data.Length != clip.Frames * clip.Bones.Length * 28 )
			return "The clip from Toolgun could not be read. Send it again.";
		var values = new float[data.Length / 4];
		Buffer.BlockCopy( data, 0, values, 0, data.Length );
		try
		{
			var movie = HoldMovie.Begin( out _, out var missing, switchMode: true, seconds: (clip.Frames - 1) / clip.Fps );
			if ( movie is null )
				return missing;
			var track = movie.Characters.FirstOrDefault( t => t.Parent is IReferenceTrack parent && HoldCharacter.FolderName( parent.Id ) == id );
			if ( track is null || movie.Target( track ) is not SkinnedModelRenderer { Model: { } model } renderer )
				return "This character is not in the movie any more.";
			movie.Show( Tracks( movie, renderer, ((IReferenceTrack)track.Parent).Id, track.Id, clip, values ) );
			return null;
		}
		catch ( MovieMakerChanged e )
		{
			Log.Info( $"{e.Message} ({e.InnerException?.Message})" );
			return e.Message;
		}
	}

	private static Transform At( float[] v, int i ) => new( new Vector3( v[i], v[i + 1], v[i + 2] ), new Rotation( v[i + 3], v[i + 4], v[i + 5], v[i + 6] ) );

	private static List<ICompiledPropertyTrack> Tracks( HoldMovie movie, SkinnedModelRenderer renderer, Guid character, Guid component, Clip clip, float[] values )
	{
		var bones = renderer.Model.Bones.AllBones.ToDictionary( b => b.Name );
		var frames = movie.Range.Duration.GetFrameCount( movie.Rate ) + 1;
		// The clip has its own rate.
		Transform Sample( int bone, int f )
		{
			var at = Math.Clamp( f / (float)movie.Rate * clip.Fps, 0f, clip.Frames - 1 );
			var (a, b) = ((int)at, Math.Min( (int)at + 1, clip.Frames - 1 ));
			var (x, y) = (At( values, (a * clip.Bones.Length + bone) * 7 ), At( values, (b * clip.Bones.Length + bone) * 7 ));
			return new Transform( Vector3.Lerp( x.Position, y.Position, at - a ), Rotation.Slerp( x.Rotation, y.Rotation, at - a ) );
		}
		var (on, before) = Continue( movie, renderer, clip, bones, Sample );
		var track = MovieClip.RootGameObject( renderer.GameObject.Name, character ).Component<SkinnedModelRenderer>( component ).Property<BoneAccessor>( "Bones" );
		var tracks = new List<ICompiledPropertyTrack>();
		for ( var i = 0; i < clip.Bones.Length; i++ )
		{
			if ( !bones.TryGetValue( clip.Bones[i], out var bone ) )
				continue;
			var samples = new Transform[frames];
			for ( var f = 0; f < frames; f++ )
			{
				samples[f] = bone.Parent is null ? on.ToWorld( Sample( i, f ) ) : Sample( i, f );
				// Out of the pose it had until then.
				if ( before is not null && f < Blend * movie.Rate )
				{
					var (was, u) = (before( bone ), f / (Blend * movie.Rate));
					u = u * u * (3f - 2f * u);
					samples[f] = new Transform( Vector3.Lerp( was.Position, samples[f].Position, u ), Rotation.Slerp( was.Rotation, samples[f].Rotation, u ) );
				}
			}
			tracks.Add( track.Property<Transform>( bone.Name ).WithSamples( movie.Range, movie.Rate, samples ) );
		}
		return tracks;
	}

	/// <summary>
	/// From where the character stands at the playhead, and the way it faces there, when the movie
	/// moves it already; otherwise the clip is where it was made.
	/// </summary>
	private static (Transform On, Func<BoneCollection.Bone, Transform> Before) Continue( HoldMovie movie, SkinnedModelRenderer renderer, Clip clip, Dictionary<string, BoneCollection.Bone> bones, Func<int, int, Transform> sample )
	{
		if ( movie.Range.Start <= MovieTime.Zero || !bones.TryGetValue( "pelvis", out var pelvis ) || Array.IndexOf( clip.Bones, "pelvis" ) < 0 )
			return (Transform.Zero, null);
		var animator = renderer.Scene.GetSystem<MovieBoneAnimatorSystem>();
		Transform Up( BoneCollection.Bone bone, Func<BoneCollection.Bone, Transform> local ) => bone.Parent is { } p ? Up( p, local ).ToWorld( local( bone ) ) : local( bone );
		var back = movie.Playhead;
		movie.ApplyFrame( movie.Range.Start );
		var pose = bones.Values.ToDictionary( b => b.Name, b => (Transform)animator.GetParentSpaceBone( renderer, b.Index ) );
		var now = Up( pelvis, b => pose[b.Name] );
		movie.ApplyFrame( back );
		var first = Up( pelvis, b => Array.IndexOf( clip.Bones, b.Name ) is >= 0 and var i ? sample( i, 0 ) : b.LocalTransform );
		var turn = now.Rotation * first.Rotation.Inverse;
		var yaw = 2f * MathF.Atan2( turn.z, turn.w );
		var rotation = new Rotation( 0, 0, MathF.Sin( yaw / 2f ), MathF.Cos( yaw / 2f ) );
		return (new Transform( (now.Position - rotation * first.Position).WithZ( 0 ), rotation ), b => pose[b.Name]);
	}
}
