using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Editor;
using Editor.Mcp;
using Sandbox;

namespace Toolgun.Live;

/// <summary>
/// Prefab tools the editor's MCP server lacks: making a prefab from game objects, and
/// applying, reverting and unlinking instances, as the hierarchy's Prefab menu does them.
/// Instantiating a prefab is s&box's create_game_object (its prefab argument).
/// </summary>
[McpToolset( "prefab", "Prefabs - save game objects as a prefab file, list a scene's prefab instances, and apply, revert or unlink an instance. create_game_object places a prefab." )]
public static class PrefabTools
{
	[McpTool( "prefab_create" )]
	[Description( "Save game objects as a new prefab file and link them to it, as the hierarchy's Create New Prefab does. Several objects go under a new root first. The user can undo this. Returns the prefab instance's id and the file." )]
	public static PrefabCreated PrefabCreate(
		[Description( "Game object ids, comma separated, from scene_tree or find_game_objects." )] string ids,
		[Description( "The .prefab file to write, relative to the project's Assets or absolute, e.g. prefabs/crate.prefab." )] string path )
	{
		var objects = Objects( ids );
		var file = PrefabPath( path );
		if ( File.Exists( file ) )
			throw new ToolgunError( $"{file} exists already - give another path" );
		Directory.CreateDirectory( Path.GetDirectoryName( file ) );

		var session = SessionOf( objects[0] );
		using var scope = SceneEditorSession.Scope();
		var root = session.ConvertToPrefab( objects, file )
			?? throw new ToolgunError( $"The prefab could not be written to {file}" );
		return new PrefabCreated { Id = root.Id, Name = root.Name, Prefab = root.PrefabInstanceSource, File = file };
	}

	[McpTool.ReadOnly( "prefab_instances" )]
	[Description( "List the prefab instances in an open scene: each instance's id, name, prefab file and whether it differs from its prefab." )]
	public static PrefabInstanceList PrefabInstances(
		[Description( "Only instances of prefabs whose path contains this, case insensitive. Empty lists all." )] string prefab = "",
		[Description( "Scene name or resource path from list_scenes. Empty for the active scene." )] string scene = "" )
	{
		var target = FindScene( scene );
		var instances = target.GetAllObjects( false )
			.Where( x => x.IsPrefabInstanceRoot )
			.Where( x => string.IsNullOrWhiteSpace( prefab ) || (x.PrefabInstanceSource ?? "").Contains( prefab.Trim(), StringComparison.OrdinalIgnoreCase ) )
			.Select( x => new PrefabInstance
			{
				Id = x.Id,
				Name = x.Name,
				Prefab = x.PrefabInstanceSource,
				Parent = x.Parent is { } parent && parent != target ? parent.Id : null,
				Modified = EditorUtility.Prefabs.IsInstanceModified( x )
			} )
			.ToArray();
		return new PrefabInstanceList { Scene = target.Name, Instances = instances };
	}

	[McpTool( "prefab_apply" )]
	[Description( "Write an instance's changes into its prefab file, as the hierarchy's Apply to Prefab does. This changes the prefab asset, so it can't be undone in the scene; the scene is marked unsaved." )]
	public static object PrefabApply(
		[Description( "The instance's game object id." )] string id )
	{
		var go = Instance( id );
		var session = SessionOf( go );
		using var scope = SceneEditorSession.Scope();
		session.HasUnsavedChanges = true;
		if ( EditorUtility.Prefabs.IsOuterMostPrefabRoot( go ) )
			EditorUtility.Prefabs.WriteInstanceToPrefab( go );
		else
			EditorUtility.Prefabs.ApplyGameObjectInstanceChangesToPrefab( go );
		return $"Applied {go.Name}'s changes to {go.PrefabInstanceSource}.";
	}

	[McpTool( "prefab_revert" )]
	[Description( "Throw away an instance's changes so it matches its prefab again, as the hierarchy's Revert Changes does. The user can undo this." )]
	public static object PrefabRevert(
		[Description( "The instance's game object id." )] string id )
	{
		var go = Instance( id );
		SessionOf( go ).RevertPrefabInstanceChanges( [go] );
		return $"Reverted {go.Name} to {go.PrefabInstanceSource}.";
	}

