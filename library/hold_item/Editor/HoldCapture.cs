using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;
using Editor;
using Sandbox;
using Sandbox.MovieMaker;
using Sandbox.MovieMaker.Compiled;
using Sandbox.MovieMaker.Properties;

namespace HoldItem;

/// <summary>
/// A character's motion in a stretch of a movie, as Toolgun reads it: every bone in every frame,
/// and where the character and what the item hangs from stand.
/// </summary>
public sealed class HoldCapture
{
	public MovieTimeRange Range { get; private set; }
	public int Rate { get; private set; }
	public int Frames { get; private set; }
	public string[] Names { get; private set; }

	private BoneCollection.Bone[] _bones;
	private int[] _parents;
	private Transform[] _locals;
	private Transform[] _character;
	private readonly Transform[][] _hanger = new Transform[2][];

	public static HoldCapture Read( HoldMovie movie, SkinnedModelRenderer renderer, GameObject[] items )
	{
		var bones = renderer.Model.Bones.AllBones.ToArray();
		var index = bones.Select( ( b, i ) => (b, i) ).ToDictionary( x => x.b, x => x.i );
		var (range, rate) = (movie.Range, movie.Rate);
		var capture = new HoldCapture
		{
			Range = range,
			Rate = rate,
			Frames = range.Duration.GetFrameCount( rate ) + 1,
			_bones = bones,
			Names = bones.Select( b => b.Name ).ToArray(),
			_parents = bones.Select( b => b.Parent is { } p ? index[p] : -1 ).ToArray(),
		};
		capture._locals = new Transform[capture.Frames * bones.Length];
		capture._character = new Transform[capture.Frames];
		for ( var i = 0; i < items.Length; i++ )
			capture._hanger[i] = new Transform[capture.Frames];
		var back = movie.Playhead;
		var animator = renderer.Scene.GetSystem<MovieBoneAnimatorSystem>();
		try
		{
			for ( var f = 0; f < capture.Frames; f++ )
			{
				movie.ApplyFrame( range.Start + MovieTime.FromFrames( f, rate ) );
				capture._character[f] = renderer.WorldTransform;
				for ( var i = 0; i < items.Length; i++ )
					capture._hanger[i][f] = items[i]?.Parent?.WorldTransform ?? Transform.Zero;
				for ( var b = 0; b < bones.Length; b++ )
					capture._locals[f * bones.Length + b] = animator.GetParentSpaceBone( renderer, bones[b].Index );
			}
		}
		finally
		{
			movie.ApplyFrame( back );
		}
		return capture;
	}

	/// <summary>Reads again where the item hangs, for another item.</summary>
	public void ReadHanger( HoldMovie movie, GameObject item, int which )
	{
		var back = movie.Playhead;
		try
		{
			for ( var f = 0; f < Frames; f++ )
			{
				movie.ApplyFrame( Range.Start + MovieTime.FromFrames( f, Rate ) );
				_hanger[which][f] = item.Parent?.WorldTransform ?? Transform.Zero;
			}
		}
		finally
		{
			movie.ApplyFrame( back );
		}
	}

	/// <summary>Where an item is from the character at the start; null when it hangs from the character.</summary>
	public float[] LiesOf( HoldMovie movie, SkinnedModelRenderer renderer, GameObject item )
	{
		if ( item.IsAncestor( renderer.GameObject ) )
			return null;
		var back = movie.Playhead;
		try
		{
			movie.ApplyFrame( Range.Start );
			return Floats( _character[0].ToLocal( item.WorldTransform ) );
		}
		finally
		{
			movie.ApplyFrame( back );
		}
	}

	/// <summary>Whether anything moves: without bone tracks every frame is the same.</summary>
	public bool Moves
	{
		get
		{
			for ( var i = _parents.Length; i < _locals.Length; i++ )
			{
				if ( !_locals[i].AlmostEqual( _locals[i % _parents.Length] ) )
					return true;
			}
			return false;
		}
	}

