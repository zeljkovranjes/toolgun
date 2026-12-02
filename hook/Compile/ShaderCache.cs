using System.Collections;
using System.Diagnostics;
using System.Reflection;
using System.Text;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Compile;

/// <summary>
/// Two changes to shader compiling (Sandbox.Engine.Shaders.ShaderCompile).
///
/// shader-cache keeps every compiled shader under a hash of all that it was compiled from: the
/// .shader with its own includes expanded (by the engine's preprocessor), the engine's shader
/// sources, the path it is known by, and the engine build. A shader that has to compile and
/// was compiled from the same before (a save without a change, an undo, a branch switched
/// back, a clone without compiled files) gets its .shader_c from there.
///
/// shader-combos lets a compile the editor forces (every save of a .shader does) still use the
/// engine's own cache of compiled combos, as an unforced compile does. Forcing was meant to
/// skip the "is the .shader_c up to date" test, but it also turns that cache off, so one
/// changed line compiles every combo of every program again.
/// </summary>
internal static class ShaderCache
{
	internal const string Patch = "shader-cache";
	internal const string Combos = "shader-combos";
	const string Format = "toolgun compiled shader 1";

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

	internal static void Install( Assembly engine )
	{
		shader = ShaderTypes.Find( engine );
		if ( shader is null )
		{
			Patches.Skipped( Patch, "ShaderCompile.Compile(string, string, ShaderCompileOptions, CancellationToken)" );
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

		var managed = Path.GetDirectoryName( engine.Location );
		if ( CacheStore.Root is null || string.IsNullOrEmpty( managed )
			|| sourcePath?.SetMethod is null || sourceRelative?.SetMethod is null || sourceOutOfDate?.PropertyType != typeof( bool ) || sourceRead is null
			|| expandIncludes?.PropertyType != typeof( bool ) || ignoreCore?.PropertyType != typeof( bool ) || preprocess?.ReturnType != typeof( string )
			|| preprocessorType.GetConstructor( Patches.Instance, [preprocessorOptions] ) is null )
		{
			Patches.Skipped( Patch, "ShaderSource.Read/IsOutOfDate or ShaderPreprocessor.Preprocess" );
			return;
		}

		var root = Path.GetFullPath( Path.Combine( managed, "..", ".." ) );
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
			Patches.Skipped( Combos, "ShaderCompile.CompileSingleCombo(Shader, ProgramSource, ulong, ulong, ShaderCompileContext, bool useShaderCache)" );
			return;
		}

		comboHook = Detours.On( combo, WithComboCache );
		Log.Write( $"compile: {Combos} installed: forced shader compiles use the engine's combo cache too" );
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
