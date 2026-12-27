using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.RegularExpressions;
using Sandbox;

namespace HoldItem;

/// <summary>
/// Hands and heads by the words of their bones' names, for characters of any game: hand_L,
/// LeftHand, mixamorig:LeftHand, lHand, ValveBiped.Bip01_L_Hand. Toolgun's hand_rig_build goes
/// by the same words.
/// </summary>
public static class HoldBones
{
	private static readonly Regex Word = new( @"\d+|[A-Z]*[a-z]+|[A-Z]+" );

	/// <summary>Bones with one of these help a hand or mark a place at it.</summary>
	private static readonly HashSet<string> Helper = new()
	{
		"ik", "ctrl", "cntrl", "control", "mch", "org", "drv", "master", "tweak", "vis", "pole", "target", "end", "helper", "twist",
		"hold", "attach", "attachment", "widget", "parent", "socket", "nub", "weapon",
	};

	private static readonly Dictionary<Model, (BoneCollection.Bone Left, BoneCollection.Bone Right)> _hands = new();

	private static string[] Words( string name ) => Word.Matches( name ).Select( m => m.Value.ToLowerInvariant() ).ToArray();

	private static bool IsSide( string word, bool left ) => left ? word is "l" or "left" or "lt" or "lefthand" : word is "r" or "right" or "rt" or "righthand";

	/// <summary>A hand of a character, or null.</summary>
	public static BoneCollection.Bone Hand( Model model, bool left )
	{
		if ( !_hands.TryGetValue( model, out var hands ) )
			_hands[model] = hands = (Find( model, true ), Find( model, false ));
		return left ? hands.Left : hands.Right;
	}

	/// <summary>Of several, such as the hand and its fingers in LeftHandThumb1, the one all others hang from.</summary>
	private static BoneCollection.Bone Find( Model model, bool left )
	{
		var bones = model.Bones.AllBones;
		static bool Under( BoneCollection.Bone bone, BoneCollection.Bone top )
		{
			for ( var above = bone.Parent; above is not null; above = above.Parent )
			{
				if ( above == top )
					return true;
			}
			return false;
		}
		return bones.Where( b => Words( b.Name ) is var words && words.Any( w => w is "hand" or "wrist" or "lefthand" or "righthand" ) && words.Any( w => IsSide( w, left ) ) && !words.Any( Helper.Contains ) )
			.MaxBy( hand => bones.Count( b => Under( b, hand ) ) );
	}

	/// <summary>The middle of a hand, between the wrist and where its fingers start.</summary>
	public static Vector3? Palm( SkinnedModelRenderer renderer, bool left )
	{
		if ( Hand( renderer.Model, left ) is not { } hand || !renderer.TryGetBoneTransform( hand, out var wrist ) )
			return null;
		if ( renderer.TryGetBoneTransform( left ? "finger_middle_0_L" : "finger_middle_0_R", out var middle ) )
			return (wrist.Position + middle.Position) * .5f;
		var (sum, count) = (Vector3.Zero, 0);
		foreach ( var finger in hand.Children )
		{
			if ( finger.Children.Count > 0 && renderer.TryGetBoneTransform( finger, out var start ) )
				(sum, count) = (sum + start.Position, count + 1);
		}
		return count == 0 ? wrist.Position : (wrist.Position + sum / count) * .5f;
	}

	/// <summary>The head: head, mixamorig:Head, ValveBiped.Bip01_Head1. Null without one.</summary>
	public static BoneCollection.Bone Head( Model model ) =>
		Named( model, "head" ) ?? model.Bones.AllBones.FirstOrDefault( b => b.Parent is not null && b.Name.Contains( "head", StringComparison.OrdinalIgnoreCase ) );

	/// <summary>The bone with that name, or else the first whose last word it is.</summary>
	private static BoneCollection.Bone Named( Model model, string name )
	{
		var bones = model.Bones.AllBones;
		return bones.FirstOrDefault( b => b.Name.Equals( name, StringComparison.OrdinalIgnoreCase ) )
			?? bones.FirstOrDefault( b => Words( b.Name ) is var words && words.LastOrDefault( w => !char.IsDigit( w[0] ) ) == name && !words.Any( Helper.Contains ) );
	}

	/// <summary>
	/// How the body is turned in the pose it was built in. It stands and looks along X, but some
	/// characters of Left 4 Dead lie.
	/// </summary>
	public static Rotation Built( Model model )
	{
		if ( Hand( model, true )?.Parent?.Parent is not { } left || Hand( model, false )?.Parent?.Parent is not { } right || Head( model ) is not { } head || (Named( model, "pelvis" ) ?? Named( model, "hips" )) is not { } hips )
			return Rotation.Identity;
		static Vector3 At( BoneCollection.Bone bone ) => bone.LocalTransform.Position;
		var up = Quarter( At( head ) - At( hips ) );
		// One that bends over or goes on all fours stands: its feet are not opposite its head.
		var feet = model.Bones.AllBones.Where( b => Words( b.Name ).Any( w => w is "foot" or "ankle" ) && !Words( b.Name ).Any( Helper.Contains ) ).Select( At ).ToArray();
		if ( up == Vector3.Up || feet.Length == 0 || (At( hips ) - feet.Aggregate( Vector3.Zero, ( a, b ) => a + b ) / feet.Length).Normal.Dot( up ) < .7f )
			return Rotation.Identity;
		var forward = Quarter( Vector3.Cross( At( left ) - At( right ), up ) );
		return forward.Dot( up ) == 0f ? Rotation.LookAt( forward, up ) : Rotation.Identity;
	}

	/// <summary>The axis a direction is nearest to.</summary>
	private static Vector3 Quarter( Vector3 v )
	{
		var (x, y, z) = (MathF.Abs( v.x ), MathF.Abs( v.y ), MathF.Abs( v.z ));
		return x >= y && x >= z ? new Vector3( MathF.Sign( v.x ), 0, 0 ) : y >= z ? new Vector3( 0, MathF.Sign( v.y ), 0 ) : new Vector3( 0, 0, MathF.Sign( v.z ) );
	}

	/// <summary>Whether what hangs from it is in a hand: a hand, or a bone made to hold something.</summary>
	public static bool Holds( string bone ) =>
		bone.StartsWith( "hold", StringComparison.OrdinalIgnoreCase ) || bone.Contains( "hand", StringComparison.OrdinalIgnoreCase )
			// Source: Anim_Attachment_RH, and weapon_bone in Left 4 Dead.
			|| Words( bone ) is var words && (words.Contains( "attachment" ) && words.Any( w => w is "lh" or "rh" ) || words.Contains( "weapon" ) && words.Contains( "bone" ));

	/// <summary>Whether a bone is one of the left side.</summary>
	public static bool OnLeft( string bone ) => Words( bone ).Any( w => w == "lh" || IsSide( w, true ) );
}
