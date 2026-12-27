using System;
using System.IO;
using System.Linq;
using Sandbox;

namespace HoldItem;

/// <summary>
/// A character's bones in every frame, each from its parent, in a character's folder: NAME.json and
/// NAME.f32, the way Toolgun writes and reads them.
/// </summary>
public sealed class HoldClip
{
	public int Version { get; set; } = 1;
	public float Fps { get; set; }
	public int Frames { get; set; }

	/// <summary>The clip's name, or what Toolgun did.</summary>
	public string Name { get; set; } = "";
	/// <summary>The bone the character moves about by.</summary>
	public string Hips { get; set; } = "";
	public string[] Bones { get; set; } = Array.Empty<string>();

	private float[] _values;

	/// <summary>Null when there is none, or it is damaged.</summary>
	public static HoldClip Read( string id, string name )
	{
		var path = Path.Combine( HoldCharacter.Root, id, name );
		if ( HoldJson.Read<HoldClip>( path + ".json" ) is not { Frames: > 0, Fps: > 0 } clip || !File.Exists( path + ".f32" ) )
			return null;
		var data = File.ReadAllBytes( path + ".f32" );
		if ( data.Length != clip.Frames * clip.Bones.Length * 28 )
			return null;
		clip._values = new float[data.Length / 4];
		Buffer.BlockCopy( data, 0, clip._values, 0, data.Length );
		return clip;
	}

	public static void Write( string id, string name, float fps, string[] bones, Transform[][] frames )
	{
		var folder = Path.Combine( HoldCharacter.Root, id );
		Directory.CreateDirectory( folder );
		var data = new byte[frames.Length * bones.Length * 28];
		Buffer.BlockCopy( frames.SelectMany( f => f ).SelectMany( HoldCapture.Floats ).ToArray(), 0, data, 0, data.Length );
		File.WriteAllBytes( Path.Combine( folder, name + ".f32" ), data );
		HoldJson.Write( Path.Combine( folder, name + ".json" ), new { Version = 1, Fps = fps, Frames = frames.Length, Name = "", Bones = bones } );
	}

	public Transform At( int frame, int bone )
	{
		var (v, i) = (_values, (frame * Bones.Length + bone) * 7);
		return new Transform( new Vector3( v[i], v[i + 1], v[i + 2] ), new Rotation( v[i + 3], v[i + 4], v[i + 5], v[i + 6] ) );
	}
}
