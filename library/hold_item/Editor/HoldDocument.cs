using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace HoldItem;

/// <summary>What is set for one character's hold: hold.json, which Toolgun reads and writes too.</summary>
public sealed class HoldDocument
{
	public int Version { get; set; } = 1;
	public int Revision { get; set; }
	public string Item { get; set; } = "";
	[JsonIgnore( Condition = JsonIgnoreCondition.WhenWritingNull )]
	public string Main { get; set; }
	public float Calm { get; set; } = .4f;
	public float Weight { get; set; } = .3f;
	public float Head { get; set; } = .7f;

	/// <summary>Inches the hand further out on the item is moved along it.</summary>
	public float Front { get; set; }
	public HoldAdjust Adjust { get; set; } = new();
	public List<HoldBlock> Blocks { get; set; } = new();
	public List<HoldMoment> Moments { get; set; } = new();

	/// <summary>The block at a time, or null while Toolgun chooses the blocks.</summary>
	public HoldBlock BlockAt( float seconds ) => Blocks.FirstOrDefault( b => seconds < b.To ) ?? Blocks.LastOrDefault();

	public float StartOf( HoldBlock block )
	{
		var i = Blocks.IndexOf( block );
		return i > 0 ? Blocks[i - 1].To : 0f;
	}
}

public sealed class HoldBlock
{
	public float To { get; set; }
	public string Kind { get; set; } = "both";
	public float Ease { get; set; } = .35f;
	public float Sure { get; set; } = 1f;
	public HoldAdjust Adjust { get; set; } = new();
}

public sealed class HoldMoment
{
	public float At { get; set; }
	public float Width { get; set; } = .3f;
	public HoldAdjust Adjust { get; set; } = new();
}

/// <summary>Moves in inches and turns in degrees, both along the item's own axes.</summary>
public class HoldAdjust
{
	public float[] Move { get; set; } = new float[3];
	public float[] Turn { get; set; } = new float[3];
	public HoldHand Left { get; set; } = new();
	public HoldHand Right { get; set; } = new();
}

public sealed class HoldHand
{
	public float[] Move { get; set; } = new float[3];
	public float[] Turn { get; set; } = new float[3];
	public float Close { get; set; }
	public float Elbow { get; set; }
}

/// <summary>What Toolgun made of it: result.json.</summary>
public sealed class HoldResult
{
	public int Version { get; set; }
	public int Revision { get; set; }
	public int Frames { get; set; }
	public float Fps { get; set; }
	public string Main { get; set; }
	public float WorstGap { get; set; }

	/// <summary>The item's model in the item's own axes: position, then rotation.</summary>
	public float[] Placed { get; set; } = { 0, 0, 0, 0, 0, 0, 1 };
	public string[] Bones { get; set; } = Array.Empty<string>();
	public List<Span> Blocks { get; set; } = new();
	public List<Span> Marks { get; set; } = new();

	public sealed class Span
	{
		public float From { get; set; }
		public float To { get; set; }
		public string Kind { get; set; }
		public float Ease { get; set; }
		public float Sure { get; set; }
		public string Side { get; set; }
		public float Value { get; set; }
	}
}

public static class HoldJson
{
	private static readonly JsonSerializerOptions Options = new() { WriteIndented = true, PropertyNameCaseInsensitive = true };

	/// <summary>Null when the file is missing or half written.</summary>
	public static T Read<T>( string path ) where T : class
	{
		try
		{
			if ( !File.Exists( path ) )
				return null;
			// Toolgun may put a new one in its place meanwhile.
			using var file = new FileStream( path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete );
			return JsonSerializer.Deserialize<T>( file, Options );
		}
		catch ( Exception e ) when ( e is IOException or JsonException or UnauthorizedAccessException )
		{
			return null;
		}
	}

	/// <summary>Written beside and moved into place, so whoever watches never reads half of it.</summary>
	public static void Write( string path, object value )
	{
		var next = path + ".new";
		File.WriteAllText( next, JsonSerializer.Serialize( value, Options ) );
		for ( var tries = 0; ; tries++ )
		{
			try
			{
				File.Move( next, path, true );
				return;
			}
			catch ( Exception e ) when ( tries < 20 && (e is IOException or UnauthorizedAccessException) )
			{
				// On Windows it cannot be replaced in the moment Toolgun reads it.
				System.Threading.Thread.Sleep( 5 );
			}
		}
	}
}