	public void Write( string folder, SkinnedModelRenderer renderer, string title, string hangsFrom )
	{
		var rest = _bones.Select( b => b.Parent is { } p ? p.LocalTransform.ToLocal( b.LocalTransform ) : b.LocalTransform ).ToArray();
		using ( var file = new BinaryWriter( File.Create( Path.Combine( folder, "motion.f32" ) ) ) )
		{
			foreach ( var x in _locals )
				Put( file, x );
		}
		var model = renderer.Model.ResourcePath ?? "";
		HoldJson.Write( Path.Combine( folder, "motion.json" ), new
		{
			Version = 1,
			Title = title,
			Character = model.Contains( "citizen_human", StringComparison.OrdinalIgnoreCase ) || !model.Contains( "citizen", StringComparison.OrdinalIgnoreCase ) ? "human" : "citizen",
			Models = Worn( renderer ).Select( r => r.Model.ResourcePath ).Prepend( model ).ToArray(),
			// Clothes hide the parts of the body under them. As text: it has 64 bits.
			BodyGroups = $"{renderer.BodyGroups}",
			HangsFrom = hangsFrom,
			Fps = (float)Rate,
			Frames,
			From = Range.Start.Ticks,
			To = Range.End.Ticks,
			Bones = _bones.Select( ( b, i ) => new { b.Name, Parent = b.Parent?.Name ?? "", Rest = Floats( rest[i] ) } ).ToArray(),
		} );
	}

	private sealed class Times
	{
		public int From { get; set; }
		public int To { get; set; }
	}

	/// <summary>The time in the movie a folder's motion was read from; null when it does not say.</summary>
	public static MovieTimeRange? RangeOf( string folder ) =>
		HoldJson.Read<Times>( Path.Combine( folder, "motion.json" ) ) is { } t && t.To > t.From ? (MovieTime.FromTicks( t.From ), MovieTime.FromTicks( t.To )) : null;

	/// <summary>The same motion can have been moved in the movie since, or not say its time.</summary>
	public void KeepRange( string folder )
	{
		using ( var file = new BinaryWriter( File.Create( Path.Combine( folder, "place.f32" ) ) ) )
		{
			// In the character's own inches.
			foreach ( var x in _character )
				Put( file, x.WithPosition( x.Position / Math.Max( x.Scale.x, .001f ) ) );
		}
		var path = Path.Combine( folder, "motion.json" );
		if ( RangeOf( folder ) == Range || HoldJson.Read<System.Text.Json.Nodes.JsonObject>( path ) is not { } motion )
			return;
		motion["From"] = Range.Start.Ticks;
		motion["To"] = Range.End.Ticks;
		HoldJson.Write( path, motion );
	}

	/// <summary>Clothes and hair: what is merged onto the character's bones.</summary>
	public static IEnumerable<SkinnedModelRenderer> Worn( SkinnedModelRenderer renderer ) =>
		renderer.GameObject.GetComponentsInChildren<SkinnedModelRenderer>().Where( r => r != renderer && r.BoneMergeTarget == renderer && r.Model is not null );

	/// <summary>
	/// Whether the motion read is a result put into the movie before, so that the one it was made
	/// from is used again and nothing is fitted twice.
	/// </summary>
	public bool Is( HoldFrames result, MovieTimeRange full )
	{
		if ( result is null || result.Frames != Frames || result.Bones.Length == 0 )
			return false;
		var at = result.Bones.Select( n => Array.IndexOf( Names, n ) ).ToArray();
		if ( at.Any( i => i < 0 ) )
			return false;
		var compared = 0;
		for ( var f = 0; f < Frames; f += Math.Max( 1, Frames / 24 ) )
		{
			// Where it fades in or out it is partly the motion before.
			var time = Range.Start + MovieTime.FromFrames( f, Rate );
			if ( time < full.Start || time > full.End )
				continue;
			compared++;
			for ( var b = 0; b < at.Length; b++ )
			{
				// Look at turns these on top of it.
				if ( result.Bones[b].Contains( "head", StringComparison.OrdinalIgnoreCase ) || result.Bones[b].Contains( "neck", StringComparison.OrdinalIgnoreCase ) )
					continue;
				var is_ = _locals[f * Names.Length + at[b]].Rotation;
				if ( is_.Distance( result.Bone( f, b ).Rotation ) > 1.5f )
					return false;
			}
		}
		return compared > 0;
	}

