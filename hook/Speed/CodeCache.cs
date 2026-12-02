using System.Collections;
using System.Diagnostics;
using System.Reflection;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;
using System.Security.Cryptography;
using System.Text;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// s&amp;box compiles the open project, its editor code and its libraries with Roslyn on every
/// launch; only the projects it ships are kept between launches. This patch keeps the others
/// too, as Unity keeps Library/ScriptAssemblies and Unreal its derived data: an assembly is
/// stored under a key made of everything its compile reads, and a launch that finds the same
/// key loads the stored assembly instead of compiling.
///
/// The key (SHA-256) covers: the compiler's name and settings, its references, its generated
/// global code, the content of every source file it would read (found the way the compiler
/// finds them), the size and time of every assembly in bin/managed (engine, Roslyn, the code
/// generator), and the module version id of every project or package assembly it references.
/// Any difference is a miss, and a miss compiles as s&amp;box always does.
///
/// It works in CompileGroup.BuildAsync, where s&amp;box's own cache for built-in projects leaves
/// off. Before a build, each compiler that has never produced anything and is waiting to
/// build is looked up, dependencies first; a hit is handed over exactly as s&amp;box hands over
/// its own cached assemblies (Compiler.UpdateFromAssembly, the dll and the code archive into
/// the project's /.bin, off the recompile list). After a successful build the new assemblies
/// are stored on a worker thread, unless a source file changed while they were compiling.
///
/// After a cached start the first code change compiles that project from scratch, as the
/// skipped compile would have; nothing else differs.
/// </summary>
internal static class CodeCache
{
	const string Patch = "codecache";
	const string Format = "toolgun-codecache-2";
	const int KeepPerAssembly = 4;

	// Kept so the detour lives as long as the program.
	static Detour buildHook;
	static bool failed;

	// Sandbox.Compiling
	static Type groupType, compilerType, outputType;
	static FieldInfo groupRecompile, compilerArchive, compilerCounter;
	static PropertyInfo groupFastHotload, groupProvider, compilerOutput, compilerName, compilerAssemblyName, compilerGenerated,
		compilerSources, compilerAbsolute, compilerReferences, outputSuccessful, outputData, outputArchive,
		outputVersion, outputReference;
	static MethodInfo groupClear, groupFind, compilerUpdate, compilerConfig, archiveSerialize;

	// Sandbox.Engine and Sandbox.Filesystem, found on first use
	static bool engineFound;
	static FieldInfo projectAll;
	static PropertyInfo projectCompiler, projectEditorCompiler, projectAssemblies, loaderProperty;
	static MethodInfo fsFindFile, fsFullPath, fsCreateDirectory, fsWriteAllBytes, loaderQueue;

	static string root;
	static string engineStamp;

	sealed record Pending( object Compiler, string Own, string Name );