	[McpTool( "prefab_unlink" )]
	[Description( "Unlink an instance from its prefab, keeping its objects as plain game objects, as the hierarchy's Unlink From Prefab does. The user can undo this." )]
	public static object PrefabUnlink(
		[Description( "The instance's game object id." )] string id )
	{
		var go = Instance( id );
		var source = go.PrefabInstanceSource;
		using ( SessionOf( go ).UndoScope( "Unlink From Prefab" ).WithGameObjectChanges( [go], GameObjectUndoFlags.All ).Push() )
			go.BreakFromPrefab();
		return $"Unlinked {go.Name} from {source}.";
	}

	static GameObject[] Objects( string ids )
	{
		var objects = (ids ?? "").Split( ',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries ).Select( Find ).ToArray();
		if ( objects.Length == 0 )
			throw new ToolgunError( "Give the ids of the game objects to save as a prefab" );
		return objects;
	}

	static GameObject Instance( string id )
	{
		var go = Find( id );
		if ( !go.IsPrefabInstance )
			throw new ToolgunError( $"{go.Name} ({go.Id}) is not a prefab instance - prefab_instances lists them" );
		return go;
	}

	static GameObject Find( string id )
	{
		if ( !Guid.TryParse( id, out var guid ) )
			throw new ToolgunError( $"'{id}' isn't a guid - scene_tree and find_game_objects show object ids" );
		foreach ( var session in SceneEditorSession.All.OrderBy( x => x != SceneEditorSession.Active ) )
		{
			if ( session.Scene?.Directory?.FindByGuid( guid ) is { } found )
				return found;
		}
		throw new ToolgunError( $"No game object {guid} in any open scene" );
	}

	static SceneEditorSession SessionOf( GameObject go ) => go?.Scene?.Editor as SceneEditorSession ?? SceneEditorSession.Active
		?? throw new ToolgunError( "No scene is open in the editor" );

	static Scene FindScene( string nameOrPath )
	{
		if ( string.IsNullOrWhiteSpace( nameOrPath ) )
			return SceneEditorSession.Active?.Scene ?? throw new ToolgunError( "No scene is open in the editor" );
		return SceneEditorSession.All.Select( x => x.Scene ).FirstOrDefault( x =>
				string.Equals( x?.Name, nameOrPath, StringComparison.OrdinalIgnoreCase )
				|| string.Equals( x?.Source?.ResourcePath, nameOrPath, StringComparison.OrdinalIgnoreCase ) )
			?? throw new ToolgunError( $"No open scene matches '{nameOrPath}' - list_scenes shows what's open" );
	}

	static string PrefabPath( string path )
	{
		if ( string.IsNullOrWhiteSpace( path ) )
			throw new ToolgunError( "Give the .prefab file to write" );
		return Cli.Output( path, ".prefab" );
	}

	/// <summary>What prefab_create made.</summary>
	public class PrefabCreated
	{
		/// <summary>The prefab instance's game object id in the scene.</summary>
		public Guid Id { get; set; }
		public string Name { get; set; }
		/// <summary>The prefab's resource path.</summary>
		public string Prefab { get; set; }
		/// <summary>The file written.</summary>
		public string File { get; set; }
	}

	/// <summary>A scene's prefab instances.</summary>
	public class PrefabInstanceList
	{
		public string Scene { get; set; }
		public PrefabInstance[] Instances { get; set; }
	}

	/// <summary>One prefab instance.</summary>
	public class PrefabInstance
	{
		public Guid Id { get; set; }
		public string Name { get; set; }
		/// <summary>The prefab's resource path.</summary>
		public string Prefab { get; set; }
		/// <summary>The parent's id when the instance is not at the scene root.</summary>
		public Guid? Parent { get; set; }
		/// <summary>Whether the instance differs from its prefab.</summary>
		public bool Modified { get; set; }
	}
}
