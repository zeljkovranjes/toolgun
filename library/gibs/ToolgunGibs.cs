// Written by Toolgun's Gibs. Exporting again replaces this file.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;

namespace Sandbox;

/// <summary>
/// The parts a character comes apart into, made by Toolgun.
/// </summary>
[AssetType( Name = "Gibs", Extension = "gibs", Category = "Toolgun" )]
public sealed class ToolgunGibSet : GameResource
{
	/// <summary>The character in its parts: a body group for each piece.</summary>
	[Property] public Model Model { get; set; }

	[Property] public List<ToolgunGibPart> Parts { get; set; } = new();
}

public enum ToolgunGibTime
{
	/// <summary>Only when the character dies.</summary>
	Death,
	/// <summary>When it is shot enough, dead or alive.</summary>
	Shot,
}

public sealed class ToolgunGibPart
{
	[Property] public string Name { get; set; }

	/// <summary>The bone it hangs from.</summary>
	[Property] public string Bone { get; set; }

	/// <summary>The part it is on, by its place in the list; -1 for the body.</summary>
	[Property] public int On { get; set; } = -1;

	[Property] public ToolgunGibTime ComesOff { get; set; }

	[Property] public List<ToolgunGibPiece> Pieces { get; set; } = new();
}

public sealed class ToolgunGibPiece
{
	/// <summary>Its body group in the model.</summary>
	[Property] public string Group { get; set; }

	[Property] public string Bone { get; set; }

	/// <summary>Kilograms.</summary>
	[Property] public float Mass { get; set; } = 1;

	[Property] public Surface Surface { get; set; }

	[Property] public List<ToolgunGibHull> Hulls { get; set; } = new();
}

public sealed class ToolgunGibHull
{
	[Property] public string Bone { get; set; }

	/// <summary>In the bone's space.</summary>
	[Property] public List<Vector3> Points { get; set; } = new();
}

/// <summary>
/// Makes a character come apart: a limb when it is shot off, all of it when it dies. Works by itself with anything
/// that sends s&amp;box's damage events, such as the players and NPCs of Sandbox. A character without health of its
/// own takes a Gibs Health beside this. Your own code can also call Hit, TakeOff, BreakApart and Restore.
/// </summary>
[Title( "Gibs" ), Category( "Toolgun" ), Icon( "scatter_plot" )]
public sealed class ToolgunGibs : Component, Component.IDamageable.IEvents
{
	public enum BreakRule
	{
		/// <summary>Every death breaks it apart.</summary>
		Always,
		/// <summary>Explosions and very hard hits do; other deaths leave a ragdoll.</summary>
		HardHits,
		/// <summary>Never: only limbs come off.</summary>
		Never,
	}

	/// <summary>The .gibs file Toolgun wrote beside the model.</summary>
	[Property] public ToolgunGibSet Gibs { get; set; }

	/// <summary>The character's renderer; the first one with a skeleton when empty.</summary>
	[Property] public SkinnedModelRenderer Body { get; set; }

	[Property, Group( "Dying" )] public BreakRule Break { get; set; } = BreakRule.HardHits;

	/// <summary>A hit this strong is a very hard one.</summary>
	[Property, Group( "Dying" ), ShowIf( nameof( Break ), BreakRule.HardHits )] public float HardHit { get; set; } = 80;

	[Property, Group( "Limbs" )] public bool LimbsComeOff { get; set; } = true;

	/// <summary>The damage a limb takes before it comes off.</summary>
	[Property, Group( "Limbs" ), ShowIf( nameof( LimbsComeOff ), true )] public float LimbHealth { get; set; } = 50;

	/// <summary>How hard the pieces are thrown, in inches a second.</summary>
	[Property, Group( "Pieces" )] public float Throw { get; set; } = 160;

	/// <summary>Seconds until a piece is removed; 0 for never.</summary>
	[Property, Group( "Pieces" )] public float Lifetime { get; set; } = 20;

