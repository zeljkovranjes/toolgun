using System.Collections;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Reflection;
using System.Runtime.Loader;
using System.Text;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Compile;

/// <summary>
/// Two changes to shader compiling.
///
/// shader-cache keeps every compiled shader under a hash of what it was compiled from, and a
/// shader that has to compile and was compiled from the same before (a save without a change,
/// an undo, a branch switched back, a clone without compiled files) gets its .shader_c from
/// there. Two shapes are known:
/// - VFX (s&amp;box 26.12, sbox-public before December 2026): Sandbox.Engine.Shaders.ShaderCompile
///   compiles a .shader's programs combo by combo. The key is the .shader with its own includes
///   expanded (by the engine's preprocessor), the engine's shader sources, the path it is known
///   by, and the engine build; the engine's own up-to-date test (ShaderSource) runs first.
/// - Slang (sbox-public from December 2026): every compile of a project's shader, the editor's
///   and the project load's batch alike, goes through Borealis.Backend.OfflineShaders.
///   CompileGameShaderAsync into an SLGC .shader_c that names every file it read with its hash.
///   The key is the shader's file name and bytes and the engine build. A kept .shader_c is put
///   beside the source when the one there is missing or older than the source, and the engine
///   then decides as always: it takes it when it is current (what it read is unchanged), and
///   compiles over it otherwise, so a kept file is never used that the engine would not have
///   accepted from its own compile.
///
/// shader-combos lets a compile the editor forces (every save of a .shader does) still use the
/// engine's own cache of compiled combos, as an unforced compile does. Forcing was meant to
/// skip the "is the .shader_c up to date" test, but it also turns that cache off, so one
/// changed line compiles every combo of every program again. Only VFX compiles combo by combo:
/// with Slang a compile reads the engine's cache of compiled stages whether forced or not.
/// </summary>
internal static class ShaderCache
{
	internal const string Patch = "shader-cache";
	internal const string Combos = "shader-combos";
	const string Format = "toolgun compiled shader 1";
	const string SlangFormat = "toolgun slang shader 1";

	// Kept so the detours live as long as the program.
	static Detour compileHook, comboHook;

	static ShaderTypes shader;
	static Type sourceType, preprocessorType, preprocessorOptions;
	static PropertyInfo sourcePath, sourceRelative, sourceOutOfDate, expandIncludes, ignoreCore;
	static MethodInfo sourceRead, preprocess;
	static string engineId, coreShaders, folder;
	static volatile bool off;
	static bool storing = true;
	static int combosSaid;

	// The Slang shape: OfflineResult's values, SlangOutput.PathOf, and a lock for each source.
	static object upToDate, compiled;
	static MethodInfo compileTarget;
	static Func<string, string> outputOf;
	static readonly ConcurrentDictionary<string, SemaphoreSlim> sources = new( StringComparer.OrdinalIgnoreCase );

