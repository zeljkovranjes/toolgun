using System.Reflection;

namespace Toolgun.Hook.Compile;

/// <summary>
/// Sandbox.ContentBuild as the compile-cache uses it: the compiler, a job, its result and their
/// parts, found by name and checked for shape. Three shapes are known: sbox-public's of
/// November 2026; the one s&amp;box 26.12 ships, where a compile may declare child sources (assets
/// that exist only as bytes the compile reports: CompileResult.Sources) and a job may compile one
/// of them (CompileJob.Input: those bytes in a file beside the job's staging folder, and their
/// fingerprint); and sbox-public's of December 2026, whose result also names the files a special
/// dependency stands for (CompileResult.Covered: a material's shader, read through its fingerprint).
/// Every type the cache keys on or makes must have exactly the properties it knows, so that a new
/// part of a job or a result leaves s&amp;box as shipped instead of being left out of the cache.
/// </summary>
/// <remarks>
/// Only reflection over metadata is used, so the same check runs on assemblies loaded into a
/// MetadataLoadContext; <c>core</c> is the assembly .NET's own types come from there
/// (typeof(object).Assembly inside s&amp;box).
/// </remarks>
internal sealed class AssetTypes
{
	internal MethodInfo Compile, Published, Fingerprints, BuildAsync, Build, HashFile;
	internal PropertyInfo InProcess, Force;
	internal PropertyInfo JobRoot, JobMounts, JobSource, JobStaging, JobArgs, JobMode, RootMod, RootPath;
	internal PropertyInfo Success, ResultLog, Outputs, Inputs, Specials, Arguments, Prerequisites;
	internal PropertyInfo InputPath, InputExists, InputChecksum, InputGame;
	internal PropertyInfo SpecialCompiler, SpecialData, SpecialName, SpecialFingerprint;
	internal PropertyInfo ReadSource, ReadCompiled, ReadOrderOnly;
	internal ConstructorInfo NewResult, NewInput, NewSpecial, NewRead;
	internal Type ListOfInput, ListOfSpecial, ListOfRead;

	// Child sources; all null in the shape without them.
	internal PropertyInfo JobInput, JobInputFile, JobInputFingerprint;
	internal PropertyInfo Sources, SourcePath, SourceFingerprint, SourceBytes;
	internal ConstructorInfo NewSource;
	internal Type ListOfSource;

	// Files special dependencies stand for; null in the shapes without them.
	internal PropertyInfo Covered;