	/// <summary>Made where a part comes off, such as a burst of blood or sparks.</summary>
	[Property, Group( "Pieces" )] public GameObject Effect { get; set; }

	/// <summary>Which parts are gone, a bit each.</summary>
	[Sync( SyncFlags.FromHost ), Change( nameof( OnGoneChanged ) )] public ulong Gone { get; private set; }

	/// <summary>It has come apart. Someone who joins later sees it gone, without the pieces.</summary>
	[Sync( SyncFlags.FromHost ), Change( nameof( OnGoneChanged ) )] public bool Broken { get; private set; }

	private readonly Dictionary<int, float> _hurt = new();
	private SkinnedModelRenderer _parted;
	// The pieces were made here: the break may come before or after Broken does.
	private bool _broken;

	protected override void OnStart() => Show();

	protected override void OnDestroy()
	{
		if ( _parted.IsValid() )
			_parted.GameObject.Destroy();
	}

	private SkinnedModelRenderer FindBody()
	{
		if ( !Body.IsValid() )
			Body = GameObject.GetComponentsInChildren<SkinnedModelRenderer>( true ).FirstOrDefault( r => r != _parted && r.Model is not null && !r.BoneMergeTarget.IsValid() );
		return Body;
	}

	/// <summary>
	/// Breaks the whole character apart. Parts already gone stay gone. Call it on the host.
	/// </summary>
	public void BreakApart( Vector3 from, Vector3 push = default )
	{
		if ( _broken || Broken || !Ready ) return;
		BroadcastBreak( from, push );
		Broken = true;
	}

	/// <summary>
	/// Puts the character back together, for one that is used again. Call it on the host.
	/// </summary>
	public void Restore()
	{
		_hurt.Clear();
		Gone = 0;
		Broken = false;
		(GetComponentInChildren<ToolgunGibsHealth>( true ) ?? GetComponentInParent<ToolgunGibsHealth>( true ))?.Refill();
		BroadcastRestore();
	}

	[Rpc.Broadcast( NetFlags.HostOnly )]
	private void BroadcastRestore() => PutBack();

	private void PutBack()
	{
		_broken = false;
		if ( _parted.IsValid() )
			_parted.GameObject.Destroy();
		_parted = null;
		if ( !FindBody().IsValid() ) return;
		Body.RenderOptions.Game = true;
		foreach ( var worn in Worn( Body ) )
			worn.RenderOptions.Game = true;
	}

	/// <summary>
	/// Takes one part off, with all that hangs from it. Call it on the host.
	/// </summary>
	public bool TakeOff( string part, Vector3 push = default )
	{
		if ( _broken || Broken || !Ready ) return false;
		var index = Gibs.Parts.FindIndex( p => string.Equals( p.Name, part, StringComparison.OrdinalIgnoreCase ) );
		if ( index < 0 || Gibs.Parts[index].On < 0 || IsGone( index ) ) return false;
		TakeOff( index, push );
		return true;
	}

	private bool Ready => Gibs is not null && Gibs.Model is not null && Gibs.Parts.Count > 0 && FindBody().IsValid();

	private bool IsGone( int part ) => (Gone & (1UL << part)) != 0;

	/// <summary>Whether a part is another, or hangs from it.</summary>
	private bool HangsFrom( int part, int other )
	{
		for ( var at = part; at >= 0; at = Gibs.Parts[at].On )
			if ( at == other ) return true;
		return false;
	}

	private void TakeOff( int part, Vector3 push )
	{
		var gone = 0UL;
		for ( var i = 0; i < Gibs.Parts.Count; i++ )
			if ( !IsGone( i ) && HangsFrom( i, part ) ) gone |= 1UL << i;
		BroadcastTakeOff( gone, push );
		Gone |= gone;
	}

