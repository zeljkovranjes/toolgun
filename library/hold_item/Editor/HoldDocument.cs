using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace HoldItem;

/// <summary>What is set for one character's hold: hold.json, which Toolgun reads and writes too.</summary>
public sealed class HoldDocument : HoldSettings
{
	/// <summary>2 for what a Toolgun before 0.1.49 would leave out.</summary>
	public int Version => Other is not null || With is not null || New || Other is { New: true } ? 2 : 1;
	public int Revision { get; set; }

	/// <summary>Counts how often hands were kept with an item: what was set before is in the item's file since.</summary>
	public int Kept { get; set; }

	/// <summary>A second item, for the hand the first one leaves free, or null.</summary>
	[JsonIgnore( Condition = JsonIgnoreCondition.WhenWritingNull )]
	public HoldSettings Other { get; set; }

	/// <summary>The folder's name of who carries the item too, or null.</summary>
	[JsonIgnore( Condition = JsonIgnoreCondition.WhenWritingNull )]
	public string With { get; set; }
}

/// <summary>What is set for one item.</summary>
public class HoldSettings
{
	public string Item { get; set; } = "";

	/// <summary>Where it is from the character when nobody has it: position, then rotation. Null for one that hangs from the character.</summary>
	[JsonIgnore( Condition = JsonIgnoreCondition.WhenWritingNull )]
	public float[] Lies { get; set; }
	[JsonIgnore( Condition = JsonIgnoreCondition.WhenWritingNull )]
	public string Main { get; set; }
	public float Calm { get; set; } = .4f;
	public float Weight { get; set; } = .3f;
	public float Head { get; set; } = .7f;

	/// <summary>How far an item in one hand is rolled until its top is up, 0 to 1; null lets Toolgun decide.</summary>
	[JsonIgnore( Condition = JsonIgnoreCondition.WhenWritingNull )]
	public float? Upright { get; set; }

	/// <summary>Inches the hand further out on the item is moved along it.</summary>
	public float Front { get; set; }
	public HoldAdjust Adjust { get; set; } = new();
	public List<HoldBlock> Blocks { get; set; } = new();
	public List<HoldMoment> Moments { get; set; } = new();
	public List<HoldAction> Actions { get; set; } = new();
	public List<HoldPartMove> Parts { get; set; } = new();

	protected internal bool New => Actions.Count + Parts.Count > 0 || Upright is not null || Adjust.New || Blocks.Any( b => b.Adjust is { New: true } || b.Rest is not (null or "" or "fall") ) || Moments.Any( m => m.Adjust is { New: true } );

	/// <summary>All that is set for one hand is for the other from now on.</summary>
	public void SwapHands()
	{
		static string Swap( string hand ) => hand switch { "left" => "right", "right" => "left", _ => hand };
		static void Turn( HoldAdjust a )
		{
			(a.Left, a.Right) = (a.Right, a.Left);
			foreach ( var hand in new[] { a.Left, a.Right } )
			{
				// Outwards stays outwards.
				hand.Move[1] = -hand.Move[1];
				(hand.Turn[0], hand.Turn[2]) = (-hand.Turn[0], -hand.Turn[2]);
			}
		}
		Turn( Adjust );
		foreach ( var b in Blocks )
		{
			b.Kind = Swap( b.Kind );
			Turn( b.Adjust );
		}
		foreach ( var m in Moments )
			Turn( m.Adjust );
		foreach ( var a in Actions )
		{
			a.Side = Swap( a.Side );
			(a.Spot[1], a.Out[1]) = (-a.Spot[1], -a.Out[1]);
			(a.Turn[0], a.Turn[2]) = (-a.Turn[0], -a.Turn[2]);
		}
		foreach ( var p in Parts )
			p.Hand = Swap( p.Hand );
	}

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
	public float Ease { get; set; } = .5f;
	public float Sure { get; set; } = 1f;
	public HoldAdjust Adjust { get; set; } = new();

	/// <summary>Where it is while nothing holds it: fall, stay, back, hip or shoulders.</summary>
	public string Rest { get; set; } = "fall";
}

/// <summary>A hand goes somewhere for a moment and comes back.</summary>
public sealed class HoldAction
{
	public float At { get; set; }
	public float Stay { get; set; } = .2f;
	public float Ease { get; set; } = .3f;
	public string Side { get; set; } = "left";

