// Written by Toolgun's full body. Exporting again replaces this file.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json.Serialization;

namespace Sandbox;

/// <summary>A limb of a creature, as Toolgun lists them in NAME.limbs.json beside the model.</summary>
public sealed class ToolgunLimb
{
	/// <summary>"front-left leg", "left claw", "tail".</summary>
	[JsonPropertyName( "name" )] public string Name { get; set; }

	/// <summary>head, arm, leg, wing, antenna, tail or other.</summary>
	[JsonPropertyName( "role" )] public string Role { get; set; }

	/// <summary>left, right or middle.</summary>
	[JsonPropertyName( "side" )] public string Side { get; set; }

	/// <summary>The bone it begins with.</summary>
	[JsonPropertyName( "bone" )] public string Bone { get; set; }

	[JsonPropertyName( "end_bone" )] public string EndBone { get; set; }

	[JsonPropertyName( "bones" )] public List<string> Bones { get; set; } = new();

	/// <summary>Inches.</summary>
	[JsonPropertyName( "length_in" )] public float Length { get; set; }

	/// <summary>Kilograms, 0 when the model has no ragdoll there.</summary>
	[JsonPropertyName( "mass_kg" )] public float Mass { get; set; }

	[JsonPropertyName( "stands" )] public bool Stands { get; set; }

	/// <summary>What ToolgunGibs.TakeOff takes; empty when it does not come off.</summary>
	[JsonPropertyName( "gib_part" )] public string GibPart { get; set; }

	[JsonPropertyName( "gib_groups" )] public List<string> GibGroups { get; set; } = new();

	/// <summary>The bones its ragdoll bodies are on.</summary>
	[JsonPropertyName( "bodies" )] public List<string> Bodies { get; set; } = new();
}

/// <summary>
/// Reads which limb is which. Keep what Of gives: it reads the file each time. To publish a game that uses it, add
/// *.limbs.json to the project's resource files.
/// </summary>
public static class ToolgunLimbs
{
	public const int Version = 1;

	private sealed class Listed
	{
		[JsonPropertyName( "version" )] public int Version { get; set; }
		[JsonPropertyName( "limbs" )] public List<ToolgunLimb> Limbs { get; set; } = new();
	}

	/// <summary>The model's limbs; none when Toolgun made no list of them.</summary>
	public static List<ToolgunLimb> Of( Model model )
	{
		var path = model?.ResourcePath;
		if ( string.IsNullOrEmpty( path ) || !path.EndsWith( ".vmdl", StringComparison.OrdinalIgnoreCase ) ) return new();
		// The list's name is in lower case whatever the model's is; its folder may not be.
		var file = path[..^5].ToLowerInvariant() + ".limbs.json";
		if ( !FileSystem.Mounted.FileExists( file ) )
		{
			var name = path.Replace( '\\', '/' ).LastIndexOf( '/' ) + 1;
			file = path[..name] + file[name..];
		}
		var list = FileSystem.Mounted.ReadJsonOrDefault<Listed>( file, null );
		return list is { Version: Version } ? list.Limbs : new();
	}

	/// <summary>The limb a bone is on, such as the one a shot hit; null for the body itself.</summary>
	public static ToolgunLimb WithBone( this IEnumerable<ToolgunLimb> limbs, string bone ) =>
		limbs.FirstOrDefault( l => l.Bones.Contains( bone, StringComparer.OrdinalIgnoreCase ) );
}