	/// <summary>Whether a folder has this very motion.</summary>
	public bool Is( string folder )
	{
		var path = Path.Combine( folder, "motion.f32" );
		if ( !File.Exists( path ) || new FileInfo( path ).Length != _locals.Length * 28L )
			return false;
		using var file = new BinaryReader( File.OpenRead( path ) );
		var step = Math.Max( 1, _locals.Length / 2000 );
		for ( var i = 0; i < _locals.Length; i += step )
		{
			file.BaseStream.Position = i * 28L;
			foreach ( var v in Floats( _locals[i] ) )
			{
				if ( MathF.Abs( file.ReadSingle() - v ) > .001f )
					return false;
			}
		}
		return true;
	}

	/// <summary>Whether the movie now has the result in it, rather than the motion it was made from.</summary>
	public bool Applied( HoldMovie movie, SkinnedModelRenderer renderer, HoldFrames result )
	{
		var back = movie.Playhead;
		var animator = renderer.Scene.GetSystem<MovieBoneAnimatorSystem>();
		var at = result.Bones.Select( n => Array.IndexOf( Names, n ) ).ToArray();
		float toResult = 0f, toOwn = 0f;
		try
		{
			for ( var f = 0; f < Math.Min( Frames, result.Frames ); f += Math.Max( 1, Frames / 12 ) )
			{
				movie.ApplyFrame( Range.Start + MovieTime.FromFrames( f, Rate ) );
				for ( var b = 0; b < at.Length; b++ )
				{
					if ( at[b] < 0 )
						continue;
					var now = animator.GetParentSpaceBone( renderer, _bones[at[b]].Index ).Rotation;
					toResult += now.Distance( result.Bone( f, b ).Rotation );
					toOwn += now.Distance( _locals[f * Names.Length + at[b]].Rotation );
				}
			}
		}
		finally
		{
			movie.ApplyFrame( back );
		}
		return toResult < toOwn;
	}

	/// <summary>
	/// The result as tracks: the changed bones, and each item where its parent is at each moment.
	/// Bones in shown that the result leaves alone get their own motion back.
	/// </summary>
	public IReadOnlyList<ICompiledPropertyTrack> Tracks( HoldFrames result, IEnumerable<string> shown, SkinnedModelRenderer renderer, Guid character, Guid component, HoldMovie movie, IReadOnlyList<GameObject> items, IReadOnlyList<HashSet<string>> shownParts )
	{
		var tracks = new List<ICompiledPropertyTrack>();
		var bonesTrack = MovieClip.RootGameObject( renderer.GameObject.Name, character ).Component<SkinnedModelRenderer>( component ).Property<BoneAccessor>( "Bones" );
		var changed = new Dictionary<int, int>();
		for ( var b = 0; b < result.Bones.Length; b++ )
		{
			if ( Array.IndexOf( Names, result.Bones[b] ) is >= 0 and var i )
				changed[i] = b;
		}
		foreach ( var i in shown.Select( n => Array.IndexOf( Names, n ) ).Where( i => i >= 0 ) )
		{
			var values = new Transform[Frames];
			for ( var f = 0; f < Frames; f++ )
			{
				var own = _locals[f * Names.Length + i];
				values[f] = changed.TryGetValue( i, out var b ) ? result.Bone( f, b ).WithScale( own.Scale ) : own;
			}
			tracks.Add( bonesTrack.Property<Transform>( Names[i] ).WithSamples( Range, Rate, values ) );
		}
		for ( var which = 0; which < items.Count; which++ )
		{
			if ( items[which].IsValid() && result.Of( which ) is not null )
				AddItem( tracks, result, changed, renderer, movie, items[which], which, shownParts[which] );
		}
		return tracks;
	}

