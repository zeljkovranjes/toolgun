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

	public HoldView( HoldWindow window ) : base( window )
	{
		_window = window;
		MinimumSize = new Vector2( 280, 240 );
		MouseTracking = true;
		ToolTip = "Drag to turn, scroll to zoom. Drag the handle to adjust.";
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
			DrawHandle( character );
		_overHandle = Gizmo.HasHovered || Gizmo.Pressed.Any;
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
		_mouse = e.LocalPosition;
	}

	protected override void OnWheel( WheelEvent e )
	{
		_distance = Math.Clamp( _distance * (e.Delta > 0 ? .88f : 1.14f), 12f, 300f );
		e.Accept();
	}
}
