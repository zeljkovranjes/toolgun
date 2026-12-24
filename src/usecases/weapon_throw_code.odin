package usecases

// What a throwable is in the game: s&box has a hand grenade in its sandbox
// only, so this holds for any game with its inventory. Follows WEAPON_CODE in
// the same file.
@(private)
WEAPON_THROW_CODE :: `
/// <summary>
/// What a thrown weapon does.
/// </summary>
public enum ToolgunThrowKind
{
	/// <summary>Bounces, and explodes when its fuse runs out.</summary>
	Explode,
	/// <summary>Breaks where it lands and burns there.</summary>
	Burn,
	/// <summary>Hurts what it hits and stays, to be picked up again.</summary>
	Stick
}

/// <summary>
/// A weapon to throw. Holding an attack button readies it and letting go
/// throws it: far with the left mouse button, near with the right one. The
/// fuse of one that explodes runs from the moment it is readied. Written by
/// toolgun for the throwables it bakes.
/// </summary>
public sealed class ToolgunThrowable : ToolgunWeapon
{
	/// <summary>
	/// What flies: a prefab with a <see cref="ToolgunThrown"/>.
	/// </summary>
	[Property] public GameObject Thrown { get; set; }
	[Property] public ToolgunThrowKind Kind { get; set; }

	/// <summary>
	/// Inches a second.
	/// </summary>
	[Property] public float Speed { get; set; } = 1200f;

	/// <summary>
	/// Seconds until it explodes. 0 for when it lands.
	/// </summary>
	[Property] public float Fuse { get; set; } = 3f;

	/// <summary>
	/// Seconds into its throw that it leaves the hand, and how long the throw is.
	/// </summary>
	[Property] public float LeavesAfter { get; set; } = 0.14f;
	[Property] public float ThrowTime { get; set; } = 0.55f;

	/// <summary>
	/// The view model's parameters for holding it ready and throwing it.
	/// </summary>
	[Property] public string ReadyParameter { get; set; } = "b_block";
	[Property] public string ThrowParameter { get; set; } = "b_attack";

	[Property, Group( "Sounds" )] public SoundEvent PinSound { get; set; }

	/// <summary>
	/// Held ready to be thrown.
	/// </summary>
	[Sync] public bool IsReady { get; set; }

	/// <summary>
	/// The last one has left the hand and the next is not in it yet.
	/// </summary>
	[Sync] public bool IsGone { get; set; }

	TimeSince _readied;
	TimeUntil _leaves, _next;
	bool _leaving, _near, _shownReady;

	protected override void OnControl()
	{
		Think();
		if ( _leaving )
		{
			if ( _leaves )
				LetGo( Fuse > 0 ? float.Max( Fuse - _readied, 0.05f ) : 0 );

			return;
		}

		if ( IsGone )
		{
			if ( _next )
				TakeNext();

			return;
		}

		var far = Input.Down( "attack1" );
		var near = Input.Down( "attack2" );
		if ( !IsReady )
		{
			if ( IsListOpen || !CanPrimaryAttack() || !Input.Pressed( "attack1" ) && !Input.Pressed( "attack2" ) )
				return;

			IsReady = true;
			_readied = 0;
			_near = near && !far;
			HearPin();
			return;
		}

		// Held too long, it goes off in the hand.
		if ( Kind == ToolgunThrowKind.Explode && Fuse > 0 && _readied >= Fuse )
		{
			_next = ThrowTime;
			IsReady = false;
			IsGone = true;
			HostThrow( AimRay.Position, Vector3.Zero, 0.01f, Skin );
			return;
		}

		if ( far || near )
			return;

		_leaving = true;
		_leaves = LeavesAfter;
		SetNextFire( float.Max( PrimaryDelay, ThrowTime ) );
		ShootEffects();
		if ( ThrowParameter != "b_attack" )
			Shown( ViewModel )?.Set( ThrowParameter, true );
	}

	[Rpc.Broadcast( NetFlags.OwnerOnly )]
	void HearPin() => Hear( PinSound );

	void LetGo( float fuse )
	{
		_leaving = IsReady = false;
		IsGone = true;
		_next = float.Max( ThrowTime - LeavesAfter, 0.05f );

		// From beside the eye, short of a wall.
		var aim = AimRay;
		var turn = Rotation.LookAt( aim.Forward );
		var way = _near ? (aim.Forward + Vector3.Up * 0.3f).Normal : aim.Forward;
		var from = aim.Position + aim.Forward * 18f + turn.Right * 8f - Vector3.Up * (_near ? 16f : 0f);
		var clear = Scene.Trace.Ray( aim.Position, from ).Radius( 4f ).WithoutTags( "trigger" ).IgnoreGameObjectHierarchy( Holder?.GameObject ).IgnoreGameObjectHierarchy( GameObject ).Run();
		var speed = way * Speed * (_near ? 0.5f : 1f);
		if ( Owner.IsValid() )
			speed += Owner.Velocity;
		if ( Kind != ToolgunThrowKind.Stick )
			speed += Vector3.Up * 100f;

		HostThrow( clear.EndPosition, speed, fuse, Skin );
	}

	// The next one from where the last one came, or an empty hand.
	void TakeNext()
	{
		if ( !HasPrimaryAmmo() )
		{
			Inventory?.Remove( this );
			return;
		}

		IsGone = false;
		DestroyViewModel();
		CreateViewModel();
		Hear( DrawSound );
		SetNextFire( DeployTime );
	}

	[Rpc.Host( NetFlags.OwnerOnly )]
	void HostThrow( Vector3 from, Vector3 velocity, float fuse, string skin )
	{
		if ( Thrown is null || Holder is not { } holder || !HasPrimaryAmmo() || !TakePrimaryAmmo() )
			return;

		// A player says where from and how fast, within reason.
		var eye = holder.CalculateAimRay( this ).Position;
		if ( from.Distance( eye ) > 96f )
			from = eye;

		var most = Speed + 1000f;
		if ( velocity.Length > most )
			velocity = velocity.Normal * most;

		var flying = Thrown.Clone( new Transform( from, velocity.IsNearZeroLength ? Rotation.Identity : Rotation.LookAt( velocity ) ) );
		var body = flying.GetComponentInChildren<ModelRenderer>();
		if ( body.IsValid() && Skins.IndexOf( skin ?? "" ) > 0 )
			body.MaterialGroup = skin;

		flying.GetComponent<ToolgunThrown>()?.Launch( holder.GameObject, GameObject.PrefabInstanceSource, skin, velocity, fuse );
		flying.NetworkSpawn();
	}

	protected override void OnUpdate()
	{
		base.OnUpdate();
		if ( Application.IsDedicatedServer )
			return;

		var ready = IsReady || _leaving;
		if ( ready != _shownReady && !string.IsNullOrEmpty( ReadyParameter ) )
		{
			_shownReady = ready;
			Shown( ViewModel )?.Set( ReadyParameter, ready );
		}

		// The empty hand stays, the thrown one is not in it any more.
		if ( Shown( ViewModel ) is { } mine )
			mine.RenderOptions.Overlay = !IsGone;
		if ( Shown( WorldModel ) is { } theirs )
			theirs.RenderOptions.Game = !IsGone;
	}

	static SkinnedModelRenderer Shown( GameObject model )
	{
		var body = model.IsValid() ? model.GetComponentInChildren<BaseWeaponModel>( true )?.Renderer : null;
		return body.IsValid() ? body : null;
	}

	protected override void OnHolstered()
	{
		// The last one gone, there is nothing left to put away.
		IsReady = IsGone = _leaving = _shownReady = false;
		base.OnHolstered();
	}

	// One that stuck in something hung there.
	protected override bool OnDrop()
	{
		if ( GetComponent<Rigidbody>( true ) is { } body )
			body.MotionEnabled = true;

		return base.OnDrop();
	}
}

/// <summary>
/// A weapon in flight, moved by the host. Written by toolgun for the
/// throwables it bakes.
/// </summary>
public sealed class ToolgunThrown : Component, Component.ICollisionListener
{
	[Property] public ToolgunThrowKind Kind { get; set; }
	[Property] public float Damage { get; set; } = 125f;

	/// <summary>
	/// How far the explosion reaches, inches, and how hard it pushes.
	/// </summary>
	[Property] public float Radius { get; set; } = 256f;
	[Property] public float Force { get; set; } = 1f;

	/// <summary>
	/// What an explosion looks like, and the fire one that burns leaves.
	/// </summary>
	[Property] public GameObject Effect { get; set; }
	[Property] public GameObject Fire { get; set; }

	/// <summary>
	/// How far the tip is ahead of the model's own place, for one that sticks,
	/// and how often it turns over in a second.
	/// </summary>
	[Property] public float Tip { get; set; } = 6f;
	[Property] public float Spin { get; set; } = 2.5f;

	[Property, Group( "Sounds" )] public SoundEvent BounceSound { get; set; }
	[Property, Group( "Sounds" )] public SoundEvent BlastSound { get; set; }

	GameObject _thrower;
	string _weapon, _skin;
	Vector3 _velocity;
	float _fuse;
	TimeSince _age, _bounced = 1;
	bool _launched, _landed;

	/// <summary>
	/// Sets it off, on the host. A fuse of 0 is for when it lands.
	/// </summary>
	public void Launch( GameObject thrower, string weapon, string skin, Vector3 velocity, float fuse )
	{
		_thrower = thrower;
		_weapon = weapon;
		_skin = skin;
		_velocity = velocity;
		_fuse = fuse;
		_age = 0;
		_launched = true;
		if ( Kind == ToolgunThrowKind.Stick || GetComponent<Rigidbody>() is not { } body )
			return;

		body.Velocity = velocity;
		body.AngularVelocity = Vector3.Random * 6f;

		// It starts beside whoever threw it.
		if ( thrower.IsValid() )
			AddComponent<PhysicsFilter>().Body = thrower;
	}

	protected override void OnFixedUpdate()
	{
		if ( !_launched || !Networking.IsHost )
			return;

		if ( Kind == ToolgunThrowKind.Stick )
			Fly();
		else if ( _landed || _fuse > 0 && _age >= _fuse )
			GoOff();
		else if ( _age > 20f )
			GameObject.Destroy();
	}

	void Component.ICollisionListener.OnCollisionStart( Collision collision )
	{
		if ( !_launched || !Networking.IsHost )
			return;

		if ( Kind == ToolgunThrowKind.Burn || _fuse <= 0 )
		{
			_landed = true;
			return;
		}

		if ( BounceSound is null || _bounced < 0.1f || collision.Contact.Speed.Length < 50f )
			return;

		_bounced = 0;
		HearBounce();
	}

	[Rpc.Broadcast( NetFlags.HostOnly )]
	void HearBounce()
	{
		if ( !Application.IsDedicatedServer && BounceSound is not null )
			GameObject.PlaySound( BounceSound );
	}

	// ---- going off ----

	void GoOff()
	{
		_launched = false;
		var at = WorldPosition;
		ShowBlast( at );
		if ( Kind == ToolgunThrowKind.Explode )
		{
			var damage = new DamageInfo( Damage, _thrower, GameObject ) { Origin = at, Position = at };
			damage.Tags.Add( "explosion" );
			RadiusDamage.ApplyDamage( new Sphere( at, Radius ), damage, Force, GameObject );
		}
		else if ( Fire is not null )
		{
			var floor = Scene.Trace.Ray( at + Vector3.Up * 8f, at + Vector3.Down * 128f ).WithoutTags( "trigger", "player", "npc", "playercontroller" ).IgnoreGameObjectHierarchy( GameObject ).Run();
			var fire = Fire.Clone( new Transform( floor.Hit ? floor.HitPosition : at ) );
			if ( fire.GetComponent<ToolgunFire>() is { } burning )
				burning.Thrower = _thrower;

			fire.NetworkSpawn();
		}

		GameObject.Destroy();
	}

	// The effect alone: the host has done the damage.
	[Rpc.Broadcast( NetFlags.HostOnly )]
	void ShowBlast( Vector3 at )
	{
		if ( Application.IsDedicatedServer )
			return;

		if ( BlastSound is not null )
			Sound.Play( BlastSound, at );

		if ( Effect is null )
			return;

		var blast = Effect.Clone( new CloneConfig { Transform = new Transform( at, Rotation.Identity, Radius / 256f ), StartEnabled = false } );
		blast.Flags |= GameObjectFlags.NotSaved | GameObjectFlags.NotNetworked;
		foreach ( var harm in blast.GetComponentsInChildren<RadiusDamage>( true ) )
			harm.DamageOnEnabled = false;

		if ( BlastSound is not null )
		{
			foreach ( var own in blast.GetComponentsInChildren<BaseSoundComponent>( true ) )
				own.Enabled = false;
		}

		blast.Enabled = true;
	}

	// ---- sticking ----

	void Fly()
	{
		_velocity += Vector3.Down * 400f * Time.Delta;
		var way = _velocity.Normal;
		var tip = WorldPosition + way * Tip;
		var hit = Scene.Trace.Ray( tip, tip + _velocity * Time.Delta ).Radius( 1.5f ).UseHitboxes().WithoutTags( "trigger", "playercontroller" ).IgnoreGameObjectHierarchy( GameObject ).IgnoreGameObjectHierarchy( _thrower ).Run();
		if ( hit.Hit )
		{
			Strike( hit, way );
			return;
		}

		WorldPosition += _velocity * Time.Delta;
		WorldRotation = Rotation.LookAt( way ) * Rotation.FromPitch( 360f * Spin * _age );
		if ( _age > 10f )
			Lie( WorldPosition, WorldRotation, false );
	}

	void Strike( SceneTraceResult hit, Vector3 way )
	{
		var target = hit.GameObject?.GetComponentInParent<Component.IDamageable>();
		if ( target is not null )
		{
			var damage = new DamageInfo( Damage, _thrower, GameObject, hit.Hitbox ) { Origin = hit.StartPosition, Position = hit.HitPosition, Shape = hit.Shape, Impulse = way * Force * 300f };
			damage.Tags.Add( "melee" );
			if ( hit.Hitbox is not null )
				damage.Tags.Add( hit.Hitbox.Tags );

			target.OnDamage( damage );
		}

		HearHit( hit.HitPosition, hit.Normal, hit.Surface );

		// It stays in what does not move, and falls off the rest.
		var body = hit.GameObject?.GetComponentInParent<Rigidbody>();
		var stuck = target is null && !body.IsValid();
		Lie( stuck ? hit.HitPosition - way * (Tip - 2f) : hit.HitPosition + hit.Normal * 12f, Rotation.LookAt( way ), stuck );
	}

	[Rpc.Broadcast( NetFlags.HostOnly )]
	void HearHit( Vector3 at, Vector3 normal, Surface surface )
	{
		if ( Application.IsDedicatedServer )
			return;

		var sound = BounceSound ?? surface?.SoundCollection.ImpactHard ?? surface?.GetBaseSurface()?.SoundCollection.ImpactHard;
		if ( sound.IsValid() )
			Sound.Play( sound, at );

		BaseCombatWeapon.ImpactPrefab( null, surface, at, normal );
	}

	// The weapon itself again, one of it, to be picked up.
	void Lie( Vector3 at, Rotation turn, bool stuck )
	{
		_launched = false;
		if ( !string.IsNullOrEmpty( _weapon ) && GameObject.GetPrefab( _weapon ) is { } prefab )
		{
			var lying = prefab.Clone( new Transform( at, turn ) );
			if ( lying.GetComponent<ToolgunThrowable>() is { } one )
			{
				one.StartingAmmo = 1;
				one.Skin = _skin;
			}

			if ( lying.GetComponent<Rigidbody>() is { } body )
				body.MotionEnabled = !stuck;

			lying.NetworkSpawn();
		}

		GameObject.Destroy();
	}
}

/// <summary>
/// Fire on the floor, which hurts whoever stands in it. Written by toolgun
/// for the throwables it bakes.
/// </summary>
public sealed class ToolgunFire : Component
{
	/// <summary>
	/// Damage a second.
	/// </summary>
	[Property] public float Damage { get; set; } = 25f;
	[Property] public float Radius { get; set; } = 130f;
	[Property] public float Lasts { get; set; } = 8f;

	public GameObject Thrower { get; set; }

	const float Every = 0.25f;

	TimeSince _age, _hurt;

	protected override void OnStart()
	{
		_age = 0;
		foreach ( var flames in GetComponentsInChildren<ParticleBoxEmitter>( true ) )
		{
			flames.Size = new Vector3( Radius * 1.6f, Radius * 1.6f, 4f );
			flames.Rate = (Radius * Radius * 0.007f).Clamp( 20f, 200f );
		}
	}

	protected override void OnUpdate()
	{
		// The last flames die down by themselves.
		if ( _age < Lasts - 1f )
			return;

		foreach ( var flames in GetComponentsInChildren<ParticleBoxEmitter>() )
			flames.Enabled = false;
	}

	protected override void OnFixedUpdate()
	{
		if ( !Networking.IsHost )
			return;

		if ( _age > Lasts + 0.5f )
		{
			GameObject.Destroy();
			return;
		}

		if ( _hurt < Every || _age > Lasts )
			return;

		_hurt = 0;
		var burned = new HashSet<Component.IDamageable>();
		foreach ( var near in Scene.FindInPhysics( new Sphere( WorldPosition, Radius ) ).ToArray() )
		{
			if ( !near.IsValid() || near.GetComponentInParent<Component.IDamageable>() is not { } target || !burned.Add( target ) )
				continue;

			// On the floor of the fire, and no wall in between.
			var feet = (target as Component).WorldPosition;
			if ( (feet - WorldPosition).WithZ( 0 ).Length > Radius || MathF.Abs( feet.z - WorldPosition.z ) > 64f )
				continue;

			var wall = Scene.Trace.Ray( WorldPosition + Vector3.Up * 16f, feet + Vector3.Up * 16f ).WithoutTags( "trigger", "player", "npc", "playercontroller" ).IgnoreGameObjectHierarchy( (target as Component).GameObject ).Run();
			if ( wall.Hit )
				continue;

			var damage = new DamageInfo( Damage * Every, Thrower, GameObject ) { Origin = WorldPosition, Position = feet };
			damage.Tags.Add( "fire" );
			damage.Tags.Add( "burn" );
			target.OnDamage( damage );
		}
	}
}
`