	internal static void Install( Assembly engine )
	{
		if ( CacheStore.Root is null )
			return;

		var managed = Path.GetDirectoryName( engine.Location );
		if ( string.IsNullOrEmpty( managed ) )
		{
			Patches.Skipped( Patch, "Sandbox.Engine's folder" );
			return;
		}

		var root = Path.GetFullPath( Path.Combine( managed, "..", ".." ) );
		if ( FindSlang( engine ) is { } slang )
		{
			engineId = EngineIdentity.Of( root );
			folder = Path.Combine( CacheStore.Root, "shaders" );
			Directory.CreateDirectory( folder );
			compileHook = Detours.On( slang, typeof( ShaderCache ).GetMethod( nameof( AroundSlang ), Patches.Statics ).MakeGenericMethod( upToDate.GetType() ) );
			CacheStore.PruneLater();
			Log.Write( $"compile: {Patch} installed (Slang): compiled shaders are kept in {CacheStore.Root}" );
			return;
		}

		shader = ShaderTypes.Find( engine );
		if ( shader is null )
		{
			Patches.Skipped( Patch, "OfflineShaders.CompileGameShaderAsync(string, string, Action<string>), and ShaderCompile.Compile(string, string, ShaderCompileOptions, CancellationToken)" );
			return;
		}

		const string Space = "Sandbox.Engine.Shaders.";
		sourceType = engine.GetType( Space + "ShaderSource" );
		preprocessorType = engine.GetType( Space + "ShaderPreprocessor" );
		preprocessorOptions = engine.GetType( Space + "ShaderPreprocessorOptions" );
		sourcePath = sourceType?.GetProperty( "AbsolutePath" );
		sourceRelative = sourceType?.GetProperty( "RelativePath" );
		sourceOutOfDate = sourceType?.GetProperty( "IsOutOfDate" );
		sourceRead = sourceType?.GetMethod( "Read", Patches.Instance, Type.EmptyTypes );
		expandIncludes = preprocessorOptions?.GetProperty( "ExpandIncludes" );
		ignoreCore = preprocessorOptions?.GetProperty( "IgnoreCoreIncludes" );
		preprocess = preprocessorType?.GetMethod( "Preprocess", Patches.Instance, [typeof( string ), typeof( string ), typeof( string ), typeof( bool )] );

		if ( sourcePath?.SetMethod is null || sourceRelative?.SetMethod is null || sourceOutOfDate?.PropertyType != typeof( bool ) || sourceRead is null
			|| expandIncludes?.PropertyType != typeof( bool ) || ignoreCore?.PropertyType != typeof( bool ) || preprocess?.ReturnType != typeof( string )
			|| preprocessorType.GetConstructor( Patches.Instance, [preprocessorOptions] ) is null )
		{
			Patches.Skipped( Patch, "OfflineShaders.CompileGameShaderAsync (Slang), and ShaderSource.Read/IsOutOfDate or ShaderPreprocessor.Preprocess (VFX)" );
			return;
		}

		engineId = EngineIdentity.Of( root );
		coreShaders = Path.Combine( root, "core", "shaders" );
		folder = Path.Combine( CacheStore.Root, "shaders" );
		Directory.CreateDirectory( folder );

		compileHook = Detours.On( shader.Compile, typeof( ShaderCache ).GetMethod( nameof( AroundCompile ), Patches.Statics ).MakeGenericMethod( shader.Options, shader.Results ) );
		CacheStore.PruneLater();
		Log.Write( $"compile: {Patch} installed: compiled shaders are kept in {CacheStore.Root}" );
	}

	internal static void InstallCombos( Assembly engine )
	{
		var compiler = engine.GetType( "Sandbox.Engine.Shaders.ShaderCompile" );
		var combo = compiler?.GetMethod( "CompileSingleCombo", Patches.Statics );
		var parameters = combo?.GetParameters();
		if ( parameters is not { Length: 6 } || parameters[2].ParameterType != typeof( ulong ) || parameters[3].ParameterType != typeof( ulong )
			|| parameters[5].ParameterType != typeof( bool ) || parameters[5].Name != "useShaderCache"
			|| parameters[0].ParameterType.IsValueType || parameters[1].ParameterType.IsValueType || parameters[4].ParameterType.IsValueType || combo.ReturnType.IsValueType )
		{
			if ( combo is null && FindSlang( engine ) is not null )
				Log.Write( $"compile: {Combos} not needed: shaders compile with Slang here, which has no combo compile, and a forced compile reads the engine's cache of compiled stages as any other does" );
			else
				Patches.Skipped( Combos, "ShaderCompile.CompileSingleCombo(Shader, ProgramSource, ulong, ulong, ShaderCompileContext, bool useShaderCache)" );
			return;
		}

		comboHook = Detours.On( combo, WithComboCache );
		Log.Write( $"compile: {Combos} installed: forced shader compiles use the engine's combo cache too" );
	}

