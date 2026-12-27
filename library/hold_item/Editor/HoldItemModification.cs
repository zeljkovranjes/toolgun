using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Editor;
using Editor.MovieMaker;
using Sandbox;
using Sandbox.MovieMaker;
using Sandbox.MovieMaker.Compiled;

namespace HoldItem;

/// <summary>
/// Movie Maker's Hold item: the character of the selected track holds an item in the selected
/// time. Shows the result as a pending change, which Apply puts into the movie.
/// </summary>
[MovieModification( "Hold item",
	Description = "The character holds an item with one or both hands, or uses it.",
	Group = "Toolgun",
	Icon = "back_hand" )]
public sealed class HoldItemModification : BlendModification
{
	private readonly Dictionary<SkinnedModelRenderer, HoldCharacter> _characters = new();
	private MovieTimeRange _range;

	/// <summary>The character the window shows. Others keep what was set for them.</summary>
	public HoldCharacter Shown { get; private set; }

	/// <summary>Names the folder of the character shown, for Toolgun's window and from it.</summary>
	private static string OpenPath => Path.Combine( HoldCharacter.Root, "open.txt" );
	private string _open;

	public Session Session => EditMode.Session;

	/// <summary>Whether this is still Movie Maker's pending change.</summary>
	public bool Alive => EditMode?.Modification == this;

	public override bool CanStart( TrackListView trackList, TimeSelection selection ) =>
		trackList.LastSelected.GetSkinnedModelRendererTrack() is (_, _, { Model: { } model }) && CanHold( model );

	/// <summary>A character with two arms.</summary>
	public static bool CanHold( Model model ) => HandBone( model, left: true ) is not null && HandBone( model, left: false ) is not null;

	public static string HandBone( Model model, bool left ) =>
		model.Bones.AllBones.Select( b => b.Name ).FirstOrDefault( n => n.Contains( "hand", StringComparison.OrdinalIgnoreCase ) && !n.Contains( "ik", StringComparison.OrdinalIgnoreCase )
			&& (n.EndsWith( left ? "_l" : "_r", StringComparison.OrdinalIgnoreCase ) || n.Contains( left ? "left" : "right", StringComparison.OrdinalIgnoreCase )) );

	public override void AddControls( ToolBarGroup group ) =>
		group.AddAction( new ToolBarItemDisplay( "Hold item", "back_hand", "Show the holds and adjustments." ), () => HoldWindow.Open( this ) );

	public override void Start( TrackListView trackList, TimeSelection selection )
	{
		if ( trackList.LastSelected.GetSkinnedModelRendererTrack() is not (_, var track, { Model: not null } renderer) )
			return;
		// What is shown now is not part of the motion that is read.
		ClearPreview();
		_characters.Clear();
		_range = selection.TotalTimeRange;
		Load( renderer, track );
		HoldWindow.Open( this );
	}

	/// <summary>Shows another character of the movie, with what it holds.</summary>
	public bool Load( SkinnedModelRenderer renderer )
	{
		if ( renderer == Shown?.Renderer )
			return true;
		var track = Session.Project.Tracks.OfType<ProjectReferenceTrack<SkinnedModelRenderer>>().FirstOrDefault( t => Session.Binder.Get( t ).Value == renderer );
		if ( track is null )
			return false;
		Load( renderer, track );
		return true;
	}

	private void Load( SkinnedModelRenderer renderer, ProjectReferenceTrack<SkinnedModelRenderer> track )
	{
		if ( !_characters.TryGetValue( renderer, out var character ) )
			_characters[renderer] = character = new HoldCharacter( this, renderer, track.Parent!.Id, track.Id, _range );
		Shown = character;
		_open = Path.GetFileName( character.Folder );
		File.WriteAllText( OpenPath, _open );
	}

	/// <summary>Shows the character chosen in Toolgun's window.</summary>
	public void Follow()
	{
		if ( !File.Exists( OpenPath ) || File.ReadAllText( OpenPath ).Trim() is not { Length: > 0 } open || open == _open )
			return;
		_open = open;
		var track = Session.Project.Tracks.OfType<ProjectReferenceTrack<SkinnedModelRenderer>>().FirstOrDefault( t => t.Parent is { } parent && HoldCharacter.FolderName( parent.Id ) == open );
		if ( track is not null && Session.Binder.Get( track ).Value is { } renderer )
			Load( renderer, track );
	}

	/// <summary>A character's result as Movie Maker's pending change.</summary>
	public void Show( HoldCharacter character )
	{
		CompiledReferenceTrack<GameObject> item = null;
		if ( character.Item.IsValid() )
			item = Reference( RecordCreatedTracks( () => Session.GetOrCreateTrack( character.Item ) ) );
		SetFromTracks( character.Tracks( item ), _range, MovieTime.Zero, isAdditive: false );
		EditMode.SelectionChanged();
	}

	/// <summary>A project's object track with all it lies in, by the same ids.</summary>
	private static CompiledReferenceTrack<GameObject> Reference( IProjectTrack track ) =>
		track.Parent is IProjectTrack parent ? Reference( parent ).GameObject( track.Name, track.Id ) : MovieClip.RootGameObject( track.Name, track.Id );
}