	internal static void Install( Assembly compiling )
	{
		groupType = compiling.GetType( "Sandbox.CompileGroup" );
		compilerType = compiling.GetType( "Sandbox.Compiler" );
		outputType = compiling.GetType( "Sandbox.CompilerOutput" );
		var archiveType = compiling.GetType( "Sandbox.CodeArchive" );
		var build = groupType?.GetMethod( "BuildAsync", Speedup.Instance, Type.EmptyTypes );
		if ( build is null || build.ReturnType != typeof( Task<bool> ) || compilerType is null || outputType is null || archiveType is null )
		{
			Speedup.Skipped( Patch, "CompileGroup.BuildAsync(), Compiler, CompilerOutput or CodeArchive" );
			return;
		}

		groupRecompile = groupType.GetField( "_recompileList", Speedup.Instance );
		groupFastHotload = groupType.GetProperty( "AllowFastHotload", Speedup.Instance );
		groupProvider = groupType.GetProperty( "ReferenceProvider", Speedup.Instance );
		groupClear = groupType.GetMethod( "ClearForRecompile", Speedup.Instance, [compilerType] );
		groupFind = groupType.GetMethod( "FindCompilerByAssemblyName", Speedup.Instance, [typeof( string )] );

		compilerArchive = compilerType.GetField( "_currentArchive", Speedup.Instance );
		compilerCounter = compilerType.GetField( "compileCounter", Speedup.Statics );
		compilerOutput = compilerType.GetProperty( "Output", Speedup.Instance );
		compilerName = compilerType.GetProperty( "Name", Speedup.Instance );
		compilerAssemblyName = compilerType.GetProperty( "AssemblyName", Speedup.Instance );
		compilerGenerated = compilerType.GetProperty( "GeneratedCode", Speedup.Instance );
		compilerSources = compilerType.GetProperty( "SourceLocations", Speedup.Instance );
		compilerAbsolute = compilerType.GetProperty( "UseAbsoluteSourcePaths", Speedup.Instance );
		compilerReferences = compilerType.GetProperty( "_references", Speedup.Instance );
		compilerUpdate = compilerType.GetMethod( "UpdateFromAssembly", Speedup.Instance, [typeof( byte[] )] );
		compilerConfig = compilerType.GetMethod( "GetConfiguration", Speedup.Instance, Type.EmptyTypes );

		outputSuccessful = outputType.GetProperty( "Successful", Speedup.Instance );
		outputData = outputType.GetProperty( "AssemblyData", Speedup.Instance );
		outputArchive = outputType.GetProperty( "Archive", Speedup.Instance );
		outputVersion = outputType.GetProperty( "Version", Speedup.Instance );
		outputReference = outputType.GetProperty( "MetadataReference", Speedup.Instance );
		archiveSerialize = archiveType.GetMethod( "Serialize", Speedup.Instance, Type.EmptyTypes );

		object[] needed =
		[
			groupRecompile, groupFastHotload, groupProvider, groupClear, groupFind, compilerArchive, compilerCounter,
			compilerOutput, compilerName, compilerAssemblyName, compilerGenerated, compilerSources, compilerAbsolute,
			compilerReferences, compilerUpdate, compilerConfig, outputSuccessful, outputData, outputArchive, outputVersion,
			outputReference, archiveSerialize,
		];
		if ( Array.IndexOf( needed, null ) >= 0
			|| compilerCounter.FieldType != typeof( int ) || outputData.PropertyType != typeof( byte[] )
			|| outputVersion.PropertyType != typeof( Version ) || !outputVersion.CanWrite
			|| archiveSerialize.ReturnType != typeof( byte[] ) || compilerGenerated.PropertyType != typeof( StringBuilder ) )
		{
			Speedup.Skipped( Patch, $"a member of CompileGroup, Compiler or CompilerOutput (#{Array.IndexOf( needed, null )})" );
			return;
		}

		root = Environment.GetEnvironmentVariable( "TOOLGUN_SPEED_CACHE" );
		if ( string.IsNullOrWhiteSpace( root ) )
			root = Path.Combine( Environment.GetFolderPath( Environment.SpecialFolder.LocalApplicationData ), "toolgun", "codecache" );

		buildHook = Detours.On( build, Build );
		Log.Write( $"speed: {Patch} installed, assemblies kept in {root}" );
	}

	static Task<bool> Build( Func<object, Task<bool>> orig, object group )
	{
		List<Pending> pending = null;
		if ( !failed )
		{
			try
			{
				pending = Restore( group );
			}
			catch ( Exception e )
			{
				// Whatever was restored stays restored; the rest compiles.
				failed = true;
				Speedup.Failed( Patch, e );
			}
		}

		var building = orig( group );
		return pending is { Count: > 0 } && !failed ? StoreAfter( building, group, pending ) : building;
	}

	// ---------------------------------------------------------------- restore

	static List<Pending> Restore( object group )
	{
		var waiting = Snapshot( (IEnumerable)groupRecompile.GetValue( group ) );
		if ( waiting.Count == 0 || !FindEngine() )
			return null;

		List<Pending> pending = null;
		var restored = new List<object>();
		var visited = new HashSet<object>( ReferenceEqualityComparer.Instance );
		var clock = Stopwatch.StartNew();
		try
		{
			foreach ( var compiler in waiting )
				Visit( group, compiler, waiting, visited, restored, ref pending );
		}
		finally
		{
			// Whatever happens after an assembly was handed over, the editor has to load it.
			if ( restored.Count > 0 )
				QueueForLoading( restored );
		}

		Timing.Mark( $"codecache: {restored.Count} of {visited.Count} waiting compilers loaded from the cache in {clock.ElapsedMilliseconds} ms" );
		return pending;
	}

