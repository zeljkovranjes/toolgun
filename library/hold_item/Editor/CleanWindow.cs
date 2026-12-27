using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using Editor;
using Sandbox;
using Sandbox.MovieMaker;
using Sandbox.MovieMaker.Compiled;
using Sandbox.MovieMaker.Properties;
using Label = Editor.Label;

namespace HoldItem;

/// <summary>Clean up motion: feet that slide stand still, and shaking is calmed. Toolgun works it out.</summary>
public sealed class CleanWindow : MovieWindow
{
	private static CleanWindow _open;

	/// <summary>Seconds it comes out of and goes back into the movement around the selected time.</summary>
	private const float Seam = .2f;

	private readonly FloatSlider _feet, _calm;
	private readonly Label _done;
	private string _id;
	private BoneCollection.Bone[] _bones;
	private Transform[][] _was;
	private Transform[] _stands;
	private bool _working, _again;

	[Menu( "Editor", "Toolgun/Clean up motion", "cleaning_services" )]
	public static void Open() => Open( ref _open );

	public CleanWindow() : base( "Clean up motion", "cleaning_services", new Vector2( 400, 230 ) )
	{
		_feet = Slider( "Feet", "Holds feet still while they stand. More also catches feet that slide fast. 0 leaves them.", 1f, .5f, _ => Work() );
		_calm = Slider( "Shaking", "Takes trembling out of the whole body. Fast movements stay as they are. 0 leaves it.", 1f, .5f, _ => Work() );
		_done = Body.Layout.Add( new Label( "" ) { WordWrap = true } );
		Layout.AddStretchCell();
	}

	protected override void Started()
	{
		_done.Text = "";
		_id = HoldCharacter.FolderName( Tracks.Object );
		HoldSend.WriteSkeleton( Character, _id );
		_bones = Character.Model.Bones.AllBones.ToArray();
		var frames = Movie.Range.Duration.GetFrameCount( Movie.Rate ) + 1;
		(_was, _stands) = (new Transform[frames][], new Transform[frames]);
		var animator = Character.Scene.GetSystem<MovieBoneAnimatorSystem>();
		var back = Movie.Playhead;
		try
		{
			for ( var f = 0; f < frames; f++ )
			{
				Movie.ApplyFrame( MovieTime.Min( Movie.Range.Start + MovieTime.FromFrames( f, Movie.Rate ), Movie.Range.End ) );
				_stands[f] = Character.WorldTransform;
				_was[f] = _bones.Select( b => (Transform)animator.GetParentSpaceBone( Character, b.Index ) ).ToArray();
			}
		}
		finally
		{
			Movie.ApplyFrame( back );
		}
		// Where the object itself goes is part of how the feet move over the ground.
		HoldClip.Write( _id, "moves", Movie.Rate, _bones.Select( b => b.Name ).ToArray(), _was.Select( ( pose, f ) => pose.Select( ( x, i ) => _bones[i].Parent is null ? _stands[0].ToLocal( _stands[f].ToWorld( x ) ) : x ).ToArray() ).ToArray() );
		Work();
	}

	/// <summary>One at a time; the last setting wins.</summary>
	private async void Work()
	{
		if ( _working )
		{
			_again = true;
			return;
		}
		_working = true;
		try
		{
			do
			{
				_again = false;
				var movie = Movie;
				Say( "Working...", true );
				string Number( float v ) => v.ToString( "0.###", CultureInfo.InvariantCulture );
				var why = await HoldToolgun.Run( "hold", "clean", Path.Combine( HoldCharacter.Root, _id ), "--feet", Number( _feet.Value ), "--calm", Number( _calm.Value ) );
				if ( !this.IsValid() )
					return;
				// Another character was taken meanwhile.
				if ( movie != Movie )
				{
					_again = Movie is not null;
					continue;
				}
				if ( !Ours() )
					return;
				if ( why is null && HoldClip.Read( _id, "clean" ) is { } clip && clip.Frames == _was.Length )
					Try( () => Show( clip ) );
				else
					Say( why ?? "The result from Toolgun could not be read. Move a slider to try again.", true );
			} while ( _again );
		}
		finally
		{
			_working = false;
		}
	}

	private void Show( HoldClip clip )
	{
		var frames = _was.Length;
		// The movie goes on around a part of it.
		var (joins, leaves) = (Movie.Range.Start > MovieTime.Zero, Movie.Range.End < Movie.Length);
		var tracks = new List<ICompiledPropertyTrack>();
		var track = MovieClip.RootGameObject( Character.GameObject.Name, Tracks.Object ).Component<SkinnedModelRenderer>( Tracks.Component ).Property<BoneAccessor>( "Bones" );
		for ( var i = 0; i < _bones.Length; i++ )
		{
			var at = Array.IndexOf( clip.Bones, _bones[i].Name );
			if ( at < 0 )
				continue;
			var samples = new Transform[frames];
			for ( var f = 0; f < frames; f++ )
			{
				var x = clip.At( f, at );
				if ( _bones[i].Parent is null )
					x = _stands[f].ToLocal( _stands[0].ToWorld( x ) );
				var w = Math.Min( joins ? f / (Seam * Movie.Rate) : 1f, leaves ? (frames - 1 - f) / (Seam * Movie.Rate) : 1f );
				w = Math.Clamp( w, 0f, 1f );
				w = w * w * (3f - 2f * w);
				var was = _was[f][i];
				samples[f] = was.WithPosition( Vector3.Lerp( was.Position, x.Position, w ) ).WithRotation( Rotation.Slerp( was.Rotation, x.Rotation, w ) );
			}
			tracks.Add( track.Property<Transform>( _bones[i].Name ).WithSamples( Movie.Range, Movie.Rate, samples ) );
		}
		Movie.Show( tracks );
		Shown = true;
		_done.Text = clip.Name;
		Say( "Looks good? Press Apply in Movie Maker.", true );
	}
}
