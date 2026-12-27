using System;
using Editor;
using Sandbox;

namespace HoldItem;

/// <summary>
/// The character of the scene from any side, with a handle on what is adjusted. It is the scene
/// itself, so clothes and materials are the real ones.
/// </summary>
public sealed class HoldView : SceneRenderingWidget
{
	private readonly HoldWindow _window;
	private float _yaw = 160f, _pitch = 8f, _distance = 84f;
	private Vector2 _mouse;
	private bool _overHandle;
	private Vector2 _pressed;

	public HoldView( HoldWindow window ) : base( window )
	{
		_window = window;
		MinimumSize = new Vector2( 280, 240 );
		MouseTracking = true;
		ToolTip = "Drag to turn, scroll to zoom. Click a hand or the item to adjust it.";
	}

	public override void OnDestroyed()
	{
		if ( Camera.IsValid() )
			Camera.GameObject.Destroy();
		base.OnDestroyed();
	}

	/// <summary>Looks into the character's scene. Nothing is drawn before it has one.</summary>
	public void Follow()
	{
		if ( _window.Character is not { } character || !character.Renderer.IsValid() )
			return;
		if ( Scene == character.Renderer.Scene && Camera.IsValid() )
			return;
		if ( Camera.IsValid() )
			Camera.GameObject.Destroy();
		Scene = character.Renderer.Scene;
		Camera = CreateSceneEditorCamera();
		Camera.FieldOfView = 45f;
		Camera.ZNear = 1f;
	}

	protected override void PreFrame()
	{
		if ( _window.Character is not { } character || !character.Renderer.IsValid() || !Camera.IsValid() )
			return;
		var renderer = character.Renderer;
		var scale = renderer.WorldScale.z;
		// The upper body, and more of the rest the further out.
		var target = renderer.TryGetBoneTransform( "head", out var head ) ? Vector3.Lerp( renderer.Bounds.Center, head.Position, .45f ) : renderer.Bounds.Center;
		var rotation = renderer.WorldRotation * Rotation.From( _pitch, _yaw, 0 );
		Camera.WorldPosition = target - rotation.Forward * _distance * scale;
		Camera.WorldRotation = rotation;
		UpdateGizmoInputs( IsUnderMouse );
		if ( character.Frames is not null && !character.Playing )
		{
			DrawHandle( character );
			if ( IsUnderMouse && !_overHandle && Pick( character, _mouse ) is { } pick )
				Gizmo.Draw.ScreenText( pick.Name, _mouse + new Vector2( 14, 14 ), "Inter", 13 );
		}
		_overHandle = Gizmo.HasHovered || Gizmo.Pressed.Any;
	}

	private readonly record struct Picked( string Name, HoldPart Part, int Item, Vector3 At, Vector3 Normal );

	/// <summary>The hand or item under the pointer.</summary>
	private Picked? Pick( HoldCharacter character, Vector2 at )
	{
		var ray = Camera.ScreenPixelToRay( at * DpiScale );
		var hit = Scene.Trace.Ray( ray, 5000f ).UseRenderMeshes( true ).Run();
		// A spot for a hand is on the item, also where a hand covers it.
		var spot = _window.Action is { Place: "item" };
		if ( !spot )
		{
			foreach ( var left in new[] { true, false } )
			{
				if ( Hand( character.Renderer, left ) is { } hand && new Line( ray.Position, ray.Position + ray.Forward * 5000f ).Distance( hand ) < 2.6f * character.Renderer.WorldScale.x )
					return new( left ? "Left hand" : "Right hand", left ? HoldPart.Left : HoldPart.Right, character.Which, hand, Vector3.Zero );
			}
		}
		if ( !hit.Hit || hit.GameObject is not { } found )
			return null;
		for ( var i = 0; i < 2; i++ )
		{
			if ( character.Items[i] is { } item && item.IsValid() && (found == item || found.IsAncestor( item )) )
				return new( spot && i == character.Which ? "Put the hand here" : item.Name, HoldPart.Item, i, hit.HitPosition, hit.Normal );
		}
		return null;
	}

	/// <summary>The middle of a hand.</summary>
	public static Vector3? Hand( SkinnedModelRenderer renderer, bool left )
	{
		var name = HoldItemTool.HandBone( renderer.Model, left );
		if ( name is null || !renderer.TryGetBoneTransform( name, out var hand ) )
			return null;
		return renderer.TryGetBoneTransform( left ? "finger_middle_0_L" : "finger_middle_0_R", out var finger ) ? (hand.Position + finger.Position) * .5f : hand.Position;
	}

	private void DrawHandle( HoldCharacter character )
	{
		var axes = character.ItemAxes;
		var at = _window.Part switch
		{
			HoldPart.Left => Hand( character.Renderer, true ),
			HoldPart.Right => Hand( character.Renderer, false ),
			_ => axes.Position,
		};
		if ( at is not { } position )
			return;
		using var scope = Gizmo.Scope( "hold", new Transform( position ) );
		Gizmo.Draw.IgnoreDepth = true;
		var scale = character.Renderer.WorldScale.x;
		if ( _window.Turning )
		{
			// The rings stand along the item's axes; what is turned is read back in them.
			using var turned = Gizmo.Scope( "turn", Vector3.Zero, axes.Rotation );
			if ( Gizmo.Control.Rotate( "ring", Rotation.Identity, out Rotation turn ) )
			{
				var (axis, angle) = AxisAngle( turn );
				_window.Turn( axis * angle );
			}
		}
		else if ( Gizmo.Control.Position( "arrows", Vector3.Zero, out var moved, axes.Rotation ) )
		{
			_window.Move( axes.Rotation.Inverse * moved / Math.Max( scale, .001f ) );
		}
	}

	private static (Vector3 Axis, float Degrees) AxisAngle( Rotation r )
	{
		if ( r.w < 0 )
			r = new Rotation( -r.x, -r.y, -r.z, -r.w );
		var v = new Vector3( r.x, r.y, r.z );
		return v.Length < 1e-6f ? (Vector3.Up, 0f) : (v.Normal, 2f * MathF.Atan2( v.Length, r.w ).RadianToDegree());
	}

	protected override void OnMouseMove( MouseEvent e )
	{
		base.OnMouseMove( e );
		var delta = e.LocalPosition - _mouse;
		_mouse = e.LocalPosition;
		if ( _overHandle || (e.ButtonState & (MouseButtons.Left | MouseButtons.Right)) == 0 )
			return;
		_yaw -= delta.x * .4f;
		_pitch = Math.Clamp( _pitch + delta.y * .3f, -80f, 80f );
	}

	protected override void OnMousePress( MouseEvent e )
	{
		base.OnMousePress( e );
		_mouse = _pressed = e.LocalPosition;
	}

	protected override void OnMouseReleased( MouseEvent e )
	{
		base.OnMouseReleased( e );
		if ( e.LeftMouseButton && !_overHandle && e.LocalPosition.Distance( _pressed ) < 4f && _window.Character is { Frames: not null } character && Pick( character, e.LocalPosition ) is { } pick )
		{
			var axes = character.ItemAxes;
			if ( pick.Part != HoldPart.Item || pick.Item != character.Which || !_window.SetSpot( axes.PointToLocal( pick.At ), axes.Rotation.Inverse * pick.Normal ) )
				_window.Choose( pick.Part, pick.Item );
		}
	}

	protected override void OnWheel( WheelEvent e )
	{
		_distance = Math.Clamp( _distance * (e.Delta > 0 ? .88f : 1.14f), 12f, 300f );
		e.Accept();
	}
}