	private void AddItem( List<ICompiledPropertyTrack> tracks, HoldFrames result, Dictionary<int, int> changed, SkinnedModelRenderer renderer, HoldMovie movie, GameObject item, int which, HashSet<string> shownParts )
	{
		var itemTrack = movie.TrackOf( item );
		var hanger = HangingBone( renderer, item, out var offset );
		var positions = new Vector3[Frames];
		var rotations = new Rotation[Frames];
		for ( var f = 0; f < Frames; f++ )
		{
			var world = _character[f].ToWorld( result.Item( f, which ) );
			var parent = hanger < 0 ? _hanger[which][f] : _character[f].ToWorld( Model( f, hanger, changed, result ) ).ToWorld( offset );
			var local = parent.ToLocal( world );
			positions[f] = local.Position;
			rotations[f] = local.Rotation;
		}
		tracks.Add( itemTrack.Property<Vector3>( nameof( GameObject.LocalPosition ) ).WithSamples( Range, Rate, positions ) );
		tracks.Add( itemTrack.Property<Rotation>( nameof( GameObject.LocalRotation ) ).WithSamples( Range, Rate, rotations ) );

		shownParts.UnionWith( result.Of( which ).Parts );
		if ( shownParts.Count == 0 || item.GetComponent<SkinnedModelRenderer>() is not { Model: { } model } moving )
			return;
		var bonesTrack = movie.TrackOf( moving ).Property<BoneAccessor>( "Bones" );
		var size = SizeOf( renderer, item );
		foreach ( var name in shownParts )
		{
			if ( model.Bones.AllBones.FirstOrDefault( b => b.Name == name ) is not { } bone )
				continue;
			var part = Array.IndexOf( result.Of( which ).Parts, name );
			var values = new Transform[Frames];
			for ( var f = 0; f < Frames; f++ )
			{
				var at = part < 0 ? bone.LocalTransform : Unscaled( result.Moved( f, which, part ), size ).ToWorld( bone.LocalTransform );
				values[f] = bone.Parent is { } parent ? parent.LocalTransform.ToLocal( at ) : at;
			}
			tracks.Add( bonesTrack.Property<Transform>( name ).WithSamples( Range, Rate, values ) );
		}
	}

	/// <summary>
	/// The bone whose object the item is somewhere under, or -1, and where the item's parent is
	/// from it. Bone objects only follow the bones when the scene updates, so they are not read.
	/// </summary>
	private int HangingBone( SkinnedModelRenderer renderer, GameObject item, out Transform offset )
	{
		offset = Transform.Zero;
		for ( var above = item.Parent; above is not null && above != renderer.GameObject && above.IsAncestor( renderer.GameObject ); above = above.Parent )
		{
			if ( Array.FindIndex( Names, n => string.Equals( n, above.Name, StringComparison.OrdinalIgnoreCase ) ) is >= 0 and var bone )
				return bone;
			offset = above.LocalTransform.ToWorld( offset );
		}
		return -1;
	}

	private Transform Model( int frame, int bone, Dictionary<int, int> changed, HoldFrames result )
	{
		var x = Transform.Zero;
		for ( var b = bone; b >= 0; b = _parents[b] )
		{
			var local = _locals[frame * Names.Length + b];
			if ( changed.TryGetValue( b, out var k ) )
				local = result.Bone( frame, k ).WithScale( local.Scale );
			x = local.ToWorld( x );
		}
		return x;
	}

	private static void Put( BinaryWriter file, Transform x )
	{
		foreach ( var v in Floats( x ) )
			file.Write( v );
	}

	public static float[] Floats( Transform x ) => new[] { x.Position.x, x.Position.y, x.Position.z, x.Rotation.x, x.Rotation.y, x.Rotation.z, x.Rotation.w };

	/// <summary>How large an item is next to the character that holds it.</summary>
	public static Vector3 SizeOf( SkinnedModelRenderer renderer, GameObject item ) => item.WorldScale / Math.Max( renderer.WorldScale.x, .001f );