	/// <summary>
	/// The content build's types, or null with what is gone or has another shape.
	/// </summary>
	internal static AssetTypes Find( Assembly content, Assembly core, out string wrong )
	{
		string missing = null;
		Type Get( string name )
		{
			var type = content.GetType( "Sandbox.ContentBuild." + name );
			if ( type is null )
				missing ??= "Sandbox.ContentBuild." + name;
			return type;
		}

		var compiler = Get( "ResourceCompiler" );
		var builder = Get( "ContentBuilder" );
		var request = Get( "BuildRequest" );
		var report = Get( "BuildReport" );
		var contract = Get( "IAssetCompiler" );
		var job = Get( "CompileJob" );
		var root = Get( "ContentRoot" );
		var result = Get( "CompileResult" );
		var input = Get( "InputFact" );
		var special = Get( "SpecialDependency" );
		var read = Get( "PrerequisiteRead" );
		var hashing = Get( "Hashing" );
		var mode = Get( "JobMode" );
		if ( missing is not null )
		{
			wrong = missing;
			return null;
		}

		// Either part of child sources makes this the shape that has them, all of it.
		var jobInput = job.GetProperty( "Input" );
		var sources = result.GetProperty( "Sources" );
		var covered = result.GetProperty( "Covered" );
		var children = jobInput is not null || sources is not null || covered is not null;
		var childInput = children ? Get( "JobInput" ) : null;
		var child = children ? Get( "ChildSource" ) : null;
		if ( missing is not null )
		{
			wrong = missing;
			return null;
		}

		// .NET's types as the content build's assembly sees them.
		Type T( Type type )
		{
			if ( core == typeof( object ).Assembly )
				return type;
			if ( type.IsArray )
				return T( type.GetElementType() ).MakeArrayType();
			if ( type.IsConstructedGenericType )
				return T( type.GetGenericTypeDefinition() ).MakeGenericType( Array.ConvertAll( type.GetGenericArguments(), T ) );
			return core.GetType( type.FullName, true );
		}

		var text = T( typeof( string ) );
		var flag = T( typeof( bool ) );
		var number = T( typeof( uint ) );
		var token = T( typeof( CancellationToken ) );
		var strings = T( typeof( IReadOnlyList<string> ) );
		Type ListOf( Type item ) => T( typeof( IReadOnlyList<> ) ).MakeGenericType( item );
		Type NewListOf( Type item ) => T( typeof( List<> ) ).MakeGenericType( item );

		Type[] made = [flag, text, strings, ListOf( input ), ListOf( special ), strings, ListOf( read )];
		var found = new AssetTypes
		{
			Compile = compiler.GetMethod( "Compile", Patches.Instance, [job, token] ),
			Published = compiler.GetMethod( "Published", Patches.Instance, [strings] ),
			Fingerprints = compiler.GetMethod( "Fingerprints", Patches.Instance, [ListOf( special )] ),
			BuildAsync = builder.GetMethod( "BuildAsync", Patches.Statics, [request, contract, token] ),
			Build = builder.GetMethod( "Build", Patches.Statics, [request, contract, token] ),
			HashFile = hashing.GetMethod( "File", Patches.Statics, [text] ),
			InProcess = compiler.GetProperty( "InProcess" ),
			Force = request.GetProperty( "Force" ),
			JobRoot = job.GetProperty( "Root" ),
			JobMounts = job.GetProperty( "Mounts" ),
			JobSource = job.GetProperty( "Source" ),
			JobStaging = job.GetProperty( "Staging" ),
			JobArgs = job.GetProperty( "CompilerArgs" ),
			JobMode = job.GetProperty( "Mode" ),
			RootMod = root.GetProperty( "Mod" ),
			RootPath = root.GetProperty( "Path" ),
			Success = result.GetProperty( "Success" ),
			ResultLog = result.GetProperty( "Log" ),
			Outputs = result.GetProperty( "Outputs" ),
			Inputs = result.GetProperty( "Inputs" ),
			Specials = result.GetProperty( "Special" ),
			Arguments = result.GetProperty( "Arguments" ),
			Prerequisites = result.GetProperty( "Prerequisites" ),
			InputPath = input.GetProperty( "Path" ),
			InputExists = input.GetProperty( "Exists" ),
			InputChecksum = input.GetProperty( "Checksum" ),
			InputGame = input.GetProperty( "Game" ),
			SpecialCompiler = special.GetProperty( "Compiler" ),
			SpecialData = special.GetProperty( "Data" ),
			SpecialName = special.GetProperty( "Name" ),
			SpecialFingerprint = special.GetProperty( "Fingerprint" ),
			ReadSource = read.GetProperty( "Source" ),
			ReadCompiled = read.GetProperty( "Compiled" ),
			ReadOrderOnly = read.GetProperty( "OrderOnly" ),
			NewResult = result.GetConstructor( [.. made, .. children ? [ListOf( child )] : Type.EmptyTypes, .. covered is not null ? [strings] : Type.EmptyTypes] ),
			NewInput = input.GetConstructor( [text, flag, number, flag] ),
			NewSpecial = special.GetConstructor( [text, number, text, number] ),
			NewRead = read.GetConstructor( [text, text, flag] ),
			ListOfInput = NewListOf( input ),
			ListOfSpecial = NewListOf( special ),
			ListOfRead = NewListOf( read ),
		};

		void Need( bool ok, string what )
		{
			if ( !ok )
				missing ??= "Sandbox.ContentBuild." + what;
		}
		static bool Is( PropertyInfo property, Type type ) => property?.PropertyType == type;
		static bool Exactly( Type type, params string[] names ) =>
			type.GetProperties( BindingFlags.Instance | BindingFlags.Public ).Select( static x => x.Name ).Order( StringComparer.Ordinal ).SequenceEqual( names.Order( StringComparer.Ordinal ) );

		Need( found.Compile?.ReturnType == result && found.InProcess is not null, "ResourceCompiler.Compile(CompileJob, CancellationToken) or InProcess" );
		Need( found.Published?.ReturnType == T( typeof( void ) ), "ResourceCompiler.Published(IReadOnlyList<string>)" );
		Need( found.Fingerprints?.ReturnType == T( typeof( IReadOnlyList<uint?> ) ), "ResourceCompiler.Fingerprints(IReadOnlyList<SpecialDependency>)" );
		Need( found.BuildAsync?.ReturnType == T( typeof( Task<> ) ).MakeGenericType( report ) && found.Build?.ReturnType == report, "ContentBuilder.Build and BuildAsync(BuildRequest, IAssetCompiler, CancellationToken)" );
		Need( Is( found.Force, flag ), "BuildRequest.Force" );
		Need( mode.IsEnum && mode.GetEnumNames().AsSpan().SequenceEqual( ["Compile", "Describe", "Adopt"] ), "JobMode" );
		Need( Is( found.JobRoot, root ) && Is( found.JobMounts, T( typeof( IReadOnlyList<(string Mod, string Path)> ) ) )
			&& Is( found.JobSource, text ) && Is( found.JobStaging, text ) && Is( found.JobArgs, strings ) && Is( found.JobMode, mode )
			&& (children
				? Exactly( job, "Root", "Mounts", "Source", "Staging", "CompilerArgs", "Mode", "Input" )
				: Exactly( job, "Root", "Mounts", "Source", "Staging", "CompilerArgs", "Mode" )), "CompileJob" );
		Need( Is( found.RootMod, text ) && Is( found.RootPath, text ), "ContentRoot.Mod and Path" );
		Need( Is( found.Success, flag ) && Is( found.ResultLog, text ) && Is( found.Outputs, strings )
			&& Is( found.Inputs, ListOf( input ) ) && Is( found.Specials, ListOf( special ) ) && Is( found.Arguments, strings ) && Is( found.Prerequisites, ListOf( read ) )
			&& found.NewResult is not null
			&& Exactly( result, ["Success", "Log", "Outputs", "Inputs", "Special", "Arguments", "Prerequisites", .. children ? ["Sources"] : Array.Empty<string>(), .. covered is not null ? ["Covered"] : Array.Empty<string>()] ), "CompileResult" );
		Need( Is( found.InputPath, text ) && Is( found.InputExists, flag ) && Is( found.InputChecksum, number ) && Is( found.InputGame, flag )
			&& found.NewInput is not null && Exactly( input, "Path", "Exists", "Checksum", "Game" ), "InputFact" );
		Need( Is( found.SpecialCompiler, text ) && Is( found.SpecialData, number ) && Is( found.SpecialName, text ) && Is( found.SpecialFingerprint, number )
			&& found.NewSpecial is not null && Exactly( special, "Compiler", "Data", "Name", "Fingerprint" ), "SpecialDependency" );
		Need( Is( found.ReadSource, text ) && Is( found.ReadCompiled, text ) && Is( found.ReadOrderOnly, flag )
			&& found.NewRead is not null && Exactly( read, "Source", "Compiled", "OrderOnly" ), "PrerequisiteRead" );
		Need( found.HashFile?.ReturnType == text, "Hashing.File(string)" );

		if ( children )
		{
			found.JobInput = jobInput;
			found.JobInputFile = childInput.GetProperty( "File" );
			found.JobInputFingerprint = childInput.GetProperty( "Fingerprint" );
			found.Sources = sources;
			found.SourcePath = child.GetProperty( "Source" );
			found.SourceFingerprint = child.GetProperty( "Fingerprint" );
			found.SourceBytes = child.GetProperty( "Bytes" );
			found.NewSource = child.GetConstructor( [text, number, T( typeof( byte[] ) )] );
			found.ListOfSource = NewListOf( child );

			Need( Is( jobInput, childInput ) && Is( found.JobInputFile, text ) && Is( found.JobInputFingerprint, number )
				&& Exactly( childInput, "File", "Fingerprint" ), "CompileJob.Input (JobInput)" );
			Need( Is( sources, ListOf( child ) ) && Is( found.SourcePath, text ) && Is( found.SourceFingerprint, number ) && Is( found.SourceBytes, T( typeof( byte[] ) ) )
				&& found.NewSource is not null && Exactly( child, "Source", "Fingerprint", "Bytes" ), "CompileResult.Sources (ChildSource)" );

			if ( covered is not null )
			{
				found.Covered = covered;
				Need( Is( covered, strings ), "CompileResult.Covered" );
			}
		}

		wrong = missing;
		return missing is null ? found : null;
	}
}
