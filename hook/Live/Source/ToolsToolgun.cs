using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using Editor.Mcp;
using Sandbox;
using Toolgun.Hook;

namespace Toolgun.Live;

/// <summary>
/// toolgun's tools for agents: each runs the toolgun command line on the open project with
/// this editor's install, and answers with the command and what it printed.
/// </summary>
[McpToolset( "toolgun", "toolgun's tools on the open project - retarget animations, rig meshes, fit ragdolls and hitboxes, make LODs and collision, convert materials, import weapons, copy face shapes and check the project's assets. Each runs the toolgun command line with this editor's project and install and returns what it printed." )]
public static class ToolgunTools
{
	const string PathHelp = "Absolute, or relative to the project folder or its Assets.";
	const string ExtraHelp = "More flags exactly as on toolgun's command line (toolgun --help lists them), e.g. '--fps 30 --mirror'.";

	[McpTool( "toolgun_asset_check" )]
	[Description( "Check the project's assets for what breaks or wastes: missing references, wrong capitals, absolute paths, missing shaders, files that do not parse, stale or uncompiled files, oversized or uncompressed textures, normal maps in colour slots, models without LODs or collision, huge scenes, duplicates and unused files. Lists each finding with its fix. Runs toolgun check." )]
	public static Task<string> AssetCheck(
		[Description( "Kinds to look for, comma separated: missing, case, absolute, shader, broken, stale, not-compiled, compile-failed, oversized, uncompressed, no-mips, normal-as-color, no-lods, no-collision, huge-scene, duplicate, unused. Empty looks for all." )] string only = "",
		[Description( "Compile what is stale or not compiled first, in this editor, and report what the compiler refuses." )] bool compile = false,
		[Description( "Answer with toolgun's JSON report instead of text." )] bool json = false,
		[Description( ExtraHelp + " --fix KINDS applies fixes." )] string extra = "" )
	{
		var args = new List<string> { "check", Cli.Project, "--fail-on", "never" };
		if ( !string.IsNullOrWhiteSpace( only ) )
			args.AddRange( ["--only", only.Trim()] );
		if ( compile )
			args.Add( "--compile" );
		if ( json )
			args.Add( "--json" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool.ReadOnly( "toolgun_retarget_map" )]
	[Description( "Show how toolgun reads a rig before retargeting it: which bone plays each humanoid role, the preset and the body profile, and with a target whether the motion fits it. Runs toolgun retarget map." )]
	public static Task<string> RetargetMap(
		[Description( "The rig or clip: FBX, glTF/GLB, VRM, BVH, a VMDL, DMX, Source MDL, MMD or RenderWare. " + PathHelp )] string file,
		[Description( "The model the motion goes onto: a VMDL, or an install asset path such as models/citizen_human/human.vmdl." )] string target = "",
		[Description( "A retargeting preset to read the rig with (toolgun retarget presets lists them)." )] string preset = "" )
	{
		var args = new List<string> { "retarget", "map", Required( file, "file" ) };
		if ( !string.IsNullOrWhiteSpace( target ) )
			args.AddRange( ["--target", Cli.Resolve( target )] );
		if ( !string.IsNullOrWhiteSpace( preset ) )
			args.AddRange( ["--preset", preset.Trim()] );
		return Cli.Run( args, writes: false );
	}

	[McpTool( "toolgun_retarget" )]
	[Description( "Retarget animations from FBX, glTF/GLB, BVH, VMDL or other rigs onto an s&box armature (humans and animals) and write them as a new model or add them to one. Each clip gets footsteps, loop and motion extraction as stock clips have them. Runs toolgun retarget convert." )]
	public static Task<string> Retarget(
		[Description( "The file with the clips: FBX, glTF/GLB, VRM, BVH, VMDL, DMX, MDL, MMD; or a folder. " + PathHelp )] string source,
		[Description( "The armature: a VMDL, or an install asset path such as models/citizen_human/human.vmdl." )] string target,
		[Description( "A new .vmdl to write, relative to the project's Assets or absolute. Give this or append." )] string output = "",
		[Description( "An existing .vmdl to add the clips to. Give this or output." )] string append = "",
		[Description( "Clips to take, comma separated. Empty takes all." )] string clips = "",
		[Description( "A retargeting preset for the source (toolgun retarget presets lists them)." )] string preset = "",
		[Description( "Take the hips' travel out of each clip, keeping the stride's sway." )] bool inPlace = false,
		[Description( "Retarget and report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp )] string extra = "" )
	{
		var from = Required( source, "source" );
		if ( !string.IsNullOrWhiteSpace( clips ) )
			from += ":" + clips.Trim();
		var args = new List<string> { "retarget", "convert", from, "--target", Cli.Resolve( Required( target, "target" ) ) };
		if ( !string.IsNullOrWhiteSpace( output ) )
			args.AddRange( ["--to", Cli.Output( output, ".vmdl" )] );
		else if ( !string.IsNullOrWhiteSpace( append ) )
			args.AddRange( ["--append", Cli.Resolve( append )] );
		else
			throw new ToolgunError( "Give output (a new .vmdl to write) or append (a .vmdl to add the clips to)" );
		if ( !string.IsNullOrWhiteSpace( preset ) )
			args.AddRange( ["--preset", preset.Trim()] );
		if ( inPlace )
			args.Add( "--in-place" );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool( "toolgun_rig" )]
	[Description( "Rig an unrigged humanoid mesh (FBX, OBJ, glTF or GLB): fit a skeleton, skin it and write a rigged, skinned s&box character, with a ragdoll and hitboxes. Runs toolgun rig." )]
	public static Task<string> Rig(
		[Description( "The mesh. " + PathHelp )] string file,
		[Description( "The .vmdl to write, relative to the project's Assets or absolute (an .fbx, .gltf, .glb or .obj path writes that format instead)." )] string output,
		[Description( "The skeleton and proportions: citizen, human-male or human-female." )] string profile = "human-male",
		[Description( "Also fit a ragdoll and hitboxes." )] bool ragdoll = true,
		[Description( ExtraHelp + " e.g. '--fingers 5,5 --pose a1'." )] string extra = "" )
	{
		if ( string.IsNullOrWhiteSpace( output ) )
			throw new ToolgunError( "Give output" );
		var to = Cli.Output( output, Path.HasExtension( output.Trim() ) ? Path.GetExtension( output.Trim() ) : ".vmdl" );
		var args = new List<string> { "rig", Required( file, "file" ), "--profile", profile.Trim(), "--to", to, ragdoll ? "--ragdoll" : "--no-ragdoll" };
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool( "toolgun_ragdoll" )]
	[Description( "Fit physics bodies, joints with limits and hitboxes to a rigged model so it can ragdoll and take damage. Writes into the model's own VMDL (backed up first), or into a new VMDL. Runs toolgun ragdoll." )]
	public static Task<string> Ragdoll(
		[Description( "The rigged model: a VMDL, FBX, glTF/GLB or DMX. " + PathHelp )] string model,
		[Description( "A new .vmdl that pulls the model in, relative to the project's Assets or absolute. Empty writes into the model's VMDL. A mesh file needs it." )] string output = "",
		[Description( "auto, humanoid (bodies by role) or chain (a body per bone with enough skin)." )] string mode = "auto",
		[Description( "Take a humanoid's bodies and limits from the install's human or citizen. Empty for toolgun's own." )] string reference = "",
		[Description( "Fit and report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp + " e.g. '--capsules --mass 80'." )] string extra = "" )
	{
		var args = new List<string> { "ragdoll", Required( model, "model" ), "--mode", mode.Trim() };
		if ( !string.IsNullOrWhiteSpace( output ) )
			args.AddRange( ["--to", Cli.Output( output, ".vmdl" )] );
		if ( !string.IsNullOrWhiteSpace( reference ) )
			args.AddRange( ["--reference", reference.Trim()] );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool( "toolgun_lod" )]
	[Description( "Make levels of detail and collision for a model: each level keeps a share of the triangles with UVs, normals and skin weights intact, and collision is convex hulls, one hull, a box, a sphere or a capsule. Writes into the model's VMDL (backed up first) or a new one. Runs toolgun lod." )]
	public static Task<string> Lod(
		[Description( "The model: a VMDL, FBX, glTF/GLB, OBJ or DMX. " + PathHelp )] string model,
		[Description( "A new .vmdl that pulls the model in, relative to the project's Assets or absolute. Empty writes into the model's VMDL. A mesh file needs it." )] string output = "",
		[Description( "The share of triangles each level keeps, comma separated, e.g. 0.5,0.25,0.12 (the default)." )] string levels = "",
		[Description( "hulls, hull, box, sphere, capsule or none. Empty lets toolgun choose (none for a skinned model)." )] string collision = "",
		[Description( "Make and report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp + " e.g. '--hulls 8 --surface metal'." )] string extra = "" )
	{
		var args = new List<string> { "lod", Required( model, "model" ) };
		if ( !string.IsNullOrWhiteSpace( output ) )
			args.AddRange( ["--to", Cli.Output( output, ".vmdl" )] );
		if ( !string.IsNullOrWhiteSpace( levels ) )
			args.AddRange( ["--levels", levels.Trim()] );
		if ( !string.IsNullOrWhiteSpace( collision ) )
			args.AddRange( ["--collision", collision.Trim()] );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool.ReadOnly( "toolgun_material_scan" )]
	[Description( "List the materials toolgun finds in folders, packs, models (glTF, GLB, FBX, OBJ), Unity .mat files, Unreal material exports or loose images, and what each is read as: its maps, shader and settings. Runs toolgun material scan." )]
	public static Task<string> MaterialScan(
		[Description( "What to read, comma separated: folders, models, .mat files or images. " + PathHelp )] string sources )
	{
		var args = new List<string> { "material", "scan" };
		args.AddRange( Many( sources, "sources" ) );
		return Cli.Run( args, engine: false, writes: false );
	}

	[McpTool( "toolgun_material_convert" )]
	[Description( "Convert materials from other engines and formats into s&box materials (.vmat, or .tmat for terrain, .decal for decals) with their textures: packed maps split, smoothness turned into roughness, normal maps turned so green points up. Runs toolgun material convert." )]
	public static Task<string> MaterialConvert(
		[Description( "What to convert, comma separated: folders, models, .mat files or images. " + PathHelp )] string sources,
		[Description( "The folder to write into, relative to the project's Assets or absolute, e.g. materials/rocks." )] string output,
		[Description( "auto, complex, simple, glass, unlit, terrain or decal." )] string target = "auto",
		[Description( "The longest texture side: original, 4k, 2k, 1k or 512." )] string size = "original",
		[Description( "Also write a .vmdl per model found, its materials pointed at the new ones." )] bool models = false,
		[Description( "Convert and report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp + " e.g. '--normal directx --format tga'." )] string extra = "" )
	{
		var args = new List<string> { "material", "convert" };
		args.AddRange( Many( sources, "sources" ) );
		args.AddRange( ["--to", Cli.Output( Required( output, "output" ), "" ), "--target", target.Trim(), "--size", size.Trim()] );
		if ( models )
			args.Add( "--models" );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args, engine: false );
	}

	[McpTool( "toolgun_weapon" )]
	[Description( "Turn a weapon model (FBX, GLB or glTF) into an s&box weapon in the project: the model, its action graph, a first-person viewmodel and prefabs held by the Citizen or the Human. Runs toolgun weapon." )]
	public static Task<string> Weapon(
		[Description( "The weapon model. " + PathHelp )] string file,
		[Description( "Who holds it: citizen or human." )] string character = "citizen",
		[Description( "pistol, revolver, rifle, smg, shotgun, sniper, launcher, melee, item, unarmed or custom. Empty guesses from the model." )] string type = "",
		[Description( "The weapon's name. Empty takes the file's." )] string name = "",
		[Description( "Import and report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp + " e.g. '--scale-auto --grip-auto'." )] string extra = "" )
	{
		var args = new List<string> { "weapon", Required( file, "file" ), "--project", Cli.Project, "--character", character.Trim() };
		if ( !string.IsNullOrWhiteSpace( type ) )
			args.AddRange( ["--type", type.Trim()] );
		if ( !string.IsNullOrWhiteSpace( name ) )
			args.AddRange( ["--name", name.Trim()] );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool.ReadOnly( "toolgun_face_shapes_list" )]
	[Description( "List the facial shapes (blend shapes, morphs, visemes) a head has. Runs toolgun face shapes." )]
	public static Task<string> FaceShapesList(
		[Description( "The head or character: FBX, glTF/GLB, VRM, DMX or an s&box model; citizen for the install's Citizen. " + PathHelp )] string file )
	{
		return Cli.Run( ["face", "shapes", Required( file, "file" )], writes: false );
	}

	[McpTool( "toolgun_face_shapes" )]
	[Description( "Copy facial expressions, visemes and blend shapes from a head that has them onto one that has not, by deformation transfer, and write the target as a new model with lip-sync visemes. Runs toolgun face transfer." )]
	public static Task<string> FaceShapes(
		[Description( "The head with the shapes: FBX, glTF/GLB, VRM, DMX, an s&box model, or citizen for the install's Citizen. " + PathHelp )] string source,
		[Description( "The head or character without them: FBX, glTF/GLB, VRM or DMX. " + PathHelp )] string target,
		[Description( "The .vmdl to write, relative to the project's Assets or absolute." )] string output,
		[Description( "Shapes to copy, comma separated. Empty copies all." )] string only = "",
		[Description( "Transfer and report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp + " e.g. '--target-front -y'." )] string extra = "" )
	{
		var args = new List<string> { "face", "transfer", Source( source ), Required( target, "target" ), "--to", Cli.Output( Required( output, "output" ), ".vmdl" ) };
		if ( !string.IsNullOrWhiteSpace( only ) )
			args.AddRange( ["--only", only.Trim()] );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool( "toolgun_open_window" )]
	[Description( "Open toolgun's window on this project for the user, or bring it to the front if it is open, optionally with one tool's window open." )]
	public static string OpenWindow(
		[Description( "The tool to open: retargeter, rigger, arm_retargeter, weapon_importer, ragdoll, lod, material, face_shapes, asset_check, shader_quality, unity_importer, unreal_importer or godot_importer. Empty opens toolgun's main window." )] string tool = "" )
	{
		try
		{
			Api.OpenWindow( Cli.Project, string.IsNullOrWhiteSpace( tool ) ? null : tool.Trim() );
		}
		catch ( InvalidOperationException e )
		{
			throw new ToolgunError( e.Message );
		}
		return string.IsNullOrWhiteSpace( tool ) ? "toolgun's window is open on the project." : $"toolgun's window is open on the project, with the {tool.Trim()} window.";
	}

	// A path the tool must have, resolved.
	static string Required( string path, string name )
	{
		if ( string.IsNullOrWhiteSpace( path ) )
			throw new ToolgunError( $"Give {name}" );
		return Cli.Resolve( path );
	}

	// citizen means the install's Citizen; anything else is a path.
	static string Source( string source ) => source?.Trim().Equals( "citizen", StringComparison.OrdinalIgnoreCase ) == true ? "citizen" : Required( source, "source" );

	static IEnumerable<string> Many( string paths, string name )
	{
		var list = (paths ?? "").Split( ',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries ).Select( Cli.Resolve ).ToList();
		if ( list.Count == 0 )
			throw new ToolgunError( $"Give {name}" );
		return list;
	}
}