	/// <summary>A move in inches as the bones of a model of that size have it.</summary>
	private static Transform Unscaled( Transform moved, Vector3 size ) => 
		new( new Vector3( moved.Position.x / Sure( size.x ), moved.Position.y / Sure( size.y ), moved.Position.z / Sure( size.z ) ),
			// Turned the other way round about the axes a mirrored model has turned over.
			new Rotation( moved.Rotation.x * MathF.Sign( Sure( size.y ) * Sure( size.z ) ), moved.Rotation.y * MathF.Sign( Sure( size.x ) * Sure( size.z ) ), moved.Rotation.z * MathF.Sign( Sure( size.x ) * Sure( size.y ) ), moved.Rotation.w ) );

	private static float Sure( float v ) => MathF.Abs( v ) < .001f ? .001f : v;

	/// <summary>The shape of any model, also one that is mounted from another game, as a GLB.</summary>
	public static void WriteShape( Model model, Vector3 scale, string path )
	{
		var vertices = model.GetVertices();
		var indices = model.GetIndices();
		if ( vertices is null || indices is null || indices.Length < 3 )
			throw new InvalidOperationException( "This model has no mesh to hold." );
		using var data = new MemoryStream();
		var bytes = new BinaryWriter( data );
		Vector3 low = float.MaxValue, high = float.MinValue;
		foreach ( var vertex in vertices )
		{
			// Metres, Y up; the reader turns it back.
			var p = vertex.Position * scale * .0254f;
			var v = new Vector3( p.x, p.z, -p.y );
			bytes.Write( v.x );
			bytes.Write( v.y );
			bytes.Write( v.z );
			low = Vector3.Min( low, v );
			high = Vector3.Max( high, v );
		}
		var uvs = (int)data.Length;
		foreach ( var vertex in vertices )
		{
			bytes.Write( vertex.TexCoord0.x );
			bytes.Write( vertex.TexCoord0.y );
		}
		var triangles = (int)data.Length;
		foreach ( var i in indices )
			bytes.Write( i );
		var end = (int)data.Length;
		var picture = Picture( model );
		if ( picture is not null )
			bytes.Write( picture );
		var length = (int)data.Length;
		while ( data.Length % 4 != 0 )
			bytes.Write( (byte)0 );

		var views = new List<object>
		{
			new { buffer = 0, byteOffset = 0, byteLength = uvs },
			new { buffer = 0, byteOffset = uvs, byteLength = triangles - uvs },
			new { buffer = 0, byteOffset = triangles, byteLength = end - triangles },
		};
		var gltf = new Dictionary<string, object>
		{
			["asset"] = new { version = "2.0", generator = "Hold item" },
			["scene"] = 0,
			["scenes"] = new[] { new { nodes = new[] { 0 } } },
			["nodes"] = new[] { new { mesh = 0, name = Path.GetFileNameWithoutExtension( path ) } },
			["meshes"] = new[] { new { primitives = new[] { new { attributes = new { POSITION = 0, TEXCOORD_0 = 1 }, indices = 2, material = 0 } } } },
			["materials"] = new object[] { picture is null ? new { name = "item" } : new { name = "item", pbrMetallicRoughness = new { baseColorTexture = new { index = 0 } } } },
			["accessors"] = new object[]
			{
				new { bufferView = 0, componentType = 5126, count = vertices.Length, type = "VEC3", min = new[] { low.x, low.y, low.z }, max = new[] { high.x, high.y, high.z } },
				new { bufferView = 1, componentType = 5126, count = vertices.Length, type = "VEC2" },
				new { bufferView = 2, componentType = 5125, count = indices.Length, type = "SCALAR" },
			},
			["bufferViews"] = views,
			["buffers"] = new[] { new { byteLength = data.Length } },
		};
		if ( picture is not null )
		{
			views.Add( new { buffer = 0, byteOffset = end, byteLength = length - end } );
			gltf["images"] = new[] { new { bufferView = 3, mimeType = "image/png" } };
			gltf["textures"] = new[] { new { source = 0 } };
		}
		var text = Encoding.UTF8.GetBytes( JsonSerializer.Serialize( gltf ) );
		var padded = (text.Length + 3) / 4 * 4;
		using var file = new BinaryWriter( File.Create( path ) );
		file.Write( 0x46546C67u );
		file.Write( 2u );
		file.Write( (uint)(12 + 8 + padded + 8 + data.Length) );
		file.Write( (uint)padded );
		file.Write( 0x4E4F534Au );
		file.Write( text );
		for ( var i = text.Length; i < padded; i++ )
			file.Write( (byte)' ' );
		file.Write( (uint)data.Length );
		file.Write( 0x004E4942u );
		file.Write( data.ToArray() );
	}