	/// <summary>
	/// What EditorUtility.Projects.WaitForCompiles does with a build's outputs: tell the
	/// package loader these assemblies are new, so a package that is already loaded loads them
	/// on its next tick. A package not loaded yet finds them in /.bin when it loads.
	/// </summary>
	static void QueueForLoading( List<object> compilers )
	{
		var outputs = (IList)Activator.CreateInstance( typeof( List<> ).MakeGenericType( outputType ) );
		foreach ( var compiler in compilers )
		{
			if ( compilerOutput.GetValue( compiler ) is { } output )
				outputs.Add( output );
		}

		if ( loaderProperty.GetValue( null ) is { } loader )
			loaderQueue.Invoke( loader, [outputs] );
	}

	// Dependencies first, so a compiler's key can name the assemblies it references.
	static void Visit( object group, object compiler, List<object> waiting, HashSet<object> visited, List<object> restored, ref List<Pending> pending )
	{
		if ( !visited.Add( compiler ) )
			return;

		var references = References( compiler );
		foreach ( var reference in references )
		{
			if ( groupFind.Invoke( group, [reference] ) is { } other && !ReferenceEquals( other, compiler ) && waiting.Contains( other ) )
				Visit( group, other, waiting, visited, restored, ref pending );
		}

		// Only a compiler that has produced nothing yet and compiles files from disk.
		if ( compilerOutput.GetValue( compiler ) is not null || compilerArchive.GetValue( compiler ) is not null )
			return;
		if ( FindProject( compiler ) is not { } project )
			return;

		var name = (string)compilerAssemblyName.GetValue( compiler );
		var own = OwnKey( group, compiler, references );
		if ( own is null )
			return;

		var key = FullKey( group, compiler, own, references );
		if ( key is not null && Load( name, key ) is { } entry )
		{
			Apply( group, compiler, project, name, entry );
			restored.Add( compiler );
			return;
		}

		Log.Write( $"speed: {Patch}: {name} is not in the cache{(key is null ? " (an assembly it references is not there yet)" : "")}, compiling" );
		(pending ??= new()).Add( new Pending( compiler, own, name ) );
	}

	static void Apply( object group, object compiler, object project, string name, (byte[] Dll, byte[] Archive) entry )
	{
		var (version, mvid, types) = Describe( entry.Dll );

		// As Project.LoadCachedAssembly does for the projects s&box ships, and the code archive beside it.
		compilerUpdate.Invoke( compiler, [entry.Dll] );
		var files = projectAssemblies.GetValue( project );
		fsCreateDirectory.Invoke( files, ["/.bin"] );
		fsWriteAllBytes.Invoke( files, [$"/.bin/{name}.dll", entry.Dll] );
		if ( entry.Archive is not null )
			fsWriteAllBytes.Invoke( files, [$"/.bin/{name}.cll", entry.Archive] );
		groupClear.Invoke( group, [compiler] );

		// The output carries the assembly's own version, and no later compile of this run may reuse it.
		if ( version is not null && compilerOutput.GetValue( compiler ) is { } output )
		{
			outputVersion.SetValue( output, version );
			if ( (int)compilerCounter.GetValue( null ) < version.Build )
				compilerCounter.SetValue( null, version.Build );
		}

		Log.Write( $"speed: {Patch}: {name} loaded from the cache, not compiled (version {version}, mvid {mvid}, {types} types, {entry.Dll.Length >> 10} KB)" );
	}

	// ---------------------------------------------------------------- store