	/// <summary>item, hip, chest or back.</summary>
	public string Place { get; set; } = "item";
	public float[] Spot { get; set; } = new float[3];
	public float[] Out { get; set; } = new float[3];
	public float[] Turn { get; set; } = new float[3];
	public float Close { get; set; }

	/// <summary>Moves with one number above 0 were made together, such as a reload.</summary>
	[JsonIgnore( Condition = JsonIgnoreCondition.WhenWritingDefault )]
	public int Group { get; set; }
}

/// <summary>A part of the item leaves its place for a while: by itself, or in a hand.</summary>
public sealed class HoldPartMove
{
	public string Part { get; set; } = "";
	public float At { get; set; }
	public float Stay { get; set; } = .1f;
	public float Ease { get; set; } = .08f;
	[JsonIgnore( Condition = JsonIgnoreCondition.WhenWritingNull )]
	public string Hand { get; set; }
	public float[] Move { get; set; } = new float[3];
	public float[] Turn { get; set; } = new float[3];
	[JsonIgnore( Condition = JsonIgnoreCondition.WhenWritingDefault )]
	public int Group { get; set; }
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

	/// <summary>The index finger at the trigger: auto, on or along.</summary>
	public string Trigger { get; set; } = "auto";

	[JsonIgnore]
	public bool Any => Move.Concat( Turn ).Any( v => v != 0 ) || Left.Changed || Right.Changed || Left.Elbow != 0 || Right.Elbow != 0 || Trigger is not (null or "" or "auto");

	/// <summary>Whether a Toolgun before 0.1.49 would leave out some of it.</summary>
	[JsonIgnore]
	public bool New => Trigger is not (null or "" or "auto") || Left.Fingers.Concat( Right.Fingers ).Any( v => v != 0 );
}

public sealed class HoldHand
{
	public float[] Move { get; set; } = new float[3];
	public float[] Turn { get; set; } = new float[3];
	public float Close { get; set; }
	public float Elbow { get; set; }

	/// <summary>Opens or closes one finger: thumb, index, middle, ring, little.</summary>
	public float[] Fingers { get; set; } = new float[5];

	/// <summary>Whether the hand on the item is changed by it.</summary>
	[JsonIgnore]
	public bool Changed => Close != 0 || Move.Any( v => v != 0 ) || Turn.Any( v => v != 0 ) || Fingers.Any( v => v != 0 );
}

/// <summary>What Toolgun made of it: result.json.</summary>
public sealed class HoldResult : HoldItemResult
{
	public int Version { get; set; }
	public int Revision { get; set; }
	public int Frames { get; set; }
	public float Fps { get; set; }
	public string[] Bones { get; set; } = Array.Empty<string>();

	/// <summary>Inches two who carry it would have to stand further apart, or below 0 closer.</summary>
	public float Apart { get; set; }
	public HoldItemResult Other { get; set; }
}

/// <summary>What was made of one item.</summary>
public class HoldItemResult
{
	public string Main { get; set; }
	public float WorstGap { get; set; }
	public bool HasTrigger { get; set; }
	public float Upright { get; set; }

	/// <summary>The item's model in the item's own axes: position, then rotation.</summary>
	public float[] Placed { get; set; } = { 0, 0, 0, 0, 0, 0, 1 };
	public string[] Parts { get; set; } = Array.Empty<string>();
	public List<Span> Blocks { get; set; } = new();
	public List<Span> Marks { get; set; } = new();

	public sealed class Span
	{
		public float From { get; set; }
		public float To { get; set; }
		public string Kind { get; set; }
		public string Rest { get; set; } = "fall";
		public float Ease { get; set; }
		public float Sure { get; set; }
		public string Side { get; set; }
		public float Value { get; set; }
	}
}

/// <summary>What of an item can move by itself, for Toolgun.</summary>
public sealed class ItemParts
{
	public ItemPart[] Parts { get; set; }
}

public sealed class ItemPart
{
	public string Name { get; set; }

	/// <summary>Where it is fixed, inches in the space of the model as large as it is in the scene.</summary>
	public float[] At { get; set; }
}

public static class HoldJson
{
	public static float[] Three( Vector3 v ) => new[] { v.x, v.y, v.z };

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