	/// <summary>
	/// OfflineShaders.CompileGameShaderAsync(string game, string source, Action&lt;string&gt; log) returning
	/// Task&lt;OfflineResult&gt;, with SlangOutput.PathOf(string): where every compile of a project's
	/// shader goes, in the shape the Slang patch relies on; or null.
	/// </summary>
	static MethodInfo FindSlang( Assembly engine )
	{
		if ( outputOf is not null )
			return compileTarget;

		var reference = engine.GetReferencedAssemblies().FirstOrDefault( static x => x.Name == "Borealis.Backend" );
		if ( reference is null )
			return null;

		Assembly backend;
		try
		{
			backend = (AssemblyLoadContext.GetLoadContext( engine ) ?? AssemblyLoadContext.Default).LoadFromAssemblyName( reference );
		}
		catch ( Exception e ) when ( e is FileNotFoundException or FileLoadException or BadImageFormatException )
		{
			return null;
		}

		var compile = backend.GetType( "Borealis.Backend.OfflineShaders" )?.GetMethod( "CompileGameShaderAsync", Patches.Statics, [typeof( string ), typeof( string ), typeof( Action<string> )] );
		var returns = compile?.ReturnType;
		if ( returns is not { IsConstructedGenericType: true } || returns.GetGenericTypeDefinition() != typeof( Task<> ) )
			return null;

		var result = returns.GetGenericArguments()[0];
		if ( !result.IsEnum || result.FullName != "Borealis.Slang.OfflineResult" || !result.GetEnumNames().Order( StringComparer.Ordinal ).SequenceEqual( ["Compiled", "Failed", "Skipped", "UpToDate"] ) )
			return null;

		var pathOf = result.Assembly.GetType( "Borealis.Slang.SlangOutput" )?.GetMethod( "PathOf", Patches.Statics, [typeof( string )] );
		if ( pathOf?.ReturnType != typeof( string ) )
			return null;

		upToDate = Enum.Parse( result, "UpToDate" );
		compiled = Enum.Parse( result, "Compiled" );
		compileTarget = compile;
		outputOf = pathOf.CreateDelegate<Func<string, string>>();
		return compile;
	}

	// Called for every combo, from many threads at once: one argument changed, nothing else.
	static object WithComboCache( Func<object, object, ulong, ulong, object, bool, object> orig, object vfx, object program, ulong staticCombo, ulong dynamicCombo, object context, bool useShaderCache )
	{
		if ( !useShaderCache && Interlocked.Exchange( ref combosSaid, 1 ) == 0 )
			Log.Write( $"compile: {Combos}: a forced shader compile uses the engine's combo cache" );
		return orig( vfx, program, staticCombo, dynamicCombo, context, true );
	}

	static Task<TResults> AroundCompile<TOptions, TResults>( Func<string, string, TOptions, CancellationToken, Task<TResults>> orig, string absolutePath, string relativePath, TOptions options, CancellationToken token ) where TResults : class
	{
		if ( off )
			return orig( absolutePath, relativePath, options, token );

		string key = null;
		try
		{
			// A dump of every combo's SPIR-V is made by compiling: there is nothing to take from a cache.
			object boxed = options;
			if ( string.IsNullOrEmpty( (string)shader.SpirvDumpPath.GetValue( boxed ) ) )
			{
				// The engine's answer for a shader that is up to date, without it making the same test again.
				if ( !(bool)shader.ForceRecompile.GetValue( boxed ) && !OutOfDate( absolutePath, relativePath ) )
				{
					var current = Activator.CreateInstance<TResults>();
					shader.Success.SetValue( current, true );
					shader.Skipped.SetValue( current, true );
					return Task.FromResult( current );
				}
				key = Key( absolutePath, relativePath );
			}
		}
		catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException or TargetInvocationException )
		{
			// A shader that cannot be read or does not parse: the engine says so in its own words.
			key = null;
		}
		catch ( Exception e )
		{
			Disable( e );
		}