	[Rpc.Broadcast( NetFlags.HostOnly )]
	private void BroadcastTakeOff( ulong parts, Vector3 push )
	{
		if ( !Ready ) return;
		Spawn( parts, push, Vector3.Zero, false );
	}

	[Rpc.Broadcast( NetFlags.HostOnly )]
	private void BroadcastBreak( Vector3 from, Vector3 push )
	{
		if ( _broken || !Ready ) return;
		_broken = true;
		var left = 0UL;
		for ( var i = 0; i < Gibs.Parts.Count; i++ )
			if ( !IsGone( i ) ) left |= 1UL << i;
		Spawn( left, push, from, true );
		HideBody();
	}

	private void HideBody()
	{
		if ( _parted.IsValid() )
			_parted.GameObject.Destroy();
		Body.RenderOptions.Game = false;
		foreach ( var worn in Worn( Body ) )
			worn.RenderOptions.Game = false;
	}

	private void OnGoneChanged()
	{
		// The two values may come one after the other, before or after the call that restores.
		if ( Gone == 0 && !Broken ) PutBack();
		else Show();
	}

	/// <summary>
	/// Shows the character without the parts that are gone, by a model in parts that moves with its bones.
	/// </summary>
	private void Show()
	{
		if ( _broken || !Ready ) return;
		if ( Broken )
		{
			HideBody();
			return;
		}
		if ( Gone == 0 ) return;
		_parted = Parted( Body, _parted );
		Hide( _parted, Gone );
	}

	private SkinnedModelRenderer Parted( SkinnedModelRenderer body, SkinnedModelRenderer parted ) => Parted( Gibs, body, parted );

	private static SkinnedModelRenderer Parted( ToolgunGibSet gibs, SkinnedModelRenderer body, SkinnedModelRenderer parted )
	{
		if ( parted.IsValid() ) return parted;
		var holder = new GameObject( body.GameObject, true, "Gibs body" );
		holder.Flags |= GameObjectFlags.NotSaved | GameObjectFlags.NotNetworked;
		parted = holder.AddComponent<SkinnedModelRenderer>( false );
		parted.Model = gibs.Model;
		parted.MaterialGroup = body.MaterialGroup;
		parted.Tint = body.Tint;
		parted.BoneMergeTarget = body;
		parted.Enabled = true;
		body.RenderOptions.Game = false;
		return parted;
	}

	private void Hide( SkinnedModelRenderer parted, ulong gone ) => Hide( Gibs, parted, gone );

	private static void Hide( ToolgunGibSet gibs, SkinnedModelRenderer parted, ulong gone )
	{
		for ( var i = 0; i < gibs.Parts.Count; i++ )
			foreach ( var piece in gibs.Parts[i].Pieces )
				parted.SetBodyGroup( piece.Group, (gone & (1UL << i)) != 0 ? 1 : 0 );
	}

	private static IEnumerable<SkinnedModelRenderer> Worn( SkinnedModelRenderer body ) =>
		body.GameObject.GetComponentsInChildren<SkinnedModelRenderer>( true ).Where( r => r != body && r.BoneMergeTarget == body );

	// ---- pieces ----

	/// <summary>
	/// Makes the pieces of some parts where they are now. Whole: every piece by itself, thrown away from a point;
	/// else those parts stay together, as an arm with its hand.
	/// </summary>
	private void Spawn( ulong parts, Vector3 push, Vector3 from, bool whole )
	{
		var pieces = new List<(int Part, ToolgunGibPiece Piece)>();
		for ( var i = 0; i < Gibs.Parts.Count; i++ )
			if ( (parts & (1UL << i)) != 0 )
				foreach ( var piece in Gibs.Parts[i].Pieces ) pieces.Add( (i, piece) );
		if ( pieces.Count == 0 ) return;

		if ( whole )
		{
			foreach ( var (_, piece) in pieces )
				SpawnPiece( new List<ToolgunGibPiece> { piece }, push, from );
		}
		else
		{
			SpawnPiece( pieces.Select( p => p.Piece ).ToList(), push, null );
		}
		if ( Effect.IsValid() && Body.TryGetBoneTransform( pieces[0].Piece.Bone, out var at ) )
			Effect.Clone( new Transform( at.Position, at.Rotation ) );
	}

