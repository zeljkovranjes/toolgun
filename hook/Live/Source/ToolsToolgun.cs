using System;
using System.Collections.Generic;
using System.Globalization;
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
[McpToolset( "toolgun", "Toolgun on the open project: read toolgun_guide first for a whole new creature or character. Capture motion, retarget, port and check animations, rig meshes, fit ragdolls, hitboxes and sway, cut gibs, make LODs and collision, import assets, convert materials, copy face shapes and check the project's assets." )]
public static class ToolgunTools
{
	const string PathHelp = "Absolute, or relative to the project folder or its Assets.";
	const string ExtraHelp = "More flags exactly as on toolgun's command line (toolgun --help lists them), e.g. '--fps 30 --mirror'.";

	[McpTool( "toolgun_asset_check" )]
	[Description( "Check the project's assets for what breaks or wastes: missing references, wrong capitals, absolute paths, missing shaders, files that do not parse, stale or uncompiled files, oversized or uncompressed textures, normal maps in colour slots, models without LODs or collision, ragdoll bodies that stop in the air, huge scenes, duplicates and unused files. Lists each finding with its fix. Runs toolgun check." )]
	public static Task<string> AssetCheck(
		[Description( "Kinds to look for, comma separated: missing, case, absolute, shader, broken, stale, not-compiled, compile-failed, oversized, uncompressed, no-mips, normal-as-color, no-lods, no-collision, damping, huge-scene, duplicate, unused. Empty looks for all." )] string only = "",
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
		[Description( ExtraHelp )] string extra = "",
		[Description( "Anti-clipping solver: legacy (body proxies) or guard (mesh contacts). Empty uses Toolgun's default." )] string penetration = "",
		[Description( "Add footstep events at detected plants." )] bool footsteps = true,
		[Description( "Optional additive reference: first, rest, or CLIP:FRAME." )] string additive = "" )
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
		if ( !string.IsNullOrWhiteSpace( penetration ) )
			args.AddRange( ["--penetration", penetration.Trim()] );
		if ( !footsteps )
			args.Add( "--no-footsteps" );
		if ( !string.IsNullOrWhiteSpace( additive ) )
			args.AddRange( ["--additive", additive.Trim()] );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool( "toolgun_rig" )]
	[Description( "Rig the mesh of a person, an animal or any other creature (FBX, OBJ, glTF or GLB): fit a skeleton, skin it and write a rigged, skinned s&box character, with a ragdoll and hitboxes. Or keep the skeleton it has and skin it anew (profile existing). Runs toolgun rig." )]
	public static Task<string> Rig(
		[Description( "The mesh. " + PathHelp )] string file,
		[Description( "The .vmdl to write, relative to the project's Assets or absolute (an .fbx, .gltf, .glb or .obj path writes that format instead)." )] string output,
		[Description( "A person's skeleton: citizen, human-male or human-female. A creature's: auto (told from its shape), quadruped, winged-humanoid, bird, dragon, spider, insect, snake or generic. existing keeps the skeleton the file has, and its clips still play." )] string profile = "human-male",
		[Description( "Also fit a ragdoll and hitboxes." )] bool ragdoll = true,
		[Description( ExtraHelp + " e.g. '--fingers 5,5 --pose a1', or for a creature '--picture /a/folder/bones.png' to look at its bones." )] string extra = "",
		[Description( "Use meshoptimizer to reorder vertices and triangles on export, without decimation." )] bool meshopt = false,
		[Description( "Scale the exported mesh and skeleton uniformly to the chosen Citizen or Human height." )] bool matchProfileHeight = false,
		[Description( "Allow visible deformation errors after review. Invalid skin data still blocks export." )] bool allowDeformationErrors = false )
	{
		if ( string.IsNullOrWhiteSpace( output ) )
			throw new ToolgunError( "Give output" );
		var to = Cli.Output( output, Path.HasExtension( output.Trim() ) ? Path.GetExtension( output.Trim() ) : ".vmdl" );
		var args = new List<string> { "rig", Required( file, "file" ), "--profile", profile.Trim(), "--to", to, ragdoll ? "--ragdoll" : "--no-ragdoll" };
		if ( meshopt )
			args.Add( "--meshopt" );
		if ( matchProfileHeight )
			args.Add( "--match-height" );
		if ( allowDeformationErrors )
			args.Add( "--allow-deformation-errors" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool.ReadOnly( "toolgun_mocap_status" )]
	[Description( "Detect Toolgun's capture backend and whether optional Linux NVIDIA setup is available. No downloads." )]
	public static Task<string> MocapStatus() => Cli.Run( ["mocap", "status"], engine: false, writes: false );

	[McpTool( "toolgun_mocap_setup" )]
	[Description( "Download or verify a mocap component only after explicit user approval. Never required for an existing .hmotion." )]
	public static Task<string> MocapSetup(
		[Description( "models: 8.25 GB body and finger models (GVHMR, SMPL-X and WiLoR research terms); weights: optional Toolgun CDN tensors (34 MB or 1.3 GB); cuda: optional NVIDIA runtime (Linux 1.7 GB, Windows 2.03 GB with DirectML comparison); ffmpeg: video decoder (up to 30 MB)." )] string component,
		[Description( "Set only after the user explicitly approves this component's download and applicable terms." )] bool confirmed = false,
		[Description( "Optional local model directory. Not used for CUDA or FFmpeg." )] string models = "" )
	{
		if ( !confirmed )
			throw new ToolgunError( "Ask the user to approve this download first. Nothing was downloaded." );
		var operation = component switch
		{
			"models" => "install",
			"weights" or "cuda" or "ffmpeg" => component,
			_ => throw new ToolgunError( "Choose models, weights, cuda or ffmpeg" )
		};
		var args = new List<string> { "mocap", operation };
		if ( !string.IsNullOrWhiteSpace( models ) )
		{
			if ( operation is "cuda" or "ffmpeg" )
				throw new ToolgunError( "CUDA and FFmpeg are installed per user, not in the models folder" );
			args.AddRange( ["--models", Cli.Resolve( models )] );
		}
		return Cli.Run( args, engine: false, writes: false );
	}

	[McpTool( "toolgun_mocap" )]
	[Description( "Capture one person from video or clean an existing .hmotion. Writes a new animation FBX and editable .hmotion. Video uses installed models and automatically installs missing FFmpeg (up to 30 MB). Send the FBX to a character with toolgun_mocap_send." )]
	public static Task<string> Mocap(
		[Description( "Video or .hmotion file. " + PathHelp )] string file,
		[Description( "New FBX, relative to project Assets or absolute." )] string output,
		[Description( "Start time in seconds, video only." )] double start = 0,
		[Description( "End time in seconds, 0 for the remaining video." )] double end = 0,
		[Description( "Cleanup strength from 0 to 1." )] double smooth = 0.8,
		[Description( "auto, still, moving or raw. Use auto for .hmotion." )] string camera = "auto",
		[Description( "Optional local model directory." )] string models = "" )
	{
		var path = Path.GetFullPath( Required( file, "file" ), Cli.Project );
		var destination = Cli.Output( output, ".fbx" ) ?? throw new ToolgunError( "Give output" );
		var args = new List<string> { "mocap", path, "--to", destination, "--start", start.ToString( CultureInfo.InvariantCulture ),
			"--end", end.ToString( CultureInfo.InvariantCulture ), "--smooth", smooth.ToString( CultureInfo.InvariantCulture ), "--camera", camera };
		if ( !string.IsNullOrWhiteSpace( models ) )
			args.AddRange( ["--models", Cli.Resolve( models )] );
		return Cli.Run( args, engine: false );
	}

	[McpTool( "toolgun_mocap_send" )]
	[Description( "Retarget a captured animation FBX onto an existing project VMDL. Back up the model, append the clip, preserve travel and check playback data." )]
	public static Task<string> MocapSend(
		[Description( "Captured FBX. " + PathHelp )] string file,
		[Description( "Existing .vmdl in this project's Assets." )] string target,
		[Description( "Check the conversion without writing." )] bool dryRun = false )
	{
		var model = Path.GetFullPath( Required( target, "target" ), Cli.Project );
		var relative = Path.GetRelativePath( Path.Combine( Cli.Project, "Assets" ), model );
		if ( !model.EndsWith( ".vmdl", StringComparison.OrdinalIgnoreCase ) || !File.Exists( model ) ||
			Path.IsPathRooted( relative ) || relative.StartsWith( ".." + Path.DirectorySeparatorChar, StringComparison.Ordinal ) )
			throw new ToolgunError( "Choose an existing VMDL inside this project's Assets" );
		var args = new List<string> { "retarget", "convert", Required( file, "file" ), "--append", model, "--no-motion-extraction", "--names", "source" };
		if ( dryRun )
			args.Add( "--dry-run" );
		return Cli.Run( args, writes: !dryRun );
	}

	[McpTool.ReadOnly( "toolgun_retarget_clips" )]
	[Description( "List playable clips, frame counts and footstep events in a model or animation." )]
	public static Task<string> RetargetClips( [Description( PathHelp )] string file )
		=> Cli.Run( ["retarget", "clips", Required( file, "file" )], writes: false );

	[McpTool.ReadOnly( "toolgun_retarget_stock" )]
	[Description( "Search the editor install's stock animation catalog." )]
	public static Task<string> RetargetStock( [Description( "Optional clip name filter." )] string search = "" )
	{
		var args = new List<string> { "retarget", "stock" };
		if ( !string.IsNullOrWhiteSpace( search ) )
			args.AddRange( ["--search", search.Trim()] );
		return Cli.Run( args, writes: false );
	}

	[McpTool( "toolgun_smart_port" )]
	[Description( "Port an animation setup to a new named VMDL, leaving both source and target intact." )]
	public static Task<string> SmartPort(
		[Description( "Source model with the animation setup." )] string source,
		[Description( "Target character VMDL." )] string target,
		[Description( "Folder under the target project's Assets." )] string output,
		[Description( "Name of the new model." )] string name,
		[Description( "setup or add." )] string mode = "setup",
		[Description( "Optional comma-separated clips." )] string only = "" )
	{
		if ( string.IsNullOrWhiteSpace( output ) || string.IsNullOrWhiteSpace( name ) )
			throw new ToolgunError( "Give output and name" );
		var args = new List<string> { "retarget", "smart-port", "--source", Required( source, "source" ), "--target", Required( target, "target" ),
			"--to", output.Trim(), "--name", name.Trim(), "--mode", mode };
		if ( !string.IsNullOrWhiteSpace( only ) )
			args.AddRange( ["--only", only.Trim()] );
		return Cli.Run( args );
	}

	[McpTool( "toolgun_import" )]
	[Description( "Browse Unity, Unreal or Godot assets. Only writes selected assets when import is true." )]
	public static Task<string> ImportAssets(
		[Description( "unity, unreal or godot." )] string format,
		[Description( "Source file or folder. " + PathHelp )] string source,
		[Description( "Optional name search." )] string search = "",
		[Description( "Optional comma-separated asset IDs (package paths for Unreal)." )] string only = "",
		[Description( "Import into the open project rather than just listing the catalog." )] bool import = false )
	{
		if ( format is not ("unity" or "unreal" or "godot") )
			throw new ToolgunError( "Choose unity, unreal or godot" );
		var args = new List<string> { "import", format, Required( source, "source" ) };
		if ( !string.IsNullOrWhiteSpace( search ) )
			args.AddRange( ["--search", search.Trim()] );
		if ( !string.IsNullOrWhiteSpace( only ) )
			args.AddRange( ["--only", only.Trim()] );
		if ( import )
			args.AddRange( ["--to", Cli.Project] );
		return Cli.Run( args, engine: false, writes: import );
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

	[McpTool.ReadOnly( "toolgun_guide" )]
	[Description( "READ THIS FIRST when asked for a whole new creature, monster, animal, robot, enemy, boss, character or person, before running any other tool: the order of work, what each step has to reach, which toolgun tool does it, and the mistakes that cost the most. For one job on a model that exists (a ragdoll, a clip) use that job's tool directly. Runs toolgun guide." )]
	public static Task<string> Guide(
		[Description( "creature (any body that is not a person) or person (read creature first, then this)." )] string topic = "creature" )
	{
		return Cli.Run( ["guide", topic.Trim()], engine: false, writes: false );
	}

	[McpTool( "toolgun_character" )]
	[Description( "From a mesh and some clips to a finished character in one go: rigs the mesh, puts every clip on it with loops and footsteps, adds a ragdoll (and a face and sway if asked) and checks every clip. Answers with what each step said and the faults found. When a step fails, mend what it names and call it again with the same arguments: it goes on from there. Videos are captured with models whose licence allows noncommercial use only: tell the user before you pass any. Runs toolgun character." )]
	public static Task<string> Character(
		[Description( "The mesh. " + PathHelp )] string file,
		[Description( "The new .vmdl to write, relative to the project's Assets or absolute." )] string output,
		[Description( "human-male, human-female, citizen, a creature (auto, quadruped, winged-humanoid, bird, dragon, spider, insect, snake, generic) or existing to keep the skeleton it has. Empty takes human-male for a person and auto for anything else." )] string profile = "",
		[Description( "Clip files or folders of them, comma separated: FBX, BVH, GLB, glTF, VRM or DMX." )] string clips = "",
		[Description( "Videos of a person, comma separated. Noncommercial use only." )] string videos = "",
		[Description( "A head with facial shapes to copy, or citizen." )] string face = "",
		[Description( "Also make loose parts (tail, hair, skirt) sway." )] bool sway = false,
		[Description( "Print the steps and licences without making anything." )] bool dryRun = false,
		[Description( ExtraHelp )] string extra = "" )
	{
		var args = new List<string> { "character", Required( file, "file" ), "--to", Cli.Output( Given( output, "output" ), ".vmdl" ) };
		if ( !string.IsNullOrWhiteSpace( profile ) )
			args.AddRange( ["--profile", profile.Trim()] );
		if ( !string.IsNullOrWhiteSpace( clips ) )
			args.AddRange( ["--clips", string.Join( ",", Many( clips, "clips" ) )] );
		if ( !string.IsNullOrWhiteSpace( videos ) )
			args.AddRange( ["--videos", string.Join( ",", Many( videos, "videos" ) )] );
		if ( !string.IsNullOrWhiteSpace( face ) )
			args.AddRange( ["--face", Source( face )] );
		if ( sway )
			args.Add( "--sway" );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args, findings: true );
	}

	[McpTool( "toolgun_anim_check" )]
	[Description( "Look through a model's clips for what an eye would stop at: bones that tremble or jolt, feet that slide, float or twist while they stand, skin under the floor, limbs in each other, loops that do not meet, and clips that begin or end in no other clip's pose. Run it after every change to a clip. Faults have to be mended; look at each warning once. Writes nothing unless saveContract is set. Runs toolgun anim check." )]
	public static Task<string> AnimCheck(
		[Description( "The model with the clips: a VMDL, FBX, glTF/GLB or BVH. " + PathHelp )] string model,
		[Description( "More clip files or folders for the same skeleton, comma separated." )] string files = "",
		[Description( "Clips to check, comma separated. Empty checks all." )] string clips = "",
		[Description( "Write NAME.anim.json beside the model with the feet, hands and clips as found, to correct there: what stands, what holds, which clip joins which, and what is meant." )] bool saveContract = false,
		[Description( "Answer with the JSON report instead of text." )] bool json = false,
		[Description( ExtraHelp + " --prove shows that each kind of fault would be found." )] string extra = "" )
	{
		var args = new List<string> { "anim", "check", Required( model, "model" ) };
		if ( !string.IsNullOrWhiteSpace( files ) )
			args.AddRange( Many( files, "files" ) );
		if ( !string.IsNullOrWhiteSpace( clips ) )
			args.AddRange( ["--clips", clips.Trim()] );
		if ( saveContract )
			args.Add( "--save-contract" );
		if ( json )
			args.Add( "--json" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args, writes: false, findings: true );
	}

	[McpTool( "toolgun_anim_weight" )]
	[Description( "Look whether a body in its clips carries its own weight: whether its feet could hold it, and whether it falls as a body does. With fix it moves the body over its feet, feet and hands staying where they are, and writes the mended clips to a new file; the original stays. Run it after toolgun_anim_check. Jumps, seats and climbs warn because something else carries the body there. Runs toolgun anim weight." )]
	public static Task<string> AnimWeight(
		[Description( "The model with the clips: a VMDL, FBX or glTF/GLB with its skin. " + PathHelp )] string model,
		[Description( "Clips, comma separated. Empty takes all." )] string clips = "",
		[Description( "Mend the clips and write them to output." )] bool fix = false,
		[Description( "With fix: the new file, .fbx, .glb, .gltf, .bvh or .dmx, or a .vmdl to add the mended clips to. Empty writes beside the model." )] string output = "",
		[Description( "How much of the mending to use, 0 to 1." )] float strength = 1f,
		[Description( "What it carries: kilograms and the bone, e.g. 80@hand_R." )] string load = "",
		[Description( ExtraHelp + " --picture FOLDER draws the path of its weight." )] string extra = "" )
	{
		var args = new List<string> { "anim", "weight", Required( model, "model" ), fix ? "--fix" : "--check" };
		if ( !string.IsNullOrWhiteSpace( clips ) )
			args.AddRange( ["--clips", clips.Trim()] );
		if ( fix && !string.IsNullOrWhiteSpace( output ) )
			args.AddRange( ["--to", Cli.Output( output, Path.HasExtension( output.Trim() ) ? Path.GetExtension( output.Trim() ) : ".fbx" )] );
		if ( fix )
			args.AddRange( ["--strength", strength.ToString( CultureInfo.InvariantCulture )] );
		if ( !string.IsNullOrWhiteSpace( load ) )
			args.AddRange( ["--load", load.Trim()] );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args, writes: fix, findings: true );
	}

	[McpTool( "toolgun_anim_film" )]
	[Description( "Film a model's clips so that you and the user can look at them: each from the front and the side, at full and at quarter speed, as an mp4 (needs ffmpeg) and a sheet of stills with the times on it. Look at the sheets before you say that a clip is good. Runs toolgun anim film." )]
	public static Task<string> AnimFilm(
		[Description( "The model with the clips. " + PathHelp )] string model,
		[Description( "The folder to write into: absolute, or relative to the project folder. Keep it out of Assets." )] string folder,
		[Description( "Clips, comma separated. Empty films all." )] string clips = "",
		[Description( "What to make, comma separated: mp4, sheet, gif." )] string only = "mp4,sheet",
		[Description( "Draw what toolgun_anim_check finds where and when it is." )] bool marks = false,
		[Description( ExtraHelp )] string extra = "" )
	{
		var args = new List<string> { "anim", "film", Required( model, "model" ), "--to", Work( folder ) };
		if ( !string.IsNullOrWhiteSpace( clips ) )
			args.AddRange( ["--clips", clips.Trim()] );
		if ( !string.IsNullOrWhiteSpace( only ) )
			args.AddRange( ["--only", only.Trim()] );
		if ( marks )
			args.Add( "--marks" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args, writes: false );
	}

	[McpTool( "toolgun_anim_events" )]
	[Description( "Find the footsteps, landings and hits in a model's clips, and with write put sound events there in its VMDL (backed up first). Events of the user's own stay. Runs toolgun anim events." )]
	public static Task<string> AnimEvents(
		[Description( "The model with the clips. " + PathHelp )] string model,
		[Description( "Clips, comma separated. Empty takes all." )] string clips = "",
		[Description( "Sounds for them, comma separated: step=PATH.sound,land=PATH.sound,hit=PATH.sound." )] string sounds = "",
		[Description( "Write the events into the model." )] bool write = false,
		[Description( ExtraHelp )] string extra = "" )
	{
		var args = new List<string> { "anim", "events", Required( model, "model" ) };
		if ( !string.IsNullOrWhiteSpace( clips ) )
			args.AddRange( ["--clips", clips.Trim()] );
		if ( !string.IsNullOrWhiteSpace( sounds ) )
			args.AddRange( ["--sound", sounds.Trim()] );
		if ( write )
			args.Add( "--write" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args, writes: write );
	}

	[McpTool( "toolgun_walk" )]
	[Description( "Make a walk for any model with legs: two, four, six, eight, an odd number. As clip it adds a looping animation with footsteps to the VMDL (backed up first); as live it writes NAME.walk and adds the Walk component (ToolgunWalk) to the project, whose feet step by themselves as the object moves, on slopes, stairs and moving platforms; as both does both. If it walks backwards the rig faces the wrong way: rig it again with facing set. Runs toolgun walk." )]
	public static Task<string> Walk(
		[Description( "The rigged model, a VMDL. " + PathHelp )] string model,
		[Description( "clip, live or both." )] string kind = "clip",
		[Description( "Metres a second. 0 takes what suits its legs." )] float speed = 0f,
		[Description( "auto, walk, trot, run, pace, gallop, wave, ripple or tripod." )] string gait = "auto",
		[Description( "The clip's name." )] string name = "walk",
		[Description( "Report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp + " --step-height, --stride, --bob and --lean are times what it does by itself (1)." )] string extra = "" )
	{
		var args = new List<string> { "walk", Required( model, "model" ), "--as", kind.Trim(), "--gait", gait.Trim(), "--name", name.Trim() };
		if ( speed > 0 )
			args.AddRange( ["--speed", speed.ToString( CultureInfo.InvariantCulture )] );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args, writes: !dryRun );
	}

	[McpTool( "toolgun_retarget_fit" )]
	[Description( "Make a clip's hands or feet hold at another height: a vault over a higher rail, a ladder with other rungs, a climb onto another ledge. The body goes along smoothly and the result goes to a new file. Says which limb is too short when it cannot be reached. Runs toolgun retarget fit." )]
	public static Task<string> RetargetFit(
		[Description( "The model with the clips. " + PathHelp )] string model,
		[Description( "What holds on to what, and how high in metres, comma separated: hands=rail@1.2, hands=ledge@1.8, hands=rung@0.3 for the gap of a ladder. rail@1.0:1.2 says that it was drawn at 1.0." )] string contact,
		[Description( "Clips, comma separated. Empty takes all." )] string clips = "",
		[Description( "The new file, or a .vmdl to add the clips to. Empty writes beside the model." )] string output = "",
		[Description( "Report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp )] string extra = "" )
	{
		var args = new List<string> { "retarget", "fit", Required( model, "model" ), "--contact", contact.Trim() };
		if ( !string.IsNullOrWhiteSpace( clips ) )
			args.AddRange( ["--clips", clips.Trim()] );
		if ( !string.IsNullOrWhiteSpace( output ) )
			args.AddRange( ["--to", Cli.Output( output, Path.HasExtension( output.Trim() ) ? Path.GetExtension( output.Trim() ) : ".fbx" )] );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args, writes: !dryRun );
	}

	[McpTool( "toolgun_anim_duo" )]
	[Description( "Look at two characters in one scene: hands that should touch and do not, and bodies inside each other. With fix it brings the hands together and the bodies apart in new files. It mends held hands and bodies that overlap a little; a close hug only partly. Runs toolgun anim duo." )]
	public static Task<string> AnimDuo(
		[Description( "The first model. " + PathHelp )] string first,
		[Description( "The second model. Empty takes the first again." )] string second = "",
		[Description( "The two clips, comma separated." )] string clips = "",
		[Description( "Where the second stands from the first: X,Y,Z in metres and degrees. Empty: on one spot, as toolgun_command retarget duo writes them." )] string offset = "",
		[Description( "What touches, e.g. hand-right=hand-left. Needed when the sizes differ much." )] string contact = "",
		[Description( "Mend it and write new files." )] bool fix = false,
		[Description( ExtraHelp + " --to-a and --to-b name the new files." )] string extra = "" )
	{
		var args = new List<string> { "anim", "duo", Required( first, "first" ) };
		if ( !string.IsNullOrWhiteSpace( second ) )
			args.Add( Cli.Resolve( second ) );
		if ( !string.IsNullOrWhiteSpace( clips ) )
			args.AddRange( ["--clips", clips.Trim()] );
		if ( !string.IsNullOrWhiteSpace( offset ) )
			args.AddRange( ["--offset", offset.Trim()] );
		if ( !string.IsNullOrWhiteSpace( contact ) )
			args.AddRange( ["--contact", contact.Trim()] );
		args.Add( fix ? "--fix" : "--check" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args, writes: fix, findings: true );
	}

	[McpTool( "toolgun_hold" )]
	[Description( "Put an item into a character's hands in a clip: a gun, a cup, a phone. In this order: step item makes a .hold_item.json from the item's model (where hands grip it, where it is used); step start reads the clip into a working folder; step fit finds when which hand holds it, with the item set; step save writes the clip with fitted hands and names the bone to put the item on. Clean up the folder afterwards. Runs toolgun hold." )]
	public static Task<string> Hold(
		[Description( "item, start, fit or save." )] string step,
		[Description( "item: the item's model. start: the animation or the model with clips. " + PathHelp )] string file = "",
		[Description( "start, fit, save: the working folder, absolute or relative to the project folder. Keep it out of Assets." )] string folder = "",
		[Description( "fit, save: the .hold_item.json." )] string item = "",
		[Description( "item: the new .hold_item.json. save: the new .fbx, .glb or .gltf. Relative to Assets." )] string output = "",
		[Description( "start: the clip, when the file has several." )] string clip = "",
		[Description( "item: where it is used: none, shoulder, eyes, mouth, ear or chest. Empty decides from the item." )] string use = "",
		[Description( "item, save: replace a file that is there." )] bool overwrite = false,
		[Description( ExtraHelp )] string extra = "" )
	{
		step = step?.Trim().ToLowerInvariant();
		if ( step is not ("item" or "start" or "fit" or "save") )
			throw new ToolgunError( "Give step: item, start, fit or save" );
		var args = new List<string> { "hold", step };
		if ( step is "item" or "start" )
			args.Add( Required( file, "file" ) );
		else
			args.Add( Work( folder ) );
		if ( step == "start" )
			args.AddRange( ["--to", Work( folder )] );
		else if ( step != "fit" )
		{
			if ( string.IsNullOrWhiteSpace( output ) )
				throw new ToolgunError( "Give output" );
			var extension = step == "item" ? ".hold_item.json" : Path.GetExtension( output.Trim() ) is ".glb" or ".gltf" ? Path.GetExtension( output.Trim() ) : ".fbx";
			args.AddRange( ["--to", Cli.Output( output, extension )] );
		}
		if ( step is "fit" or "save" && !string.IsNullOrWhiteSpace( item ) )
			args.AddRange( ["--item", Cli.Resolve( item )] );
		if ( step == "start" && !string.IsNullOrWhiteSpace( clip ) )
			args.AddRange( ["--clip", clip.Trim()] );
		if ( step == "item" && !string.IsNullOrWhiteSpace( use ) )
			args.AddRange( ["--use", use.Trim()] );
		if ( overwrite )
			args.Add( "--overwrite" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args, engine: step is "item" or "start", writes: step is "item" or "save" );
	}

	// A working folder, absolute or in the project.
	static string Work( string folder ) => Cli.Inside( Given( folder, "folder" ), Cli.Project );

	[McpTool( "toolgun_body" )]
	[Description( "A full body for any creature or person in one go: a ragdoll with joints that suit its limbs, limbs that come off with closed wounds, and NAME.limbs.json that says which limb is which for the game to read. Its own model gets the ragdoll (backed up first). Runs toolgun body." )]
	public static Task<string> Body(
		[Description( "The rigged model: a VMDL, or a mesh file with output. " + PathHelp )] string model,
		[Description( "A new .vmdl that pulls the model in. Empty writes into the model's VMDL." )] string output = "",
		[Description( "Also cut it into parts that come off." )] bool gibs = true,
		[Description( "Also make loose parts sway." )] bool sway = false,
		[Description( "Its weight in kilograms. 0 guesses it from its size." )] float mass = 0f,
		[Description( "Report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp )] string extra = "" )
	{
		var args = new List<string> { "body", Required( model, "model" ), "--gibs", gibs ? "on" : "off", "--sway", sway ? "on" : "off" };
		if ( !string.IsNullOrWhiteSpace( output ) )
			args.AddRange( ["--to", Cli.Output( output, ".vmdl" )] );
		if ( mass > 0 )
			args.AddRange( ["--mass", mass.ToString( CultureInfo.InvariantCulture )] );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool.ReadOnly( "toolgun_collide_check" )]
	[Description( "List how far each model's collision is off what it draws: air a player would bump into, and surface with no collision. Runs toolgun collide check." )]
	public static Task<string> CollideCheck(
		[Description( "A model, a folder, or empty for the whole project. " + PathHelp )] string path = "",
		[Description( "The most it may be off, in centimetres. 0 takes it from each model's size." )] float within = 0f )
	{
		var args = new List<string> { "collide", "check", string.IsNullOrWhiteSpace( path ) ? Cli.Project : Cli.Resolve( path ) };
		if ( within > 0 )
			args.AddRange( ["--within", within.ToString( CultureInfo.InvariantCulture )] );
		return Cli.Run( args, writes: false, findings: true );
	}

	[McpTool( "toolgun_collide_fit" )]
	[Description( "Make a prop's collision follow what it draws: convex hulls that leave the space under a table, in a bucket or between two legs free. Collision that is within the limit already is left alone. Writes into the model's VMDL (backed up first) or a new one. Not for ragdolls. Runs toolgun collide fit." )]
	public static Task<string> CollideFit(
		[Description( "The model. " + PathHelp )] string model,
		[Description( "A new .vmdl. Empty writes into the model's VMDL." )] string output = "",
		[Description( "The most it may be off, in centimetres. 0 takes it from the model's size." )] float within = 0f,
		[Description( "The most hulls. 0 lets toolgun choose." )] int maxHulls = 0,
		[Description( "Make new hulls although the collision is within the limit." )] bool force = false,
		[Description( "Fit and report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp )] string extra = "" )
	{
		var args = new List<string> { "collide", "fit", Required( model, "model" ) };
		if ( !string.IsNullOrWhiteSpace( output ) )
			args.AddRange( ["--to", Cli.Output( output, ".vmdl" )] );
		if ( within > 0 )
			args.AddRange( ["--within", within.ToString( CultureInfo.InvariantCulture )] );
		if ( maxHulls > 0 )
			args.AddRange( ["--max-hulls", maxHulls.ToString( CultureInfo.InvariantCulture )] );
		if ( force )
			args.Add( "--force" );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool( "toolgun_gibs" )]
	[Description( "Cut a prop or a character into pieces that break apart in the game: a prop shatters, a character's limbs come off when shot. A character's own model is not changed; its pieces go into a gibs folder beside it and a Gibs component into the project's Code. Runs toolgun gibs." )]
	public static Task<string> Gibs(
		[Description( "The model: a VMDL, FBX, glTF/GLB, OBJ or DMX. " + PathHelp )] string model,
		[Description( "A new .vmdl for a mesh file, relative to the project's Assets or absolute. Empty for a VMDL." )] string output = "",
		[Description( "auto, prop or character." )] string kind = "auto",
		[Description( "How many pieces a prop breaks into. 0 lets toolgun choose." )] int pieces = 0,
		[Description( "Write only the pieces: no component, no prefab, nothing into the model." )] bool piecesOnly = false,
		[Description( "Cut and report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp + " e.g. '--inside flesh --limbs 2'." )] string extra = "" )
	{
		var args = new List<string> { "gibs", Required( model, "model" ) };
		if ( !string.IsNullOrWhiteSpace( output ) )
			args.AddRange( ["--to", Cli.Output( output, ".vmdl" )] );
		if ( !string.IsNullOrWhiteSpace( kind ) && !kind.Trim().Equals( "auto", StringComparison.OrdinalIgnoreCase ) )
			args.AddRange( ["--for", kind.Trim()] );
		if ( pieces > 0 )
			args.AddRange( ["--pieces", pieces.ToString( CultureInfo.InvariantCulture )] );
		if ( piecesOnly )
			args.Add( "--pieces-only" );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool( "toolgun_sway" )]
	[Description( "Make a rigged model's loose parts (tail, hair, skirt, flaps, wires) move on their own in s&box: finds their bones and gives them physics bodies and soft joints. Writes into the model's own VMDL (backed up first) or a new one. Runs toolgun sway." )]
	public static Task<string> Sway(
		[Description( "The rigged model: a VMDL, FBX, glTF/GLB or DMX. " + PathHelp )] string model,
		[Description( "A new .vmdl that pulls the model in. Empty writes into the model's VMDL. A mesh file needs it." )] string output = "",
		[Description( "Find the loose parts and report without writing anything." )] bool dryRun = false,
		[Description( ExtraHelp )] string extra = "" )
	{
		var args = new List<string> { "sway", Required( model, "model" ) };
		if ( !string.IsNullOrWhiteSpace( output ) )
			args.AddRange( ["--to", Cli.Output( output, ".vmdl" )] );
		if ( dryRun )
			args.Add( "--dry-run" );
		args.AddRange( Cli.Split( extra ) );
		return Cli.Run( args );
	}

	[McpTool( "toolgun_command" )]
	[Description( "Run any other of toolgun's commands for assets on the open project, exactly as on the command line, e.g. 'retarget duo ...', 'hold fit ...', 'retarget stock --search walk'. Run it with 'COMMAND --help' first: each command prints its own options. Use the tool of its own where there is one." )]
	public static Task<string> Command(
		[Description( "The command and its arguments without 'toolgun'. Paths absolute, or relative to the project folder and inside it; files that exist also relative to its Assets." )] string arguments )
	{
		var args = Cli.Split( arguments ).ToList();
		if ( args.Count == 0 )
			throw new ToolgunError( "Give a command" );
		// What publishes, installs, updates or starts programs is the user's to do.
		if ( !AssetCommands.Contains( args[0] ) )
			throw new ToolgunError( $"'{args[0]}' is not one of toolgun's commands for assets: {string.Join( ", ", AssetCommands )}" );
		// The files it reads by their path in Assets, as the other tools take them. What other
		// options are given stays as it is: a sound or a material is written into the model so.
		for ( var i = 1; i < args.Count; i++ )
			if ( args[i].Contains( '/' ) && !args[i].StartsWith( '-' ) && (!TakesValue( args, i - 1 ) || ReadOptions.Contains( args[i - 1] )) )
				args[i] = Cli.Resolve( args[i] );
		// Commands that take no install refuse the option.
		return Cli.Run( args, engine: false );
	}

	[McpTool( "toolgun_lod" )]
	[Description( "Make levels of detail and collision for a model: each level keeps a share of the triangles with UVs, normals and skin weights intact, and collision is hulls that follow the mesh, convex hulls, one hull, a box, a sphere or a capsule. Writes into the model's VMDL (backed up first) or a new one. Runs toolgun lod." )]
	public static Task<string> Lod(
		[Description( "The model: a VMDL, FBX, glTF/GLB, OBJ or DMX. " + PathHelp )] string model,
		[Description( "A new .vmdl that pulls the model in, relative to the project's Assets or absolute. Empty writes into the model's VMDL. A mesh file needs it." )] string output = "",
		[Description( "The share of triangles each level keeps, comma separated, e.g. 0.5,0.25,0.12 (the default)." )] string levels = "",
		[Description( "follow (hulls that leave hollows and gaps free), hulls, hull, box, sphere, capsule or none. Empty lets toolgun choose (none for a skinned model)." )] string collision = "",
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
		args.AddRange( ["--to", Cli.Output( Given( output, "output" ), "" ), "--target", target.Trim(), "--size", size.Trim()] );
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
		var args = new List<string> { "face", "transfer", Source( source ), Required( target, "target" ), "--to", Cli.Output( Given( output, "output" ), ".vmdl" ) };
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
		[Description( "The tool to open: import, convert, weapon_importer, rigger, face_shapes, physics, retargeter, anim_check, movie_maker, lod, gibs, project_check or publish. Or one part of a tool: unity_importer, unreal_importer, godot_importer, converter, material, ragdoll, sway, arm_retargeter, hold_item, send_movie, asset_check or shader_quality. Empty opens toolgun's main window." )] string tool = "" )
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

	static readonly string[] AssetCommands = ["anim", "arm", "body", "character", "check", "cloth", "collide", "convert", "face", "gibs", "guide", "hold", "import", "lod", "material", "ragdoll", "retarget", "rig", "shader", "sway", "walk", "weapon"];

	// The options that name a file to read.
	static readonly string[] ReadOptions = ["--append", "--contract", "--face", "--item", "--target"];

	// The options that stand alone: what follows one is an argument of its own. One that is
	// not here is taken to have a value, which then stays as it is.
	static readonly HashSet<string> Switches =
	[
		"--all", "--allow-deformation-errors", "--animation-only", "--bench", "--capsules", "--check", "--clear", "--compare", "--compile",
		"--compile-all", "--dedupe", "--drop-extra-bones", "--dry-run", "--duplicates", "--exact", "--extract", "--eye-auto", "--fbx", "--fit-collision",
		"--fix", "--force", "--glb", "--gmod-compat", "--grip-auto", "--hand-prior", "--in-place", "--joint-volume", "--json", "--keep-hitboxes",
		"--limbs-only", "--list", "--marks", "--match-height", "--materials", "--meshopt", "--mirror", "--models", "--new-skin", "--no-alpha",
		"--no-backup", "--no-cache", "--no-floor-contact", "--no-footsteps", "--no-graph", "--no-grip", "--no-hitboxes", "--no-ik", "--no-lods",
		"--no-motion-extraction", "--no-names", "--no-presets", "--no-ragdoll", "--no-source-tracks", "--no-travel", "--no-travel-scale", "--overwrite",
		"--proportion-trick-source", "--prove", "--quarantine-shared", "--ragdoll", "--reach", "--reencode", "--replace", "--replace-ragdoll", "--reverse",
		"--save", "--save-contract", "--scale-auto", "--split-clips", "--stats-auto", "--stock-download", "--strip-rig", "--summary", "--sway", "--target", "--timing",
		"--tris", "--tune", "--undo", "--vmdl", "--weapon-compatible", "--write", "--yes", "--z-up"
	];

	static bool TakesValue( List<string> args, int at )
	{
		var word = args[at];
		// A graph's path elsewhere.
		if ( word == "--graph" )
			return !(args[0] == "retarget" && args[1] == "convert");
		return word.StartsWith( "--" ) && !word.Contains( '=' ) && !Switches.Contains( word );
	}

	static string Given( string text, string name ) => string.IsNullOrWhiteSpace( text ) ? throw new ToolgunError( $"Give {name}" ) : text;

	// A path the tool must have, resolved.
	static string Required( string path, string name ) => Cli.Resolve( Given( path, name ) );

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