	static async Task<bool> StoreAfter( Task<bool> building, object group, List<Pending> pending )
	{
		var success = await building;
		try
		{
			var built = new List<(Pending Pending, byte[] Dll, object Archive, string Key)>();
			foreach ( var item in pending )
			{
				// Only what this build produced: an output with an assembly and its code archive.
				var output = compilerOutput.GetValue( item.Compiler );
				if ( output is null || !(bool)outputSuccessful.GetValue( output ) )
					continue;
				if ( outputData.GetValue( output ) is not byte[] dll || outputArchive.GetValue( output ) is not { } archive )
					continue;
				if ( FullKey( group, item.Compiler, item.Own, References( item.Compiler ) ) is { } key )
					built.Add( (item, dll, archive, key) );
			}

			if ( built.Count > 0 )
			{
				var fastHotload = (bool)groupFastHotload.GetValue( group );
				_ = Task.Run( () => Store( built, fastHotload ) );
			}
		}
		catch ( Exception e )
		{
			failed = true;
			Speedup.Failed( Patch, e );
		}
		return success;
	}

	// On a worker thread: nothing here touches what the editor is using.
	static void Store( List<(Pending Pending, byte[] Dll, object Archive, string Key)> built, bool fastHotload )
	{
		foreach ( var (item, dll, archive, key) in built )
		{
			try
			{
				// A file saved while the compile ran may or may not be in the assembly: keep neither.
				if ( OwnKey( fastHotload, item.Compiler, References( item.Compiler ) ) != item.Own )
				{
					Log.Write( $"speed: {Patch}: {item.Name} not kept, its sources changed while it compiled" );
					continue;
				}

				var folder = Path.Combine( root, Safe( item.Name ) );
				Directory.CreateDirectory( folder );
				var cll = (byte[])archiveSerialize.Invoke( archive, null );
				WriteWhole( Path.Combine( folder, key + ".dll" ), dll );
				WriteWhole( Path.Combine( folder, key + ".cll" ), cll );

				// Written last: an entry without it, or with other hashes, is not used.
				var (version, mvid, types) = Describe( dll );
				WriteWhole( Path.Combine( folder, key + ".ok" ), Encoding.UTF8.GetBytes( $"{Hex( SHA256.HashData( dll ) )}\n{Hex( SHA256.HashData( cll ) )}\n{version}\n{mvid}\n{types}\n" ) );
				Log.Write( $"speed: {Patch}: {item.Name} compiled and kept for next time (version {version}, mvid {mvid}, {types} types, {dll.Length >> 10} KB)" );
				Prune( folder );
			}
			catch ( Exception e )
			{
				Log.Write( $"speed: {Patch}: {item.Name} could not be kept: {e.Message}" );
			}
		}
	}