	private void SpawnPiece( List<ToolgunGibPiece> pieces, Vector3 push, Vector3? from )
	{
		if ( !Body.TryGetBoneTransform( pieces[0].Bone, out var root ) ) return;
		var velocity = Body.GetBoneVelocity( (StringToken)pieces[0].Bone ).Linear;

		var gib = new GameObject( true, $"Gib {pieces[0].Bone}" );
		gib.Flags |= GameObjectFlags.NotSaved | GameObjectFlags.NotNetworked;
		gib.NetworkMode = NetworkMode.Never;
		gib.Tags.Add( "debris" );
		gib.WorldTransform = new Transform( root.Position, root.Rotation );

		// Its look: the same model with the other pieces hidden, held in the pose it came off in.
		var look = new GameObject( gib, true, "Look" ) { WorldTransform = Body.WorldTransform };
		var renderer = look.AddComponent<SkinnedModelRenderer>( false );
		renderer.Model = Gibs.Model;
		renderer.MaterialGroup = Body.MaterialGroup;
		renderer.Tint = Body.Tint;
		renderer.UseAnimGraph = false;
		renderer.CreateBoneObjects = true;
		renderer.Enabled = true;
		var shown = pieces.Select( p => p.Group ).ToHashSet();
		foreach ( var piece in Gibs.Parts.SelectMany( p => p.Pieces ) )
			renderer.SetBodyGroup( piece.Group, shown.Contains( piece.Group ) ? 0 : 1 );
		// Parents first, as the skeleton lists them: a bone's place is kept against its parent's.
		foreach ( var bone in Gibs.Model.Bones.AllBones )
		{
			var held = renderer.GetBoneObject( bone );
			if ( !held.IsValid() || !Body.TryGetBoneTransform( bone.Name, out var at ) ) continue;
			held.Flags |= GameObjectFlags.ProceduralBone;
			held.WorldTransform = at;
		}

		var mass = 0f;
		foreach ( var piece in pieces )
		{
			mass += piece.Mass;
			foreach ( var hull in piece.Hulls )
			{
				if ( hull.Points.Count < 4 || !Body.TryGetBoneTransform( hull.Bone, out var at ) ) continue;
				var shape = new GameObject( gib, true, "Shape" ) { WorldTransform = at };
				var collider = shape.AddComponent<HullCollider>( false );
				collider.Type = HullCollider.PrimitiveType.Points;
				collider.Points = hull.Points;
				collider.Surface = piece.Surface;
				collider.Enabled = true;
			}
		}
		var body = gib.AddComponent<Rigidbody>( false );
		body.MassOverride = MathF.Max( mass, 0.1f );
		body.Enabled = true;

		var middle = root.Position;
		var away = from is { } point ? (middle - point).Normal : push.Normal;
		var speed = push + (from is null ? Vector3.Zero : (away + Vector3.Up * 0.5f + Vector3.Random * 0.35f) * Throw);
		if ( from is null && push.IsNearZeroLength )
			speed = (root.Rotation.Forward * 0.5f + Vector3.Up * 0.35f) * Throw * 0.4f;
		body.Velocity = velocity + speed;
		body.AngularVelocity = Vector3.Random * (from is null ? 2f : 6f);

		if ( Lifetime > 0 )
		{
			var timer = gib.AddComponent<TemporaryEffect>();
			timer.DestroyAfterSeconds = Lifetime + Game.Random.Float( 0, 2 );
		}
	}

	// ---- damage ----

	private bool IsMe( GameObject victim ) => victim.IsValid() && (victim == GameObject || victim.IsAncestor( GameObject ) || GameObject.IsAncestor( victim ));

