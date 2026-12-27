using System;
using System.Collections.Generic;
using System.Linq;
using Editor;
using Sandbox;
using Label = Editor.Label;

namespace HoldItem;

public enum HoldPart
{
	Item,
	Left,
	Right,
}

/// <summary>
/// The window beside Movie Maker: the character in 3D, its holds over time and the adjustments.
/// </summary>
public sealed class HoldWindow : Widget
{
	private static HoldWindow _open;

	private HoldItemTool _tool;

	public HoldCharacter Character => _tool?.Shown;

	public HoldPart Part { get; private set; }
	public bool Turning { get; private set; }

	private static readonly string[] Scopes = { "Always", "This hold", "This moment" };
	private int _scope;

	private readonly Label _title, _status;
	private readonly HoldStrip _strip;
	private readonly HoldView _view;
	private readonly Layout _side;
	private readonly SegmentedControl _kind;
	private readonly List<(FloatSlider Slider, Label Value, Func<float> Read, string Unit)> _sliders = new();
	private readonly Widget[] _handOnly;
	private readonly Button _undo, _redo;
	private int _changes = -1;
	private float _playhead = -1f;
	private HoldCharacter _showing;
	private GameObject _clicked;
	private RealTimeSince _looked;

	/// <summary>Says why there is nothing to show. Toolgun can always be opened from here.</summary>
	public static void Say( string why )
	{
		Raised();
		_open._tool = null;
		_open._title.Text = "Hold item";
		_open._status.Text = why;
		_open._strip.Update();
	}

	private static void Raised( bool raise = true )
	{
		if ( !_open.IsValid() )
		{
			_open = new HoldWindow();
			_open.Show();
		}
		if ( raise )
			_open.Raise();
	}

	/// <summary>Brings the window back while it works or its change is pending, instead of starting again.</summary>
	public static bool Back()
	{
		if ( !_open.IsValid() || _open._tool is not { Movie: { } movie } || !(movie.Pending || _open.Character is { Busy: true } && movie.Alive) )
			return false;
		_open.Raise();
		return true;
	}

	/// <summary>Its change was applied or cancelled.</summary>
	public static void Done( HoldItemTool tool )
	{
		if ( _open.IsValid() && _open._tool == tool )
			_open.Close();
	}

	protected override void OnClosed()
	{
		base.OnClosed();
		if ( _tool is { } tool )
			tool.Movie.Closed = true;
	}

	public static void Open( HoldItemTool tool, bool raise = true )
	{
		Raised( raise );
		_open._tool = tool;
		_open._clicked = Selected;
		_open._changes = -1;
	}

