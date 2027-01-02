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

	private static readonly string[] Scopes = { "Always", "This piece", "This moment" };
	private int _scope;

	private readonly Label _next, _note;
	private readonly HoldStrip _strip;
	private readonly HoldView _view;
	private Layout _side;
	private readonly Button _character, _undo, _redo, _open2;
	private readonly HoldSlot[] _slots;
	private readonly Button _removeOther, _with;
	private readonly SegmentedControl _part, _kind, _rest;
	private readonly Button _split, _remove, _addPart;
	private readonly List<Line> _lines = new();
	private readonly Layout _moves;
	private readonly Widget _moveSettings;
	private readonly SegmentedControl _place, _carrier, _trigger;
	private readonly Button _each, _keep, _reset, _removeGroup;
	private bool _eachFinger;
	private string _movesShown;
	private int _changes = -1;
	private float _playhead = -1f;
	private HoldCharacter _showing;
	private GameObject _clicked;
	private RealTimeSince _looked;

	private sealed record Line( Widget Row, FloatSlider Slider, Label Value, Func<float> Read, string Unit, Func<bool> Shown );

	/// <summary>Says why there is nothing to show. Toolgun can always be opened from here.</summary>
	public static void Say( string why )
	{
		Raised();
		_open._tool = null;
		_open._next.Text = why;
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
		AcceptDrops = true;
		Size = new Vector2( 1180, 780 );
		MinimumSize = new Vector2( 880, 560 );
		Layout = Layout.Row();
		Layout.Margin = 10;
		Layout.Spacing = 12;

		var left = Layout.AddColumn( 1 );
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
		var right = Layout.Add( new Widget( this ) { FixedWidth = 440 } );
		right.Layout = Layout.Column();
		right.Layout.Spacing = 6;
		_next = right.Layout.Add( new Label( right ) { WordWrap = true } );
		_next.SetStyles( "font-size: 14px; font-weight: 600; padding: 2px 0px 2px 0px;" );
		_note = right.Layout.Add( new Label( right ) { WordWrap = true, Visible = false } );
		_note.SetStyles( "color: #aaaaaa; padding-bottom: 4px;" );
		var scroll = right.Layout.Add( new ScrollArea( right ) { HorizontalScrollbarMode = ScrollbarMode.Off }, 1 );
		scroll.Canvas = new Widget( scroll );
		var all = scroll.Canvas.Layout = Layout.Column();
		all.Margin = new Sandbox.UI.Margin( 0, 0, 10, 0 );
		all.Spacing = 4;

		_side = Section( all, "Character" );
		var row = _side.AddRow();
		row.Spacing = 6;
		_character = Press( row, "", "person", "Choose another character of the movie, or click one in the scene.", ChooseCharacter, 1 );
		_undo = Press( row, "", "undo", "Undo", () => Character?.Undo() );
		_redo = Press( row, "", "redo", "Redo", () => Character?.Redo() );
		_open2 = Press( row, "Open in Toolgun", "open_in_new", "The same in Toolgun's window. Changes show in both.", OpenToolgun );

		_side = Section( all, "Item" );
		row = _side.AddRow();
		row.Spacing = 6;
		_slots = new[] { row.Add( new HoldSlot( this, 0 ), 1 ), row.Add( new HoldSlot( this, 1 ), 1 ) };
		row = _side.AddRow();
		row.Spacing = 6;
		Press( row, "Use selected", "ads_click", "The object selected in the scene becomes this item. You can also drag it here.", () => Character?.UseItem( Selected ) );
		_with = Press( row, "Carried by one", "group", "Someone else of the movie takes the other end, such as of a couch.", ChooseWith );
		_removeOther = Press( row, "Remove second item", "close", "The character holds only the first item again.", () => Character?.RemoveOther() );
		row.AddStretchCell();

		_side = Section( all, "This piece" );
		_kind = Choice( _side.AddRow(), "What the hands do at this time", name => SetKind( HoldStrip.Kinds.First( k => k.Name == name ).Kind ), HoldStrip.Kinds.Select( k => k.Name ).ToArray() );
		_rest = Choice( _side.AddRow(), "Where the item is while nothing holds it", name => SetRest( HoldStrip.Rests.First( r => r.Name == name ).Id ), HoldStrip.Rests.Select( r => r.Name ).ToArray() );
		Slider( "Change takes", "Seconds the hands take to get from the piece before into this one.", 0, 1.5f, "s", () => Block?.Ease ?? 0, v =>
		{
			Character.OwnBlocks();
			if ( Character.Settings.BlockAt( Character.Playhead ) is { } block )
				block.Ease = v;
		} );
		row = _side.AddRow();
		row.Spacing = 6;
		_split = Press( row, "Split here", "content_cut", "Two pieces from here on. A double-click on the strip does it too.", () => Split( Character?.Playhead ?? 0 ) );
		_remove = Press( row, "Remove this piece", "delete", "The piece before it takes its time.", RemoveBlock );
		Press( row, "Find again", "auto_fix_high", "Toolgun finds the pieces from the motion again.", FindAgain );
		row.AddStretchCell();

		_side = Section( all, "Move and turn" );
		row = _side.AddRow();
		row.Spacing = 8;
		_part = Choice( row, "What is adjusted. You can also click it in the view.", name => Part = (HoldPart)Array.IndexOf( PartNames, name ), PartNames );
		Choice( row, "What the handle in the view does", name => Turning = name == "Turn", "Move", "Turn" );
		Choice( _side.AddRow(), "Where the adjustment counts", name => _scope = Array.IndexOf( Scopes, name ), Scopes );
		Axes( "Inches along the item.", "Degrees about the item.", 8, () => Moves( Adjust() ), () => Moves( Adjust( true ) ), () => Turns( Adjust() ), () => Turns( Adjust( true ) ), () => !Turning, () => Turning );
		Slider( "Fingers", "Left opens the fingers, right closes them.", -1, 1, "", () => Hand( Adjust() )?.Close ?? 0, v => Hand( Adjust( true ) ).Close = v, () => Part != HoldPart.Item );
		Slider( "Elbow", "Turn the elbow out or in.", -60, 60, "°", () => Hand( Adjust() )?.Elbow ?? 0, v => Hand( Adjust( true ) ).Elbow = v, () => Part != HoldPart.Item );

		_trigger = Choice( _side.AddRow(), "The index finger of the hand at the trigger", name =>
		{
			if ( Character?.Frames is null )
				return;
			Adjust( true ).Trigger = Triggers[Array.IndexOf( TriggerNames, name )];
			Character.Save();
		}, TriggerNames );
		for ( var i = 0; i < 5; i++ )
		{
			var finger = i;
			Slider( FingerNames[i], "Left opens this finger, right closes it.", -1, 1, "", () => Hand( Adjust() )?.Fingers[finger] ?? 0, v => Hand( Adjust( true ) ).Fingers[finger] = v, () => _eachFinger && Part != HoldPart.Item );
		}
		row = _side.AddRow();
		row.Spacing = 6;
		_each = Press( row, "Each finger", "front_hand", "A slider for every finger.", () =>
		{
			_eachFinger = !_eachFinger;
			_changes = -1;
		} );
		_keep = Press( row, "Keep for this item", "push_pin", "Saves the hands as they are set under Always with the item, for every character that holds it.", () => _ = KeepHands() );
		_reset = Press( row, "Reset", "restart_alt", "Takes back what is adjusted here: always, in this piece or at this moment.", ResetAdjust );
		row.AddStretchCell();

		_side = Section( all, "Hands and parts that move" );
		_moves = _side.AddColumn();
		_moves.Spacing = 2;
		row = _side.AddRow();
		row.Spacing = 6;
		Press( row, "Hand move", "add", "A hand goes somewhere for a moment and comes back, such as to the magazine.", AddAction );
		_addPart = Press( row, "Part move", "add", "A part of the item moves, such as the magazine or the bolt.", AddPart );
		row.AddStretchCell();
		_moveSettings = _side.Add( new Widget( this ) );
		var outside = _side;
		_side = _moveSettings.Layout = Layout.Column();
		_side.Spacing = 4;
		_place = Choice( _side.AddRow(), "Where the hand goes", name => EditAction( a => a.Place = Places[Array.IndexOf( PlaceNames, name )] ), PlaceNames );
		_carrier = Choice( _side.AddRow(), "What moves the part", name => EditPart( m => m.Hand = name == Carriers[0] ? null : name == Carriers[1] ? "left" : "right" ), Carriers );
		Slider( "At", "Seconds from the start.", 0, 10, "s", () => Action?.At ?? PartMove?.At ?? 0, v => { if ( Action is { } a ) a.At = v; else if ( PartMove is { } m ) m.At = v; } );
		Slider( "Stays", "Seconds it stays there.", 0, 5, "s", () => Action?.Stay ?? PartMove?.Stay ?? 0, v => { if ( Action is { } a ) a.Stay = v; else if ( PartMove is { } m ) m.Stay = v; } );
		Slider( "Travel time", "Seconds the way there takes, and the way back.", 0, 1.5f, "s", () => Action?.Ease ?? PartMove?.Ease ?? 0, v => { if ( Action is { } a ) a.Ease = v; else if ( PartMove is { } m ) m.Ease = v; } );
		Axes( "Inches along the item. Click the item in the view to set the spot.", "", 40, () => Action?.Spot ?? NoAxes, () => Action.Spot, () => NoAxes, () => NoAxes, () => Action is { Place: "item" }, () => false );
		Axes( "Inches along the item.", "Degrees about the item.", 12, () => PartMove?.Move ?? NoAxes, () => PartMove.Move, () => PartMove?.Turn ?? NoAxes, () => PartMove.Turn, () => PartMove is { Hand: null }, () => PartMove is { Hand: null } );
		row = _side.AddRow();
		Press( row, "Remove this move", "delete", "", RemoveMove );
		_removeGroup = Press( row, "Remove whole reload", "delete_sweep", "All moves that were made with it.", RemoveGroup );
		row.AddStretchCell();
		_side = outside;

		_side = Section( all, "How it is carried", open: false );
		Slider( "Front hand", "Moves the hand on the barrel or handle forward or back, inches.", -12, 12, "in", () => Character?.Settings.Front ?? 0, v => Character.Settings.Front = v );
		Slider( "Keep upright", "In one hand, turns the item until its top is up. For motions that were recorded without it.", 0, 1, "", () => Character?.Settings.Upright ?? Character?.Info?.Upright ?? 0, v => Character.Settings.Upright = v );
		Slider( "Smooth", "How steady the item is: more takes out shaking.", 0, 1, "", () => Character?.Settings.Calm ?? 0, v => Character.Settings.Calm = v );
		Slider( "Weight", "How heavy the item is.", 0, 1, "", () => Character?.Settings.Weight ?? 0, v => Character.Settings.Weight = v );
		Slider( "Head to sights", "How far the head comes to the item when it is used.", 0, 1, "", () => Character?.Settings.Head ?? 0, v => Character.Settings.Head = v );
		all.AddStretchCell();
	}

	private static readonly string[] Triggers = { "auto", "on", "along" };
	private static readonly string[] TriggerNames = { "Automatic", "On the trigger", "Along the side" };
	private static readonly string[] FingerNames = { "Thumb", "Index", "Middle", "Ring", "Little" };
	private static readonly string[] PartNames = { "Item", "Left hand", "Right hand" };
	private static readonly string[] Places = { "item", "hip", "chest", "back" };
	private static readonly string[] PlaceNames = { "Item", "Hip", "Chest", "Back" };
	private static readonly string[] Carriers = { "By itself", "Left hand", "Right hand" };
	private static readonly float[] NoAxes = new float[3];

	/// <summary>A heading that folds what is under it.</summary>
	private Layout Section( Layout to, string name, bool open = true )
	{
		var body = new Widget( this ) { Visible = open };
		body.Layout = Layout.Column();
		body.Layout.Margin = new Sandbox.UI.Margin( 2, 4, 2, 8 );
		body.Layout.Spacing = 6;
		to.Add( new HoldHeading( this, name, body ) );
		to.Add( body );
		return body.Layout;
	}

	private Button Press( Layout row, string text, string icon, string tip, Action clicked, int stretch = 0 )
	{
		var button = row.Add( new Button( text, icon, this ) { ToolTip = tip }, stretch );
		button.Clicked = clicked;
		return button;
	}

	private SegmentedControl Choice( Layout row, string tip, Action<string> chosen, params string[] names )
	{
		var choice = row.Add( new SegmentedControl( this ) { ToolTip = tip }, names.Length );
		foreach ( var name in names )
			choice.AddOption( name );
		choice.OnSelectedChanged = name =>
		{
			chosen( name );
			_changes = -1;
		};
		return choice;
	}

	private static readonly string[] MoveNames = { "Forward", "Left", "Up" }, TurnNames = { "Roll", "Pitch", "Yaw" };

	private void Axes( string moveTip, string turnTip, float reach, Func<float[]> moves, Func<float[]> toMoves, Func<float[]> turns, Func<float[]> toTurns, Func<bool> moving, Func<bool> turning )
	{
		for ( var i = 0; i < 3; i++ )
		{
			var axis = i;
			Slider( MoveNames[i], moveTip, -reach, reach, "in", () => moves()[axis], v => toMoves()[axis] = v, moving );
		}
		for ( var i = 0; i < 3; i++ )
		{
			var axis = i;
			Slider( TurnNames[i], turnTip, -90, 90, "°", () => turns()[axis], v => toTurns()[axis] = v, turning );
		}
	}

	private void Slider( string name, string tip, float low, float high, string unit, Func<float> read, Action<float> write, Func<bool> shown = null )
	{
		var line = _side.Add( new Widget( this ) { ToolTip = tip } );
		line.Layout = Layout.Row();
		line.Layout.Spacing = 8;
		line.Layout.Add( new Label( name, line ) { FixedWidth = 84 } );
		var slider = line.Layout.Add( new FloatSlider( line ) { Minimum = low, Maximum = high, Value = 0 }, 1 );
		var value = line.Layout.Add( new Label( line ) { FixedWidth = 56 } );
		slider.OnValueEdited = () =>
		{
			if ( Character?.Frames is null || shown?.Invoke() == false )
				return;
			write( slider.Value );
			Character.Save();
		};
		_lines.Add( new( line, slider, value, read, unit, shown ) );
	}

	/// <summary>All characters of the movie, with a search when there are many.</summary>
	private void ChooseCharacter()
	{
		var rows = HoldList.Rows.Where( r => r.Id != "" ).ToArray();
		var menu = new ContextMenu( this ) { Searchable = rows.Length > 8 };
		foreach ( var row in rows )
			menu.AddOption( string.IsNullOrEmpty( row.Holds ) ? row.Name : $"{row.Name}  ({row.Holds})", "person", () => _tool?.Load( row.Id ) );
		if ( rows.Length == 0 )
			menu.AddOption( "No character in this movie yet" ).Enabled = false;
		menu.OpenAtCursor();
	}

	private void ChooseWith()
	{
		if ( Character is not { } character )
			return;
		var own = System.IO.Path.GetFileName( character.Folder );
		var rows = HoldList.Rows.Where( r => r.Id != "" && r.Id != own ).ToArray();
		var menu = new ContextMenu( this ) { Searchable = rows.Length > 8 };
		menu.AddOption( "Nobody", "person", () => character.CarryWith( null ) );
		foreach ( var row in rows )
			menu.AddOption( row.Name, "group", () => character.CarryWith( row.Id ) );
		menu.OpenAtCursor();
	}

	public override void OnDragHover( DragEvent ev )
	{
		if ( Dropped( ev ) is not null )
			ev.Action = Editor.DropAction.Link;
	}

	/// <summary>An object of the scene dropped here becomes the item.</summary>
	public override void OnDragDrop( DragEvent ev )
	{
		if ( Dropped( ev ) is { } item )
			Character?.UseItem( item );
	}

	private static GameObject Dropped( DragEvent ev ) => ev.Data.OfType<GameObject>().FirstOrDefault();

	// ---- holds ----

	public void SetRest( string rest )
	{
		if ( Character is not { Frames: not null } character )
			return;
		character.OwnBlocks();
		if ( character.Settings.BlockAt( character.Playhead ) is not { } block || block.Rest == rest )
			return;
		block.Rest = rest;
		character.Save();
	}

	public void Split( float time )
	{
		if ( Character is not { Frames: not null } character )
			return;
		character.OwnBlocks();
		var settings = character.Settings;
		if ( settings.BlockAt( time ) is not { } block || time - settings.StartOf( block ) < .05f || block.To - time < .05f )
			return;
		settings.Blocks.Insert( settings.Blocks.IndexOf( block ), new HoldBlock { To = time, Kind = block.Kind, Rest = block.Rest, Ease = block.Ease } );
		character.Save();
	}

	public void RemoveBlock()
	{
		if ( Character is not { Frames: not null } character )
			return;
		character.OwnBlocks();
		var blocks = character.Settings.Blocks;
		if ( blocks.Count < 2 || character.Settings.BlockAt( character.Playhead ) is not { } block )
			return;
		// The one before it takes its time, or the next when it is the first.
		var i = blocks.IndexOf( block );
		if ( i > 0 )
			blocks[i - 1].To = block.To;
		blocks.RemoveAt( i );
		character.Save();
	}

	public void FindAgain()
	{
		if ( Character is not { Frames: not null } character )
			return;
		character.Settings.Blocks.Clear();
		character.Save();
	}

	// ---- moves ----

	/// <summary>The hand action or part that is chosen, by its place in the list: the objects change with every reload.</summary>
	private int _action = -1, _partMove = -1;

	public HoldAction Action => Character?.Settings.Actions.ElementAtOrDefault( _action );
	public HoldPartMove PartMove => Character?.Settings.Parts.ElementAtOrDefault( _partMove );

	public void ChooseAction( int i )
	{
		(_action, _partMove, _chosen) = (i, -1, null);
		if ( Action is { } action )
			Character.Playhead = action.At;
		_changes = -1;
	}

	public void ChoosePart( int i )
	{
		(_action, _partMove, _chosen) = (-1, i, null);
		if ( PartMove is { } move )
			Character.Playhead = move.At;
		_changes = -1;
	}

	private void AddAction()
	{
		if ( Character is not { Frames: not null } character )
			return;
		var menu = new ContextMenu( this );
		for ( var i = 0; i < Places.Length; i++ )
		{
			var place = Places[i];
			menu.AddOption( $"To the {place}", "back_hand", () =>
			{
				var actions = character.Settings.Actions;
				actions.Add( new HoldAction { At = character.Playhead, Side = FreeHand( character, character.Playhead ), Place = place } );
				character.Save();
				ChooseAction( actions.Count - 1 );
			} );
		}
		if ( Magazine( character ) is not null )
		{
			menu.AddSeparator();
			AddReload( menu );
		}
		menu.OpenAtCursor();
	}

	/// <summary>The hand that is not on the item at this time, or not at the main grip while both are.</summary>
	private static string FreeHand( HoldCharacter character, float time ) => (character.Blocks.FirstOrDefault( b => time < b.To ) ?? character.Blocks.LastOrDefault())?.Kind switch
	{
		"left" => "right",
		"right" => "left",
		_ => character.Info?.Main == "left" ? "right" : "left",
	};

	private const float ReloadSeconds = 2.3f;

	/// <summary>Near the end it starts early enough to be over in time.</summary>
	private static float ReloadFrom( HoldCharacter character ) => Math.Clamp( character.Playhead, 0f, Math.Max( character.Seconds - ReloadSeconds, 0f ) );

	/// <summary>The entry of a menu that adds a reload, or says why it cannot be here.</summary>
	public void AddReload( Editor.Menu menu )
	{
		if ( Character is not { Frames: not null } character || Magazine( character ) is not { } magazine )
			return;
		var from = ReloadFrom( character );
		var why = (character.Blocks.FirstOrDefault( b => from < b.To ) ?? character.Blocks.LastOrDefault())?.Kind == "free" ? "nobody holds it here" : character.Seconds < ReloadSeconds ? $"needs {ReloadSeconds} s" : null;
		var option = menu.AddOption( why is null ? "Reload here" : $"Reload ({why})", "autorenew", () => Reload( character, magazine ) );
		option.Enabled = why is null;
	}

	private static string Magazine( HoldCharacter character ) =>
		character.Parts.FirstOrDefault( p => p.Contains( "mag", StringComparison.OrdinalIgnoreCase ) || p.Contains( "clip", StringComparison.OrdinalIgnoreCase ) );

	/// <summary>The free hand takes the magazine to the hip and brings a new one. All of it can be changed in the list.</summary>
	public void Reload( HoldCharacter character, string magazine )
	{
		var from = ReloadFrom( character );
		var (hand, settings, spot) = (FreeHand( character, from ), character.Settings, character.SpotOf( magazine ));
		var group = settings.Actions.Select( a => a.Group ).Concat( settings.Parts.Select( p => p.Group ) ).DefaultIfEmpty().Max() + 1;
		settings.Actions.Add( new HoldAction { At = from + .4f, Stay = .1f, Ease = .35f, Side = hand, Spot = spot, Group = group } );
		settings.Actions.Add( new HoldAction { At = from + 1.05f, Stay = .15f, Ease = .35f, Side = hand, Place = "hip", Group = group } );
		settings.Actions.Add( new HoldAction { At = from + 1.75f, Stay = .15f, Ease = .35f, Side = hand, Spot = spot, Group = group } );
		settings.Parts.Add( new HoldPartMove { Part = magazine, At = from + .45f, Stay = 1.35f, Hand = hand, Group = group } );
		character.Save();
		ChooseAction( settings.Actions.Count - 3 );
	}

	private void AddPart()
	{
		if ( Character is not { Frames: not null } character )
			return;
		var menu = new ContextMenu( this ) { Searchable = character.Parts.Count > 10 };
		foreach ( var part in character.Parts )
		{
			menu.AddOption( part, "settings", () =>
			{
				character.Settings.Parts.Add( new HoldPartMove { Part = part, At = character.Playhead, Move = new[] { -1f, 0f, 0f } } );
				character.Save();
				ChoosePart( character.Settings.Parts.Count - 1 );
			} );
		}
		menu.OpenAtCursor();
	}

	private void EditAction( Action<HoldAction> change )
	{
		if ( Action is not { } action )
			return;
		change( action );
		Character.Save();
	}

	private void EditPart( Action<HoldPartMove> change )
	{
		if ( PartMove is not { } move )
			return;
		change( move );
		Character.Save();
	}

	/// <summary>Delete on the strip: what was clicked last there, and nothing else.</summary>
	public void RemoveChosen( bool move )
	{
		if ( move )
			RemoveGroup();
		else
			RemoveBlock();
	}

	private int Group => Action?.Group ?? PartMove?.Group ?? 0;

	public void RemoveGroup()
	{
		if ( Group is not (> 0 and var group) )
		{
			RemoveMove();
			return;
		}
		Character.Settings.Actions.RemoveAll( a => a.Group == group );
		Character.Settings.Parts.RemoveAll( p => p.Group == group );
		_action = _partMove = -1;
		Character.Save();
	}

	/// <summary>What can be done with the chosen move, for a right click on its mark.</summary>
	public void OpenMoveMenu()
	{
		var menu = new Editor.Menu( this );
		menu.AddOption( "Remove this move", "delete", RemoveMove );
		if ( Group > 0 )
			menu.AddOption( "Remove whole reload", "delete_sweep", RemoveGroup );
		menu.OpenAtCursor();
	}

	/// <summary>The chosen move to another time, with all that were made with it.</summary>
	public void DragTo( float time )
	{
		if ( Character is not { } character || (Action?.At ?? PartMove?.At) is not { } was )
			return;
		var (actions, parts) = (character.Settings.Actions.Where( a => a == Action || Group > 0 && a.Group == Group ).ToArray(), character.Settings.Parts.Where( p => p == PartMove || Group > 0 && p.Group == Group ).ToArray());
		var times = actions.Select( a => a.At ).Concat( parts.Select( p => p.At ) ).ToArray();
		var by = Math.Clamp( time - was, -times.Min(), Math.Max( character.Seconds - times.Max(), 0f ) );
		foreach ( var a in actions )
			a.At += by;
		foreach ( var p in parts )
			p.At += by;
		character.Playhead = was + by;
		character.Save();
	}

	private async System.Threading.Tasks.Task KeepHands()
	{
		if ( Character is not { } character )
			return;
		if ( await character.Keep() && this.IsValid() )
			(_said, _saidAt) = ($"Kept for {character.Item?.Name}.", 0f);
		_changes = -1;
	}

	private string _said;
	private RealTimeSince _saidAt;

	private void ResetAdjust()
	{
		if ( Character is not { Frames: not null } character )
			return;
		if ( _scope == 0 )
			character.Settings.Adjust = new();
		else if ( _scope == 1 && character.Settings.BlockAt( character.Playhead ) is { } block )
			block.Adjust = new();
		else if ( _scope == 2 && MomentAt( character.Playhead ) is { } moment )
			character.Settings.Moments.Remove( moment );
		else
			return;
		character.Save();
	}

	/// <summary>The lists are sorted and read anew: what was chosen stays chosen, and nothing in another list.</summary>
	private void KeepChosen( bool same )
	{
		string Text( object o ) => System.Text.Json.JsonSerializer.Serialize( o );
		var settings = Character.Settings;
		if ( !same )
			_action = _partMove = -1;
		else if ( settings != _chosenIn && _chosen is not null )
		{
			// Read anew. A changed one is where it was, unless there are more or fewer.
			if ( _action >= 0 )
				_action = settings.Actions.FindIndex( a => Text( a ) == _chosen ) is >= 0 and var action ? action : settings.Actions.Count == _count ? _action : -1;
			else if ( _partMove >= 0 )
				_partMove = settings.Parts.FindIndex( p => Text( p ) == _chosen ) is >= 0 and var part ? part : settings.Parts.Count == _count ? _partMove : -1;
		}
		(_chosenIn, _count) = (settings, _action >= 0 ? settings.Actions.Count : settings.Parts.Count);
		_chosen = Action is { } a ? Text( a ) : PartMove is { } p ? Text( p ) : null;
	}

	private string _chosen;
	private HoldSettings _chosenIn;
	private int _count;
	private object _chosenOf;

	private void RemoveMove()
	{
		if ( Action is not null )
			Character.Settings.Actions.RemoveAt( _action );
		else if ( PartMove is not null )
			Character.Settings.Parts.RemoveAt( _partMove );
		else
			return;
		_action = _partMove = -1;
		Character.Save();
	}

	private static string NameOf( HoldAction a ) =>
		$"{a.At:0.00} s   {(a.Side == "left" ? "Left" : "Right")} hand to the {a.Place}";

	private static string NameOf( HoldPartMove m ) =>
		$"{m.At:0.00} s   {m.Part} {(m.Hand is null ? "moves" : $"with the {m.Hand} hand")}";

	/// <summary>The list, built again when something in it changed.</summary>
	private void ShowMoves( HoldSettings settings )
	{
		var rows = settings.Actions.Select( ( a, i ) => (a.At, Name: NameOf( a ), Chosen: i == _action, Click: (Action)(() => ChooseAction( i )), Icon: "back_hand") )
			.Concat( settings.Parts.Select( ( m, i ) => (m.At, Name: NameOf( m ), Chosen: i == _partMove, Click: (Action)(() => ChoosePart( i )), Icon: "settings") ) )
			.OrderBy( r => r.At ).ToArray();
		var text = string.Join( "|", rows.Select( r => $"{r.Name}{r.Chosen}" ) );
		if ( text == _movesShown )
			return;
		_movesShown = text;
		_moves.Clear( true );
		foreach ( var row in rows )
			_moves.Add( new HoldRow( this, row.Name, row.Icon, row.Chosen, row.Click ) );
	}

	/// <summary>A click on the item in the view, in its own axes, sets where the chosen hand goes.</summary>
	public bool SetSpot( Vector3 at, Vector3 outwards )
	{
		if ( Action is not { Place: "item" } action )
			return false;
		action.Spot = new[] { at.x, at.y, at.z };
		action.Out = new[] { outwards.x, outwards.y, outwards.z };
		Character.Save();
		return true;
	}

	/// <summary>Chooses what is adjusted, as a click in the view does.</summary>
	public void Choose( HoldPart part, int item )
	{
		if ( part == HoldPart.Item && Character is { } character && item != character.Which )
			character.Choose( item );
		Part = part;
		_part.Selected = PartNames[(int)part];
		_changes = -1;
	}

	private static GameObject Selected => SceneEditorSession.Active?.Selection.OfType<GameObject>().LastOrDefault();

	private void OpenToolgun()
	{
		if ( HoldToolgun.OpenWindow( Character?.Folder ?? Project.Current.GetRootPath() ) is { } problem )
			_next.Text = problem;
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

	/// <summary>The hand the chosen item is in: what is set counts before what the last fit says.</summary>
	private static string MainOf( HoldCharacter character ) =>
		character.Document.Main is not { } main ? character.Info?.Main : character.Which == 0 ? main : main == "left" ? "right" : "left";

	public void SetKind( string kind )
	{
		if ( Character is not { Frames: not null } character )
			return;
		if ( kind is "left" or "right" && character.Document.Other is { } other && MainOf( character ) != kind )
		{
			// Each hand has one: they change hands together. Holds that are found are found anew.
			character.Document.SwapHands();
			other.SwapHands();
			character.Document.Main = character.Which == 0 ? kind : kind == "left" ? "right" : "left";
			if ( character.Settings.BlockAt( character.Playhead ) is { Kind: "free" } let )
				let.Kind = kind;
			character.Save();
			return;
		}
		// Clicked again before the swap is fitted: the holds shown are still the ones before it.
		if ( character.Document.Other is not null && character.Busy && character.Settings.Blocks.Count == 0 )
			return;
		character.OwnBlocks();
		if ( character.Settings.BlockAt( character.Playhead ) is not { } block || block.Kind == kind )
			return;
		block.Kind = kind;
		block.Sure = 1;
		character.Save();
	}

	public HoldMoment MomentAt( float time ) =>
		Character?.Settings.Moments.Where( m => MathF.Abs( m.At - time ) < m.Width * .5f ).MinBy( m => MathF.Abs( m.At - time ) );

	private static readonly HoldAdjust None = new();

	/// <summary>The adjustment the sliders show. With make it is there to be changed.</summary>
	private HoldAdjust Adjust( bool make = false )
	{
		if ( Character is not { } character )
			return None;
		var time = character.Playhead;
		if ( _scope == 0 )
			return character.Settings.Adjust;
		if ( _scope == 1 )
		{
			if ( make )
				character.OwnBlocks();
			return character.Settings.BlockAt( time )?.Adjust ?? None;
		}
		var moment = MomentAt( time );
		if ( moment is null && make )
			character.Settings.Moments.Add( moment = new HoldMoment { At = time } );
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
		if ( _said is not null && _saidAt > 4f )
			(_said, _changes) = (null, -1);
		var character = Character;
		_view.Follow();
		_strip.Tick();
		if ( character == _showing && character.Changes == _changes && character.Playhead == _playhead )
			return;
		(_showing, _changes, _playhead) = (character, character.Changes, character.Playhead);
		var of = (character, character.Which, character.Item);
		KeepChosen( of.Equals( _chosenOf ) );
		_chosenOf = of;
		_character.Text = character.Renderer.GameObject.Name;
		_undo.Enabled = character.CanUndo;
		_redo.Enabled = character.CanRedo;
		foreach ( var slot in _slots )
			slot.Update();
		_removeOther.Visible = character.Document.Other is not null;
		_with.Text = character.With is { } with ? $"Carried with {with.Renderer.GameObject.Name}" : character.Document.With is null ? "Carried by one" : "Carried with";
		_with.Visible = character.Document.Other is null;
		_slots[1].Visible = character.Document.With is null;
		var ready = character.Frames is not null;
		var block = Block;
		if ( block is not null )
		{
			_kind.Selected = HoldStrip.Kinds.First( k => k.Kind == block.Kind ).Name;
			_rest.Selected = HoldStrip.Rests.First( r => r.Id == (block.Rest ?? "fall") ).Name;
		}
		_rest.Visible = block?.Kind == "free";
		_split.Enabled = ready;
		_remove.Enabled = ready && character.Blocks.Count > 1;
		_addPart.Visible = character.Parts.Count > 0;
		_trigger.Visible = character.Info is { HasTrigger: true } info && Part == (info.Main == "left" ? HoldPart.Left : HoldPart.Right);
		_trigger.Selected = TriggerNames[Math.Max( Array.IndexOf( Triggers, Adjust().Trigger ), 0 )];
		_each.Visible = Part != HoldPart.Item;
		_keep.Enabled = ready && !character.Busy && character.CarriesFor is null && character.Document.With is null && (character.Settings.Adjust.Left.Changed || character.Settings.Adjust.Right.Changed);
		_reset.Enabled = ready && (_scope == 2 ? MomentAt( character.Playhead ) is not null : Adjust().Any);
		_removeGroup.Visible = Group > 0;
		ShowMoves( character.Settings );
		_moveSettings.Visible = Action is not null || PartMove is not null;
		_place.Visible = Action is not null;
		_carrier.Visible = PartMove is not null;
		if ( Action is { } action )
			_place.Selected = PlaceNames[Math.Max( Array.IndexOf( Places, action.Place ), 0 )];
		if ( PartMove is { } move )
			_carrier.Selected = Carriers[move.Hand switch { "left" => 1, "right" => 2, _ => 0 }];
		foreach ( var line in _lines )
		{
			line.Row.Visible = line.Shown?.Invoke() ?? true;
			var v = line.Read();
			line.Slider.Value = v;
			line.Value.Text = line.Unit == "" ? $"{v:0.00}" : $"{v:0.##} {line.Unit}";
		}
		_next.Text = _said is not null && character.Problem is null ? _said : Next( character );
		_note.Text = character.Note ?? "";
		_note.Visible = character.Note is not null;
		_strip.Update();
	}

	/// <summary>The one thing to do now.</summary>
	private static string Next( HoldCharacter character )
	{
		if ( character.Problem is { } problem )
			return problem;
		if ( character.CarriesFor is { } owner )
			return $"Carries {owner.Items[0]?.Name} with {owner.Renderer.GameObject.Name}. Everything is set there.";
		if ( character.Busy || character.Frames is null )
			return "Working…";
		if ( character.Document.With is not null && MathF.Abs( character.Frames.Info.Apart ) > 8f )
			return $"The two stand {MathF.Abs( character.Frames.Info.Apart ):0} in too {(character.Frames.Info.Apart > 0 ? "close together" : "far apart")} for it. Move one of them.";
		var marks = character.Info?.Marks.Count ?? 0;
		return marks switch
		{
			0 => "Looks good? Press Apply in Movie Maker.",
			1 => "One place is worth a look, marked yellow. Then press Apply in Movie Maker.",
			_ => $"{marks} places are worth a look, marked yellow. Then press Apply in Movie Maker.",
		};
	}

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