	/// <summary>
	/// The colour texture of a model with one material, for Toolgun's window; null for others and
	/// where it cannot be read, which only leaves the item in one colour there.
	/// </summary>
	private static byte[] Picture( Model model )
	{
		if ( model.Materials.Length != 1 || model.Materials[0]?.GetTexture( "g_tColor" ) is not { IsValid: true } texture )
			return null;
		try
		{
			// A smaller level is enough there.
			var level = 0;
			while ( texture.Width >> level > 1024 && level < texture.Mips - 1 )
				level++;
			using var bitmap = texture.GetBitmap( level );
			return bitmap?.ToPng();
		}
		catch ( Exception e )
		{
			Log.Info( $"Hold item: the texture of {model.ResourcePath} could not be read ({e.Message})." );
			return null;
		}
	}
}

/// <summary>result.json and result.f32 together.</summary>
public sealed class HoldFrames
{
	public HoldResult Info { get; private set; }
	public int Frames => Info.Frames;
	public string[] Bones => Info.Bones;

	private float[] _data, _more;
	private int _moreRow;

	/// <summary>What was made of the first or the second item, or null.</summary>
	public HoldItemResult Of( int which ) => which == 0 ? Info : Info.Other;

	public static HoldFrames Read( string folder )
	{
		if ( HoldJson.Read<HoldResult>( Path.Combine( folder, "result.json" ) ) is not { Frames: > 0 } info )
			return null;
		try
		{
			var bytes = File.ReadAllBytes( Path.Combine( folder, "result.f32" ) );
			if ( bytes.Length != info.Frames * (info.Bones.Length + 1) * 28 )
				return null;
			var data = new float[bytes.Length / 4];
			Buffer.BlockCopy( bytes, 0, data, 0, bytes.Length );
			var row = (info.Other is null ? 0 : 1) + info.Parts.Length + (info.Other?.Parts.Length ?? 0);
			var more = new float[info.Frames * row * 7];
			if ( row > 0 )
			{
				bytes = File.ReadAllBytes( Path.Combine( folder, "more.f32" ) );
				if ( bytes.Length != more.Length * 4 )
					return null;
				Buffer.BlockCopy( bytes, 0, more, 0, bytes.Length );
			}
			return new HoldFrames { Info = info, _data = data, _more = more, _moreRow = row };
		}
		catch ( IOException )
		{
			return null;
		}
	}

	/// <summary>The item in the character's space.</summary>
	public Transform Item( int frame, int which = 0 ) => which == 0 ? At( _data, frame * (Bones.Length + 1) ) : At( _more, frame * _moreRow );

	/// <summary>How a part is moved from its place, in the space of the item's model.</summary>
	public Transform Moved( int frame, int which, int part ) =>
		At( _more, frame * _moreRow + (Info.Other is null ? 0 : 1) + (which == 0 ? 0 : Info.Parts.Length) + part );

	/// <summary>The axes adjustments are along, in the character's space.</summary>
	public Transform Axes( int frame, int which = 0 )
	{
		var p = Of( which ).Placed;
		var placed = new Transform( new Vector3( p[0], p[1], p[2] ), new Rotation( p[3], p[4], p[5], p[6] ) );
		return Item( frame, which ).ToWorld( placed.ToLocal( Transform.Zero ) );
	}
	public Transform Bone( int frame, int bone ) => At( _data, frame * (Bones.Length + 1) + 1 + bone );

	private static Transform At( float[] data, int row )
	{
		var o = row * 7;
		return new Transform( new Vector3( data[o], data[o + 1], data[o + 2] ), new Rotation( data[o + 3], data[o + 4], data[o + 5], data[o + 6] ) );
	}
}