	private HoldWindow() : base( null )
	{
		WindowFlags = WindowFlags.Window;
		WindowTitle = "Hold item";
		SetWindowIcon( "back_hand" );
		DeleteOnClose = true;
		Size = new Vector2( 1120, 700 );
		MinimumSize = new Vector2( 860, 640 );
		Layout = Layout.Column();
		Layout.Margin = 10;
		Layout.Spacing = 8;

		var head = Layout.AddRow();
		head.Spacing = 6;
		_title = head.Add( new Label( this ), 1 );
		_undo = Press( head, "", "undo", "Undo", () => Character?.Undo() );
		_redo = Press( head, "", "redo", "Redo", () => Character?.Redo() );
		Press( head, "Use selected", "ads_click", "The object selected in the scene becomes the item.", () => Character?.UseItem( Selected ) );
		Press( head, "Open in Toolgun", "open_in_new", "Set up the item's hand places, or adjust there. Changes show in both.", OpenToolgun );

		var body = Layout.AddRow( 1 );
		body.Spacing = 12;
		var left = body.AddColumn( 1 );
		left.Spacing = 8;
		_view = left.Add( new HoldView( this ), 1 );
		var time = left.AddRow();
		time.Spacing = 6;
		Press( time, "", "play_arrow", "Play or stop", () =>
		{
			if ( _tool is { } tool )
				tool.Movie.Playing = !tool.Movie.Playing;
		} );
		_strip = time.Add( new HoldStrip( this ), 1 );

		// Wide enough for the names of five choices in a row.
		var side = body.Add( new Widget( this ) { FixedWidth = 430 } );
		_side = side.Layout = Layout.Column();
		_side.Spacing = 6;
		_kind = _side.Add( new SegmentedControl( this ) );
		foreach ( var (_, name, _) in HoldStrip.Kinds )
			_kind.AddOption( name );
		_kind.OnSelectedChanged = name => SetKind( HoldStrip.Kinds.First( k => k.Name == name ).Kind );
		Slider( "Change over", "Seconds the hands take to get into this hold.", 0, 1.5f, "s", () => Block?.Ease ?? 0, v =>
		{
			Character.OwnBlocks();
			if ( Character.Document.BlockAt( Character.Playhead ) is { } block )
				block.Ease = v;
		} );

		_side.AddSeparator();
		var choose = _side.AddRow();
		Choice( choose, "What is adjusted", i => Part = (HoldPart)i, "Item", "Left hand", "Right hand" );
		choose = _side.AddRow();
		choose.Spacing = 8;
		Choice( choose, "What the handle does", i => Turning = i == 1, "Move", "Turn" );
		Choice( choose, "Where the adjustment counts", i => _scope = i, Scopes );
		string[] moves = { "Forward", "Left", "Up" }, turns = { "Roll", "Pitch", "Yaw" };
		for ( var i = 0; i < 3; i++ )
		{
			var axis = i;
			Slider( moves[i], "Inches along the item.", -8, 8, "in", () => Moves( Adjust() )[axis], v => Moves( Adjust( true ) )[axis] = v );
		}
		for ( var i = 0; i < 3; i++ )
		{
			var axis = i;
			Slider( turns[i], "Degrees about the item.", -90, 90, "°", () => Turns( Adjust() )[axis], v => Turns( Adjust( true ) )[axis] = v );
		}
		_handOnly = new[]
		{
			Slider( "Fingers", "Open or close the fingers.", -1, 1, "", () => Hand( Adjust() )?.Close ?? 0, v => Hand( Adjust( true ) ).Close = v ),
			Slider( "Elbow", "Turn the elbow out or in.", -60, 60, "°", () => Hand( Adjust() )?.Elbow ?? 0, v => Hand( Adjust( true ) ).Elbow = v ),
		};

		_side.AddSeparator();
		Slider( "Front hand", "Moves the hand on the barrel or handle forward or back, inches.", -12, 12, "in", () => Character?.Document.Front ?? 0, v => Character.Document.Front = v );
		Slider( "Calm", "How steady the item is.", 0, 1, "", () => Character?.Document.Calm ?? 0, v => Character.Document.Calm = v );
		Slider( "Weight", "How heavy the item is.", 0, 1, "", () => Character?.Document.Weight ?? 0, v => Character.Document.Weight = v );
		Slider( "Head", "How far the head comes to the item when it is used.", 0, 1, "", () => Character?.Document.Head ?? 0, v => Character.Document.Head = v );

		_side.AddStretchCell();

		_status = Layout.Add( new Label( this ) { WordWrap = true } );
	}

	private Button Press( Layout row, string text, string icon, string tip, Action clicked )
	{
		var button = row.Add( new Button( text, icon, this ) { ToolTip = tip } );
		button.Clicked = clicked;
		return button;
	}

	private void Choice( Layout row, string tip, Action<int> chosen, params string[] names )
	{
		var choice = row.Add( new SegmentedControl( this ) { ToolTip = tip }, names.Length );
		foreach ( var name in names )
			choice.AddOption( name );
		choice.OnSelectedChanged = name =>
		{
			chosen( Array.IndexOf( names, name ) );
			_changes = -1;
		};
	}

	private Widget Slider( string name, string tip, float low, float high, string unit, Func<float> read, Action<float> write )
	{
		var line = _side.Add( new Widget( this ) { ToolTip = tip } );
		line.Layout = Layout.Row();
		line.Layout.Spacing = 8;
		line.Layout.Add( new Label( name, line ) { FixedWidth = 84 } );
		var slider = line.Layout.Add( new FloatSlider( line ) { Minimum = low, Maximum = high, Value = 0 }, 1 );
		var value = line.Layout.Add( new Label( line ) { FixedWidth = 56 } );
		slider.OnValueEdited = () =>
		{
			if ( Character?.Frames is null )
				return;
			write( slider.Value );
			Character.Save();
		};
		_sliders.Add( (slider, value, read, unit) );
		return line;
	}

	private static GameObject Selected => SceneEditorSession.Active?.Selection.OfType<GameObject>().LastOrDefault();

	private void OpenToolgun()
	{
		if ( HoldToolgun.OpenWindow( Character?.Folder ?? Project.Current.GetRootPath() ) is { } problem )
			_status.Text = problem;
	}

	private HoldBlock Block
	{
		get
		{
			if ( Character is not { } character )
				return null;
			var time = character.Playhead;
			return character.Blocks.FirstOrDefault( b => time < b.To ) ?? character.Blocks.LastOrDefault();
		}
	}