	static (byte[] Dll, byte[] Archive)? Load( string name, string key )
	{
		try
		{
			var folder = Path.Combine( root, Safe( name ) );
			var ok = Path.Combine( folder, key + ".ok" );
			if ( !File.Exists( ok ) )
				return null;

			var lines = File.ReadAllLines( ok );
			var dll = File.ReadAllBytes( Path.Combine( folder, key + ".dll" ) );
			var cll = File.ReadAllBytes( Path.Combine( folder, key + ".cll" ) );
			if ( lines.Length < 2 || lines[0] != Hex( SHA256.HashData( dll ) ) || lines[1] != Hex( SHA256.HashData( cll ) ) )
			{
				Log.Write( $"speed: {Patch}: the kept {name} is damaged, compiling" );
				return null;
			}

			// The newest entries are the ones kept.
			File.SetLastWriteTimeUtc( ok, DateTime.UtcNow );
			return (dll, cll);
		}
		catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException )
		{
			return null;
		}
	}

	static void WriteWhole( string path, byte[] bytes )
	{
		var temporary = path + ".tmp";
		File.WriteAllBytes( temporary, bytes );
		File.Move( temporary, path, true );
	}

	static void Prune( string folder )
	{
		var entries = new DirectoryInfo( folder ).GetFiles( "*.ok" );
		Array.Sort( entries, ( a, b ) => b.LastWriteTimeUtc.CompareTo( a.LastWriteTimeUtc ) );
		for ( var i = KeepPerAssembly; i < entries.Length; i++ )
		{
			var stem = Path.Combine( folder, Path.GetFileNameWithoutExtension( entries[i].Name ) );
			File.Delete( stem + ".ok" );
			File.Delete( stem + ".dll" );
			File.Delete( stem + ".cll" );
		}
	}

	// ---------------------------------------------------------------- keys

	static string OwnKey( object group, object compiler, List<string> references )
		=> OwnKey( (bool)groupFastHotload.GetValue( group ), compiler, references );

	/// <summary>
	/// Everything this compiler reads that is not another project's assembly. Null when it
	/// reads something this cannot see, and so must always compile.
	/// </summary>
	static string OwnKey( bool fastHotload, object compiler, List<string> references )
	{
		var text = new StringBuilder( 1 << 16 );
		text.Append( Format ).Append( '\n' );
		text.Append( compilerName.GetValue( compiler ) ).Append( '\n' );
		text.Append( compilerAssemblyName.GetValue( compiler ) ).Append( '\n' );
		text.Append( "absolute paths " ).Append( compilerAbsolute.GetValue( compiler ) ).Append( '\n' );
		text.Append( "fast hotload " ).Append( fastHotload ).Append( '\n' );
		text.Append( EngineStamp() ).Append( '\n' );

		var config = compilerConfig.Invoke( compiler, null );
		DescribeSettings( config, text );
		foreach ( var reference in references )
			text.Append( "reference " ).Append( reference ).Append( '\n' );
		text.Append( "generated\n" ).Append( compilerGenerated.GetValue( compiler ) ).Append( '\n' );

		var ignored = new HashSet<string>( StringComparer.OrdinalIgnoreCase ) { "obj" };
		if ( config.GetType().GetProperty( "IgnoreFolders" )?.GetValue( config ) is IEnumerable<string> folders )
			ignored.UnionWith( folders );

		foreach ( var location in (IEnumerable)compilerSources.GetValue( compiler ) )
		{
			// Only folders on disk: anything else (a code archive, memory) is not ours to judge.
			if ( location.GetType().Name != "LocalFileSystem" )
				return null;

			text.Append( "sources " ).Append( fsFullPath.Invoke( location, ["/"] ) ).Append( '\n' );
			var files = new List<string>();
			foreach ( var file in (IEnumerable<string>)fsFindFile.Invoke( location, ["/", "*.*", true] ) )
			{
				if ( IsSource( file ) && !InIgnoredFolder( file, ignored ) )
					files.Add( file );
			}
			files.Sort( StringComparer.Ordinal );

			var hashes = new string[files.Count];
			Parallel.For( 0, files.Count, i =>
			{
				var path = (string)fsFullPath.Invoke( location, [files[i]] );
				hashes[i] = Hex( SHA256.HashData( File.ReadAllBytes( path ) ) );
			} );
			for ( var i = 0; i < files.Count; i++ )
				text.Append( files[i] ).Append( '|' ).Append( hashes[i] ).Append( '\n' );
		}

		return Hex( SHA256.HashData( Encoding.UTF8.GetBytes( text.ToString() ) ) );
	}

	/// <summary>
	/// The own key plus the module version id of each project assembly referenced. Null while
	/// one of those has no assembly yet, or comes from somewhere this cannot see.
	/// </summary>
	static string FullKey( object group, object compiler, string own, List<string> references )
	{
		var text = new StringBuilder( own );
		foreach ( var reference in references )
		{
			var other = groupFind.Invoke( group, [reference] );
			if ( other is null )
			{
				// An engine assembly: covered by the stamp of bin/managed.
				if ( !reference.StartsWith( "package.", StringComparison.OrdinalIgnoreCase ) )
					continue;

				// A package that is not one of the open projects (an addon's parent package, a
				// downloaded library): the very assembly the compiler would be given, or no key.
				var provided = groupProvider.GetValue( group ) is { } provider ? Lookup( provider, reference ) : null;
				if ( provided is null )
					return null;
				text.Append( '\n' ).Append( reference ).Append( '=' ).Append( Mvid( provided ) );
				continue;
			}
			if ( ReferenceEquals( other, compiler ) )
				continue;

			// One that is about to compile again will have another assembly by the time this one compiles.
			var output = compilerOutput.GetValue( other );
			if ( output is null || !(bool)outputSuccessful.GetValue( output ) || outputReference.GetValue( output ) is not { } metadata || IsWaiting( group, other ) )
				return null;
			text.Append( '\n' ).Append( reference ).Append( '=' ).Append( Mvid( metadata ) );
		}
		return Hex( SHA256.HashData( Encoding.UTF8.GetBytes( text.ToString() ) ) );
	}

	static bool IsWaiting( object group, object compiler )
	{
		foreach ( var waiting in (IEnumerable)groupRecompile.GetValue( group ) )
		{
			if ( ReferenceEquals( waiting, compiler ) )
				return true;
		}
		return false;
	}

	static List<string> References( object compiler )
	{
		var references = new List<string>( (IEnumerable<string>)compilerReferences.GetValue( compiler ) );
		references.Sort( StringComparer.OrdinalIgnoreCase );
		return references;
	}

	static bool IsSource( string file )
		=> file.EndsWith( ".cs", StringComparison.OrdinalIgnoreCase ) || file.EndsWith( ".razor", StringComparison.OrdinalIgnoreCase );

	// The compiler's own rule: no folder of the path may be an ignored one.
	static bool InIgnoredFolder( string file, HashSet<string> ignored )
	{
		var folder = Path.GetDirectoryName( file );
		if ( string.IsNullOrEmpty( folder ) )
			return false;
		foreach ( var part in folder.Split( ['/', '\\'], StringSplitOptions.RemoveEmptyEntries ) )
		{
			if ( ignored.Contains( part ) )
				return true;
		}
		return false;
	}

	// Every setting of the compiler, public or not, in a fixed order.
	static void DescribeSettings( object config, StringBuilder text )
	{
		var properties = config.GetType().GetProperties( BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic );
		Array.Sort( properties, ( a, b ) => string.CompareOrdinal( a.Name, b.Name ) );
		foreach ( var property in properties )
		{
			if ( !property.CanRead || property.GetIndexParameters().Length > 0 )
				continue;

			text.Append( property.Name ).Append( '=' );
			var value = property.GetValue( config );
			if ( value is IEnumerable items and not string )
			{
				var parts = new List<string>();
				foreach ( var item in items )
					parts.Add( item?.ToString() ?? "" );
				parts.Sort( StringComparer.Ordinal );
				text.AppendJoin( ';', parts );
			}
			else
			{
				text.Append( value );
			}
			text.Append( '\n' );
		}
	}

	// The engine's managed assemblies, as s&box stamps them for its own cache: name, size, time.
	static string EngineStamp()
	{
		if ( engineStamp is not null )
			return engineStamp;

		var folder = Path.GetDirectoryName( compilerType.Assembly.Location );
		var text = new StringBuilder( 1 << 14 );
		var files = new DirectoryInfo( folder ).GetFiles( "*.dll" );
		Array.Sort( files, ( a, b ) => string.CompareOrdinal( a.Name, b.Name ) );
		foreach ( var file in files )
			text.Append( file.Name ).Append( '|' ).Append( file.Length ).Append( '|' ).Append( file.LastWriteTimeUtc.Ticks ).Append( '\n' );
		return engineStamp = Hex( SHA256.HashData( Encoding.UTF8.GetBytes( text.ToString() ) ) );
	}

	// ---------------------------------------------------------------- reflection

	static MethodInfo getMetadata, getModules, getMvid, providerLookup;

	// ICompileReferenceProvider.Lookup, as CompileGroup.FindReferenceAsync calls it.
	static object Lookup( object provider, string reference )
	{
		providerLookup ??= groupProvider.PropertyType.GetMethod( "Lookup", [typeof( string )] );
		return providerLookup?.Invoke( provider, [reference] );
	}

	// Roslyn's own reading of a reference: AssemblyMetadata.GetModules()[0].GetModuleVersionId().
	static Guid Mvid( object reference )
	{
		getMetadata ??= reference.GetType().GetMethod( "GetMetadata", Type.EmptyTypes );
		var metadata = getMetadata.Invoke( reference, null );
		getModules ??= metadata.GetType().GetMethod( "GetModules", Type.EmptyTypes );
		foreach ( var module in (IEnumerable)getModules.Invoke( metadata, null ) )
		{
			getMvid ??= module.GetType().GetMethod( "GetModuleVersionId", Type.EmptyTypes );
			return (Guid)getMvid.Invoke( module, null );
		}
		throw new InvalidOperationException( "a reference without a module" );
	}

	static (Version Version, Guid Mvid, int Types) Describe( byte[] dll )
	{
		using var pe = new PEReader( new MemoryStream( dll, false ) );
		var reader = pe.GetMetadataReader();
		return (reader.GetAssemblyDefinition().Version, reader.GetGuid( reader.GetModuleDefinition().Mvid ), reader.TypeDefinitions.Count);
	}

	static bool FindEngine()
	{
		if ( engineFound )
			return true;

		Type project = null, files = null, loader = null, instance = null;
		foreach ( var assembly in AppDomain.CurrentDomain.GetAssemblies() )
		{
			switch ( assembly.GetName().Name )
			{
				case "Sandbox.Engine":
					project = assembly.GetType( "Sandbox.Project" );
					loader = assembly.GetType( "Sandbox.PackageLoader" );
					break;
				case "Sandbox.Filesystem": files = assembly.GetType( "Sandbox.BaseFileSystem" ); break;
				case "Sandbox.GameInstance": instance = assembly.GetType( "Sandbox.GameInstanceDll" ); break;
			}
		}

		// Where EditorUtility.Projects.WaitForCompiles sends a build's outputs.
		loaderProperty = instance?.GetProperty( "PackageLoader", Speedup.Statics );
		loaderQueue = loader?.GetMethod( "QueueCompiledAssemblies", Speedup.Instance, [typeof( IReadOnlyList<> ).MakeGenericType( outputType )] );

		projectAll = project?.GetField( "All", Speedup.Statics );
		projectCompiler = project?.GetProperty( "Compiler", Speedup.Instance );
		projectEditorCompiler = project?.GetProperty( "EditorCompiler", Speedup.Instance );
		projectAssemblies = project?.GetProperty( "AssemblyFileSystem", Speedup.Instance );
		fsFindFile = files?.GetMethod( "FindFile", Speedup.Instance, [typeof( string ), typeof( string ), typeof( bool )] );
		fsFullPath = files?.GetMethod( "GetFullPath", Speedup.Instance, [typeof( string )] );
		fsCreateDirectory = files?.GetMethod( "CreateDirectory", Speedup.Instance, [typeof( string )] );
		fsWriteAllBytes = files?.GetMethod( "WriteAllBytes", Speedup.Instance, [typeof( string ), typeof( byte[] )] );

		if ( projectAll is null || projectCompiler is null || projectEditorCompiler is null || projectAssemblies is null
			|| fsFindFile is null || fsFullPath is null || fsCreateDirectory is null || fsWriteAllBytes is null
			|| loaderProperty is null || loaderQueue is null || loaderProperty.PropertyType != loader
			|| !typeof( IEnumerable<string> ).IsAssignableFrom( fsFindFile.ReturnType ) )
		{
			failed = true;
			Speedup.Skipped( Patch, "Project.All/Compiler/EditorCompiler/AssemblyFileSystem, BaseFileSystem or PackageLoader.QueueCompiledAssemblies" );
			return false;
		}
		return engineFound = true;
	}

	static object FindProject( object compiler )
	{
		if ( projectAll.GetValue( null ) is not IEnumerable projects )
			return null;
		foreach ( var project in projects )
		{
			if ( ReferenceEquals( projectCompiler.GetValue( project ), compiler ) || ReferenceEquals( projectEditorCompiler.GetValue( project ), compiler ) )
				return project;
		}
		return null;
	}

	static List<object> Snapshot( IEnumerable items )
	{
		var list = new List<object>();
		lock ( items )
		{
			foreach ( var item in items )
				list.Add( item );
		}
		return list;
	}

	static string Hex( byte[] bytes ) => Convert.ToHexString( bytes );

	static string Safe( string name )
	{
		foreach ( var c in Path.GetInvalidFileNameChars() )
			name = name.Replace( c, '_' );
		return name;
	}
}