	private Vector3 PushOf( in DamageInfo damage )
	{
		var way = damage.Origin != Vector3.Zero ? (damage.Position - damage.Origin).Normal : Vector3.Zero;
		if ( damage.Impulse is { } impulse && !impulse.IsNearZeroLength ) way = impulse.Normal;
		return way * Throw;
	}

	/// <summary>
	/// Counts a hit against the limb it was on, which comes off when it had enough. Call it on the host.
	/// </summary>
	public void Hit( DamageInfo damage )
	{
		if ( !LimbsComeOff || _broken || Broken || !Ready ) return;
		var part = PartOf( damage );
		// The part shot, or the one it is on that can come off.
		while ( part >= 0 && Gibs.Parts[part].ComesOff != ToolgunGibTime.Shot ) part = Gibs.Parts[part].On;
		if ( part < 0 || Gibs.Parts[part].On < 0 || IsGone( part ) ) return;
		var hurt = _hurt.GetValueOrDefault( part ) + damage.Damage;
		_hurt[part] = hurt;
		if ( hurt >= LimbHealth )
			TakeOff( part, PushOf( damage ) );
	}

	/// <summary>The part a hit was on: by its hitbox's bone, or the bone nearest to it.</summary>
	private int PartOf( DamageInfo damage )
	{
		var bone = damage.Hitbox?.Bone;
		if ( bone is null )
		{
			if ( damage.Position == Vector3.Zero ) return -1;
			var near = float.MaxValue;
			foreach ( var b in Body.Model.Bones.AllBones )
			{
				if ( !Body.TryGetBoneTransform( b.Name, out var at ) ) continue;
				var apart = at.Position.DistanceSquared( damage.Position );
				if ( apart < near ) (near, bone) = (apart, b);
			}
		}
		for ( ; bone is not null; bone = bone.Parent )
		{
			var part = Gibs.Parts.FindIndex( p => string.Equals( p.Bone, bone.Name, StringComparison.OrdinalIgnoreCase ) );
			if ( part >= 0 ) return part;
		}
		return -1;
	}

	private bool BreaksFrom( in DamageInfo damage ) => Break switch
	{
		BreakRule.Always => true,
		BreakRule.HardHits => damage.IsExplosion || damage.Damage >= HardHit,
		_ => false,
	};

	/// <summary>
	/// Breaks it apart by the hit that killed it. Call it on the host.
	/// </summary>
	public void BreakFrom( in DamageInfo damage )
	{
		if ( !Ready ) return;
		BreakApart( damage.Position == Vector3.Zero ? Body.WorldPosition : damage.Position, PushOf( damage ) * 0.5f );
	}

	void IDamageable.IEvents.OnDamaged( IDamageable.DamageEvent e )
	{
		if ( Networking.IsHost && IsMe( e.Victim ) )
			Hit( e.DamageInfo );
	}

	void IDamageable.IEvents.OnDying( IDamageable.DyingEvent e )
	{
		if ( !Networking.IsHost || !IsMe( e.Victim ) || e.Cancelled || !Ready || !BreaksFrom( e.DamageInfo ) ) return;
		e.CreateRagdoll = false;
		BreakFrom( e.DamageInfo );
	}

	void IDamageable.IEvents.OnDied( IDamageable.DeathEvent e )
	{
		// The ragdoll goes without what was shot off.
		if ( Gone == 0 || _broken || !IsMe( e.Victim ) || !Ready ) return;
		if ( e.Ragdoll.IsValid() )
		{
			if ( e.Ragdoll.GetComponentInChildren<SkinnedModelRenderer>() is { } ragdoll )
				Hide( Parted( ragdoll, null ), Gone );
			return;
		}
		// A player's body is made on each machine by itself, a moment later.
		if ( Networking.IsHost )
			BroadcastCorpse( Body.WorldPosition, Gone );
	}