	public void SetKind( string kind )
	{
		if ( Character is not { Frames: not null } character )
			return;
		character.OwnBlocks();
		if ( character.Document.BlockAt( character.Playhead ) is not { } block || block.Kind == kind )
			return;
		block.Kind = kind;
		block.Sure = 1;
		character.Save();
	}

	public HoldMoment MomentAt( float time ) =>
		Character?.Document.Moments.Where( m => MathF.Abs( m.At - time ) < m.Width * .5f ).MinBy( m => MathF.Abs( m.At - time ) );

	private static readonly HoldAdjust None = new();

	/// <summary>The adjustment the sliders show. With make it is there to be changed.</summary>
	private HoldAdjust Adjust( bool make = false )
	{
		if ( Character is not { } character )
			return None;
		var time = character.Playhead;
		if ( _scope == 0 )
			return character.Document.Adjust;
		if ( _scope == 1 )
		{
			if ( make )
				character.OwnBlocks();
			return character.Document.BlockAt( time )?.Adjust ?? None;
		}
		var moment = MomentAt( time );
		if ( moment is null && make )
			character.Document.Moments.Add( moment = new HoldMoment { At = time } );
		return moment?.Adjust ?? None;
	}

	private HoldHand Hand( HoldAdjust adjust ) => Part switch
	{
		HoldPart.Left => adjust.Left,
		HoldPart.Right => adjust.Right,
		_ => null,
	};

	private float[] Moves( HoldAdjust adjust ) => Hand( adjust )?.Move ?? adjust.Move;
	private float[] Turns( HoldAdjust adjust ) => Hand( adjust )?.Turn ?? adjust.Turn;

	/// <summary>From the handle in the view, along the item's axes.</summary>
	public void Move( Vector3 by ) => Add( Moves( Adjust( true ) ), by );
	public void Turn( Vector3 by ) => Add( Turns( Adjust( true ) ), by );

	private void Add( float[] to, Vector3 by )
	{
		for ( var i = 0; i < 3; i++ )
			to[i] += by[i];
		Character.Save();
	}

	[EditorEvent.Frame]
	private void Tick()
	{
		if ( _tool is null )
			return;
		try
		{
			Refresh();
		}
		catch ( MovieMakerChanged e )
		{
			Say( e.Message );
			Log.Info( $"{e.Message} ({e.InnerException?.Message})" );
		}
	}

	private void Refresh()
	{
		if ( !_tool.Movie.Alive || !Character.Renderer.IsValid() )
			return;
		FollowSelection();
		if ( _looked > .3f )
		{
			// What was done in Toolgun's window meanwhile.
			_looked = 0f;
			_tool.Follow();
			Character.Watch();
		}
		var character = Character;
		_view.Follow();
		_strip.Tick();
		if ( character == _showing && character.Changes == _changes && character.Playhead == _playhead )
			return;
		(_showing, _changes, _playhead) = (character, character.Changes, character.Playhead);
		_title.Text = character.Item.IsValid() ? $"{character.Renderer.GameObject.Name} holds {character.Item.Name}" : character.Renderer.GameObject.Name;
		_undo.Enabled = character.CanUndo;
		_redo.Enabled = character.CanRedo;
		foreach ( var line in _handOnly )
			line.Visible = Part != HoldPart.Item;
		foreach ( var (slider, value, read, unit) in _sliders )
		{
			var v = read();
			slider.Value = v;
			value.Text = unit == "" ? $"{v:0.00}" : $"{v:0.##} {unit}";
		}
		if ( Block is { } block )
			_kind.Selected = HoldStrip.Kinds.First( k => k.Kind == block.Kind ).Name;
		_status.Text = character.Problem ?? (character.Busy ? "Working…" : $"{Places( character.Frames?.Info.Marks.Count ?? 0 )} {character.Note}".Trim());
		_strip.Update();
	}

	private static string Places( int count ) => count switch
	{
		0 => "Press Apply in Movie Maker when it looks right.",
		1 => "One place is worth a look, marked yellow.",
		_ => $"{count} places are worth a look, marked yellow.",
	};

	/// <summary>Clicking another character in the scene shows that one.</summary>
	private void FollowSelection()
	{
		var selected = Selected;
		if ( selected == _clicked )
			return;
		_clicked = selected;
		var renderer = selected?.GetComponent<SkinnedModelRenderer>() ?? selected?.GetComponentInChildren<SkinnedModelRenderer>();
		if ( renderer?.BoneMergeTarget is { } wearer )
			renderer = wearer;
		if ( renderer?.Model is { } model && HoldItemTool.CanHold( model ) )
			_tool.Load( renderer );
	}
}