		return key is null ? orig( absolutePath, relativePath, options, token ) : Cached( orig, absolutePath, relativePath, options, token, key );
	}

	static async Task<TResults> Cached<TOptions, TResults>( Func<string, string, TOptions, CancellationToken, Task<TResults>> orig, string absolutePath, string relativePath, TOptions options, CancellationToken token, string key ) where TResults : class
	{
		var entry = Path.Combine( folder, key[..2], $"{key}.txt" );
		try
		{
			if ( File.Exists( entry ) && await Restore<TResults>( entry, absolutePath, relativePath ) is { } kept )
				return kept;
		}
		catch ( Exception e )
		{
			Disable( e );
		}

		var watch = Stopwatch.StartNew();
		var result = await orig( absolutePath, relativePath, options, token );
		try
		{
			// Kept only when what it was compiled from is still what is on disk now.
			if ( !off && storing && Compiled( result ) is { } bytes && Key( absolutePath, relativePath ) == key )
				Keep( entry, result, bytes, watch.Elapsed.TotalSeconds );
		}
		catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException )
		{
			storing = false;
			Log.Write( $"compile: {Patch} keeps no more shaders, the cache folder cannot be written: {e.Message}" );
		}
		catch ( Exception e )
		{
			Disable( e );
		}
		return result;
	}

	// ---------------------------------------------------------------- Slang

	static Task<TResult> AroundSlang<TResult>( Func<string, string, Action<string>, Task<TResult>> orig, string game, string source, Action<string> log ) where TResult : struct, Enum
	{
		if ( off || string.IsNullOrEmpty( source ) )
			return orig( game, source, log );
		return Slang( orig, game, source, log );
	}

	sealed record Kept( string Hash, long Size, string Seconds, string[] Lines );

	static async Task<TResult> Slang<TResult>( Func<string, string, Action<string>, Task<TResult>> orig, string game, string source, Action<string> log ) where TResult : struct, Enum
	{
		// One compile of a source at a time, so that what is put beside it and taken back is this compile's.
		var gate = sources.GetOrAdd( Path.GetFullPath( source ), static _ => new SemaphoreSlim( 1, 1 ) );
		await gate.WaitAsync().ConfigureAwait( false );
		try
		{
			string output = null, key = null, entry = null, previous = null;
			Kept kept = null;
			try
			{
				output = outputOf( source );
				key = SlangKey( source );
				entry = Path.Combine( folder, key[..2], $"{key}.txt" );
				if ( File.Exists( entry ) && Older( output, source ) && ReadKept( entry ) is { } found && !Holds( output, found ) )
				{
					// The file that was there is kept too, to be put back if the engine does not take this one.
					previous = File.Exists( output ) ? CacheStore.PutFile( output ).Hash : null;
					Place( found.Hash, output );
					kept = found;
				}
			}
			catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException )
			{
				// A source that cannot be read: the engine says so in its own words.
				key = null;
			}
			catch ( Exception e )
			{
				Disable( e );
				key = null;
			}

			var said = key is null ? null : new ConcurrentQueue<string>();
			var watch = Stopwatch.StartNew();
			var result = await orig( game, source, said is null ? log : line =>
			{
				said.Enqueue( line );
				log?.Invoke( line );
			} ).ConfigureAwait( false );

			var isCompiled = EqualityComparer<TResult>.Default.Equals( result, (TResult)compiled );
			var isCurrent = EqualityComparer<TResult>.Default.Equals( result, (TResult)upToDate );
			if ( kept is not null )
			{
				// The engine found what was put there current: it is what the engine would have compiled.
				if ( isCurrent )
				{
					foreach ( var line in kept.Lines )
						log?.Invoke( line );
					CacheStore.Touch( entry );
					Log.Write( $"compile: {Patch}: {source} taken from the cache{(kept.Seconds == "-" ? "" : $" (it took {kept.Seconds} s to compile)")}" );
					return (TResult)compiled;
				}

				// It compiled over it (something the shader reads changed since), or wrote nothing: then the file that was
				// there is put back.
				try
				{
					if ( !isCompiled && Holds( output, kept ) )
					{
						if ( previous is null )
							File.Delete( output );
						else
							Place( previous, output );
					}
				}
				catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException )
				{
					Log.Write( $"compile: {Patch}: {output} could not be put back as it was: {e.Message}" );
				}
			}

			if ( key is null || off || !storing )
				return result;

			try
			{
				// A compile is kept, and a current file nothing is kept for yet; only when the source is still what it was
				// compiled from.
				if ( (isCompiled || isCurrent && !File.Exists( entry )) && File.Exists( output ) && SlangKey( source ) == key )
					KeepSlang( entry, output, isCompiled ? [.. said] : [], isCompiled ? watch.Elapsed.TotalSeconds.ToString( "0.###", System.Globalization.CultureInfo.InvariantCulture ) : "-" );
			}
			catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException )
			{
				storing = false;
				Log.Write( $"compile: {Patch} keeps no more shaders, the cache folder cannot be written: {e.Message}" );
			}
			catch ( Exception e )
			{
				Disable( e );
			}
			return result;
		}
		finally
		{
			gate.Release();
		}
	}

	/// <summary>
	/// A hash of what an SLGC compile is kept under: the shader's file name and bytes, and the engine build.
	/// What else it read the engine checks itself, by the hashes the compiled file names.
	/// </summary>
	static string SlangKey( string source ) =>
		CacheStore.Sha( $"{SlangFormat}\n{engineId}\n{Path.GetFileName( source ).ToLowerInvariant()}\n{CacheStore.Hex( System.Security.Cryptography.SHA256.HashData( File.ReadAllBytes( source ) ) )}" );

	/// <summary>
	/// Whether the compiled file is missing or older than its source: the only times one is put there.
	/// </summary>
	static bool Older( string output, string source ) =>
		!File.Exists( output ) || File.GetLastWriteTimeUtc( output ) < File.GetLastWriteTimeUtc( source );

	/// <summary>
	/// Whether the file at <paramref name="output"/> is the kept one.
	/// </summary>
	static bool Holds( string output, Kept kept )
	{
		var file = new FileInfo( output );
		return file.Exists && file.Length == kept.Size && CacheStore.ShaFile( output ) == kept.Hash;
	}

	/// <summary>
	/// Writes a kept file where the engine reads it, as a compile writes it: a new file, newer than its source.
	/// </summary>
	static void Place( string hash, string output )
	{
		var blob = CacheStore.BlobPath( hash );
		File.Copy( blob, output, true );
		File.SetLastWriteTimeUtc( output, DateTime.UtcNow );
		CacheStore.Touch( blob );
	}

	static Kept ReadKept( string entry )
	{
		var lines = File.ReadAllLines( entry );
		if ( lines.Length != 4 || lines[0] != SlangFormat || lines[^1] != "end" )
			return null;
		if ( lines[1].Split( '\t' ) is not ["compiled", var hash, var length, var seconds] || !long.TryParse( length, out var size ) )
			return null;
		if ( lines[2].Split( '\t' ) is not ["log", var said] )
			return null;

		var blob = new FileInfo( CacheStore.BlobPath( hash ) );
		if ( !blob.Exists )
		{
			File.Delete( entry );
			return null;
		}
		if ( blob.Length != size )
			return null;

		string[] text = said == "-" ? [] : Array.ConvertAll( said.Split( ' ' ), static x => Encoding.UTF8.GetString( Convert.FromBase64String( x ) ) );
		return new Kept( hash, size, seconds, text );
	}

	static void KeepSlang( string entry, string output, string[] said, string seconds )
	{
		var log = said.Length == 0 ? "-" : string.Join( ' ', Array.ConvertAll( said, static x => Convert.ToBase64String( Encoding.UTF8.GetBytes( x ) ) ) );
		var (hash, size) = CacheStore.PutFile( output );
		CacheStore.PutText( entry, $"{SlangFormat}\ncompiled\t{hash}\t{size}\t{seconds}\nlog\t{log}\nend\n" );
	}

	static void Disable( Exception e )
	{
		if ( off )
			return;
		off = true;
		Patches.Failed( Patch, e );
	}

	/// <summary>
	/// The engine's own test, as ShaderCompile.Compile makes it: whether the .shader_c beside the
	/// source is missing or was compiled from something else.
	/// </summary>
	static bool OutOfDate( string absolutePath, string relativePath )
	{
		var source = Activator.CreateInstance( sourceType, true );
		sourcePath.SetValue( source, absolutePath );
		sourceRelative.SetValue( source, relativePath );
		sourceRead.Invoke( source, null );
		return (bool)sourceOutOfDate.GetValue( source );
	}

	/// <summary>
	/// A hash of everything the compiled shader is made from.
	/// </summary>
	static string Key( string absolutePath, string relativePath )
	{
		var options = Activator.CreateInstance( preprocessorOptions, true );
		expandIncludes.SetValue( options, true );
		ignoreCore.SetValue( options, true );
		var preprocessor = Activator.CreateInstance( preprocessorType, Patches.Instance, null, [options], null );
		var expanded = (string)preprocess.Invoke( preprocessor, [File.ReadAllText( absolutePath ), absolutePath, relativePath, false] );
		return CacheStore.Sha( $"{Format}\n{engineId}\n{EngineIdentity.OfSources( coreShaders )}\n{relativePath.Replace( '\\', '/' ).ToLowerInvariant()}\n{expanded}" );
	}

	static byte[] Compiled( object result )
	{
		if ( result is null || !(bool)shader.Success.GetValue( result ) || (bool)shader.Skipped.GetValue( result ) )
			return null;
		return (byte[])shader.CompiledShader.GetValue( result );
	}

	static void Keep( string entry, object result, byte[] bytes, double seconds )
	{
		var text = new StringBuilder( 512 );
		text.Append( Format ).Append( '\n' );
		text.Append( $"compiled\t{CacheStore.PutBytes( bytes )}\t{bytes.Length}\t{seconds.ToString( "0.###", System.Globalization.CultureInfo.InvariantCulture )}\n" );
		foreach ( var program in (IEnumerable)shader.Programs.GetValue( result ) )
		{
			var source = (string)shader.ProgramSource.GetValue( program ) ?? "";
			var output = shader.ProgramOutput.GetValue( program ) is List<string> lines ? Convert.ToBase64String( Encoding.UTF8.GetBytes( string.Join( '\n', lines ) ) ) : "-";
			text.Append( $"program\t{shader.ProgramName.GetValue( program )}\t{shader.ProgramCombos.GetValue( program )}\t{CacheStore.PutBytes( Encoding.UTF8.GetBytes( source ) )}\t{output}\n" );
		}
		text.Append( "end\n" );
		CacheStore.PutText( entry, text.ToString() );
	}

	/// <summary>
	/// The result of the compile kept in this entry, with its .shader_c written beside the
	/// source as a compile writes it; or null when the entry or a file of it is not whole.
	/// </summary>
	static async Task<TResults> Restore<TResults>( string entry, string absolutePath, string relativePath ) where TResults : class
	{
		var lines = await File.ReadAllLinesAsync( entry );
		if ( lines.Length < 3 || lines[0] != Format || lines[^1] != "end" )
			return null;

		var head = lines[1].Split( '\t' );
		if ( head.Length != 4 || head[0] != "compiled" || !long.TryParse( head[2], out var size ) )
			return null;

		var blob = CacheStore.BlobPath( head[1] );
		if ( !File.Exists( blob ) )
		{
			File.Delete( entry );
			return null;
		}

		var bytes = await File.ReadAllBytesAsync( blob );
		if ( bytes.Length != size )
			return null;

		var result = Activator.CreateInstance<TResults>();
		var programs = (IList)shader.Programs.GetValue( result );
		for ( var i = 2; i < lines.Length - 1; i++ )
		{
			var f = lines[i].Split( '\t' );
			if ( f.Length != 5 || f[0] != "program" || !File.Exists( CacheStore.BlobPath( f[3] ) ) )
				return null;

			var program = Activator.CreateInstance( shader.Program );
			shader.ProgramName.SetValue( program, f[1] );
			shader.ProgramCombos.SetValue( program, int.Parse( f[2] ) );
			shader.ProgramSource.SetValue( program, await File.ReadAllTextAsync( CacheStore.BlobPath( f[3] ) ) );
			shader.ProgramSuccess.SetValue( program, true );
			if ( f[4] != "-" )
				shader.ProgramOutput.SetValue( program, new List<string>( Encoding.UTF8.GetString( Convert.FromBase64String( f[4] ) ).Split( '\n' ) ) );
			programs.Add( program );
		}

		await File.WriteAllBytesAsync( absolutePath + "_c", bytes );
		shader.Success.SetValue( result, true );
		shader.CompiledShader.SetValue( result, bytes );
		CacheStore.Touch( entry );
		CacheStore.Touch( blob );
		Log.Write( $"compile: {Patch}: {relativePath} taken from the cache (it took {head[3]} s to compile)" );
		return result;
	}
}