	[Rpc.Broadcast( NetFlags.HostOnly )]
	private void BroadcastCorpse( Vector3 at, ulong gone )
	{
		if ( Ready ) _ = HideOnCorpse( Scene, Gibs, Body.Model, at, gone );
	}

	/// <summary>
	/// Finds the ragdoll that was made where the character died and takes the lost parts off it too. The character
	/// may be gone by then, so nothing here is its own.
	/// </summary>
	private async Task HideOnCorpse( Scene scene, ToolgunGibSet gibs, Model model, Vector3 at, ulong gone )
	{
		var self = GameObject;
		for ( var tries = 0; tries < 20 && scene.IsValid(); tries++ )
		{
			// The nearest: another of its kind may have died beside it.
			var corpse = scene.GetAllComponents<ModelPhysics>()
				.Where( p => !p.Tags.Has( "gibs_corpse" ) && p.WorldPosition.Distance( at ) < 100 && !(self.IsValid() && (p.GameObject == self || self.IsAncestor( p.GameObject ) || p.GameObject.IsAncestor( self ))) )
				.OrderBy( p => p.WorldPosition.Distance( at ) )
				.Select( p => p.Renderer.IsValid() ? p.Renderer : p.GetComponentInChildren<SkinnedModelRenderer>() )
				.FirstOrDefault( r => r.IsValid() && r.Model == model );
			if ( corpse.IsValid() )
			{
				corpse.Tags.Add( "gibs_corpse" );
				Hide( gibs, Parted( gibs, corpse, null ), gone );
				return;
			}
			await GameTask.DelaySeconds( 0.05f );
		}
	}
}

/// <summary>
/// Health for a character that has none of its own: it takes damage, loses limbs and comes apart when its health
/// runs out, however hard the last hit was. Leave it out when something else keeps the character's health.
/// </summary>
[Title( "Gibs Health" ), Category( "Toolgun" ), Icon( "favorite" )]
public sealed class ToolgunGibsHealth : Component, Component.IDamageable
{
	[Property, Sync( SyncFlags.FromHost )] public float Health { get; set; } = 100;

	/// <summary>The health it started with.</summary>
	[Sync( SyncFlags.FromHost )] public float FullHealth { get; private set; }

	/// <summary>Gives it the health it started with. Restore on Gibs does this.</summary>
	public void Refill()
	{
		if ( FullHealth > 0 ) Health = FullHealth;
	}

	private ToolgunGibs Gibs => GetComponent<ToolgunGibs>() ?? GetComponentInParent<ToolgunGibs>() ?? GetComponentInChildren<ToolgunGibs>();

	protected override void OnStart()
	{
		if ( Networking.IsHost ) FullHealth = Health;
		// Something for a shot to hit, when the character has nothing yet.
		var body = Gibs?.Body ?? GetComponentInChildren<SkinnedModelRenderer>();
		if ( !body.IsValid() || body.Model is null || GetComponentInChildren<ModelHitboxes>( true ).IsValid() || GetComponentInChildren<Collider>( true ).IsValid() ) return;
		if ( body.Model.HitboxSet.All.Any() )
		{
			var hitboxes = body.GameObject.AddComponent<ModelHitboxes>( false );
			hitboxes.Renderer = body;
			hitboxes.Enabled = true;
			return;
		}
		var bounds = body.Model.Bounds;
		var box = body.GameObject.AddComponent<BoxCollider>( false );
		(box.Center, box.Scale) = (bounds.Center, bounds.Size);
		box.Enabled = true;
	}

	void IDamageable.OnDamage( in DamageInfo damage )
	{
		if ( !Networking.IsHost || Health <= 0 || Gibs is not { } gibs ) return;
		gibs.Hit( damage );
		Health = MathF.Max( Health - damage.Damage, 0 );
		if ( Health <= 0 && gibs.Break != ToolgunGibs.BreakRule.Never )
			gibs.BreakFrom( damage );
	}
}
