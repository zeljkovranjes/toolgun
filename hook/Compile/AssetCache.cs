using System.Collections;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Compile;

/// <summary>
/// A cache of compiled assets that outlives the project's own compiled files, as Unreal's
/// derived data cache and Unity's import artifacts do. The content build skips an asset whose
/// record still holds, but a clone without compiled files, a cleaned project or a switch back
/// to an earlier state compiles everything again. With this patch the editor's compiler
/// (Sandbox.ContentBuild.ResourceCompiler.Compile) first looks for an earlier compile of the
/// same source by the same engine that read exactly what is on disk now, and copies its
/// outputs into the job's staging folder instead of compiling. The build validates, publishes
/// and records them as it does a compile's.
///
/// What a compile depends on is not known before it runs, so each compile is kept with what it
/// reported reading: every input file with its contents' hash, every compiler fingerprint, and
/// every other asset's compiled file with its hash. An earlier compile is used only when all of
/// them are the same now. Paths are kept relative to the mounts, so a second clone finds them.
///
/// Describing an asset (which other assets' compiled files it will read) is kept the same way.
/// </summary>
internal static class AssetCache
{
	internal const string Patch = "compile-cache";
	const string Format = "toolgun compiled asset 2";

	// An asset compiled in several states keeps this many of them.
	const int Kept = 6;

	// Kept so the detours live as long as the program.
	static Detour compileHook, publishedHook, buildHook, buildSyncHook;

	static Api api;
	static string engine, engineId, folder;
	static volatile bool off;
	static bool storing = true;

	// Counts publications, to know a compiled file was replaced while a job that read it ran.
	static long sequence;
	static readonly ConcurrentDictionary<string, long> publishedAt = new( StringComparer.OrdinalIgnoreCase );

	// File contents' hashes by path, kept while size and time stay the same.
	static readonly ConcurrentDictionary<string, (long Size, long Time, string Hash)> hashes = new( StringComparer.OrdinalIgnoreCase );

	// Compiler fingerprints asked for during this build.
	static readonly Dictionary<(string Compiler, uint Data, string Name), uint?> fingerprints = new();

	static readonly ConditionalWeakTable<object, Code> codes = new();

	// Of the build that runs now.
	static bool forced;
	static int restored, described, stored, missed, bypassed;
	static long savedMs;

	internal static void Install( Assembly content )
	{
		if ( CacheStore.Root is null )
			return;

		var found = Api.Find( content );
		if ( found is null )
			return;

		var managed = Path.GetDirectoryName( content.Location );
		if ( string.IsNullOrEmpty( managed ) || !File.Exists( Path.Combine( managed, "Sandbox.Engine.dll" ) ) )
		{
			Patches.Skipped( Patch, "Sandbox.ContentBuild.dll beside Sandbox.Engine.dll" );
			return;
		}

		api = found;
		engine = Path.GetFullPath( Path.Combine( managed, "..", ".." ) );
		engineId = EngineIdentity.Of( engine );
		folder = Path.Combine( CacheStore.Root, "assets" );
		Directory.CreateDirectory( folder );

		compileHook = Detours.On( found.Compile, AroundCompile );
		publishedHook = Detours.On( found.Published, BeforePublished );
		buildHook = Detours.On( found.BuildAsync, AroundBuildAsync );
		buildSyncHook = Detours.On( found.Build, AroundBuild );
		CacheStore.PruneLater();
		Log.Write( $"compile: {Patch} installed: compiled assets are kept in {CacheStore.Root} (engine {engineId[..12]})" );
	}

	// ---------------------------------------------------------------- the build around the jobs

	static Task AroundBuildAsync( Func<object, object, CancellationToken, Task> orig, object request, object compiler, CancellationToken token )
	{
		Begin( request );
		var task = orig( request, compiler, token );
		task.ContinueWith( static _ => Summary(), TaskScheduler.Default );
		return task;
	}

	static object AroundBuild( Func<object, object, CancellationToken, object> orig, object request, object compiler, CancellationToken token )
	{
		Begin( request );
		try
		{
			return orig( request, compiler, token );
		}
		finally
		{
			Summary();
		}
	}

	static void Begin( object request )
	{
		try
		{
			// A forced build asks for compiles whatever is on disk: it gets them, and they are kept.
			forced = (bool)api.Force.GetValue( request );
			lock ( fingerprints )
				fingerprints.Clear();
			publishedAt.Clear();
			restored = described = stored = missed = bypassed = 0;
			savedMs = 0;
		}
		catch ( Exception e )
		{
			Disable( e );
		}
	}

	static void Summary()
	{
		if ( restored + described + stored + missed == 0 )
			return;

		string examples;
		lock ( misses )
		{
			examples = misses.Count == 0 ? "" : $" ({string.Join( "; ", misses )}{(missed > misses.Count ? "; ..." : "")})";
			misses.Clear();
			namedCompiles = namedDescribes = 0;
		}
		Log.Write( $"compile: {Patch}: {restored} compiles and {described} descriptions taken from the cache (they took {savedMs / 1000.0:0.0} s to make), {stored} new ones kept, {missed} not in it{examples}, {bypassed} left alone" );
	}

	// The first few jobs of this build that were not in the cache, with why: enough to see what keeps changing.
	static readonly List<string> misses = [];
	static int namedCompiles, namedDescribes;

	static void BeforePublished( Action<object, IReadOnlyList<string>> orig, object self, IReadOnlyList<string> paths )
	{
		if ( !off )
		{
			var at = Interlocked.Increment( ref sequence );
			for ( var i = 0; i < paths.Count; i++ )
				publishedAt[paths[i]] = at;
		}
		orig( self, paths );
	}

	// ---------------------------------------------------------------- one job

	static object AroundCompile( Func<object, object, CancellationToken, object> orig, object self, object job, CancellationToken token )
	{
		if ( off )
			return orig( self, job, token );

		Job known = null;
		try
		{
			known = Job.Read( self, job );
			if ( known is not null && !forced && known.Restore( self ) is { } kept )
				return kept;
		}
		catch ( Exception e )
		{
			known?.Undo();
			known = null;
			Disable( e );
		}

		if ( known is null )
			return orig( self, job, token );

		Interlocked.Increment( ref missed );
		lock ( misses )
		{
			// A few of each: compiles are what costs, descriptions come by the hundred.
			if ( known.Describes ? namedDescribes++ < 2 : namedCompiles++ < 4 )
				misses.Add( known.Why );
		}
		var watch = Stopwatch.StartNew();
		var result = orig( self, job, token );
		try
		{
			if ( storing && known.Keep( result, watch.Elapsed.TotalSeconds ) )
				Interlocked.Increment( ref stored );
		}
		catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException )
		{
			// A full or read-only disk: compiles go on, nothing more is kept.
			storing = false;
			Log.Write( $"compile: {Patch} keeps no more compiles, the cache folder cannot be written: {e.Message}" );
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
	/// What is known of a job before it runs: where an earlier run of it would be kept.
	/// </summary>
	sealed class Job
	{
		bool describe;
		string staging, key;
		Roots roots;
		long startedAt;
		DateTime started;
		List<string> written;

		internal static Job Read( object compiler, object job )
		{
			// Workers of a command line build compile with their own code, which this process does not know.
			if ( api.InProcess.GetValue( compiler ) is null )
				return null;

			var mode = api.JobMode.GetValue( job ).ToString();
			if ( mode is not ("Compile" or "Describe") )
				return null;

			var source = (string)api.JobSource.GetValue( job );
			var root = api.JobRoot.GetValue( job );
			var mod = (string)api.RootMod.GetValue( root );
			var rootPath = (string)api.RootPath.GetValue( root );
			var code = codes.GetValue( compiler, static _ => Code.Read() );
			var file = new FileInfo( source );
			if ( code.Generators || code.Compilers.Contains( Path.GetExtension( source ).TrimStart( '.' ) ) || !file.Exists || file.Length > 1L << 30 )
			{
				Interlocked.Increment( ref bypassed );
				return null;
			}

			var bytes = File.ReadAllBytes( source );
			if ( code.Compilers.Count > 0 && code.Embeds( bytes ) )
			{
				Interlocked.Increment( ref bypassed );
				return null;
			}

			var roots = new Roots( (IEnumerable)api.JobMounts.GetValue( job ), (string)api.JobStaging.GetValue( job ) );
			var relative = Path.GetRelativePath( rootPath, source ).Replace( '\\', '/' ).ToLowerInvariant();
			var args = string.Join( '\u001f', (IEnumerable<string>)api.JobArgs.GetValue( job ) );
			var sourceHash = CacheStore.Hex( System.Security.Cryptography.SHA256.HashData( bytes ) );
			string Key( string of ) => CacheStore.Sha( $"{Format}\n{of}\n{engineId}\n{roots.Names}\n{mod}\n{relative}\n{sourceHash}\n{args}" );

			return new Job
			{
				describe = mode == "Describe",
				staging = roots.Staging,
				roots = roots,
				key = Key( mode ),
				compileKey = Key( "Compile" ),
				name = $"{mode.ToLowerInvariant()} {relative}",
				startedAt = Volatile.Read( ref sequence ),
				started = DateTime.UtcNow,
			};
		}

		string Folder => Path.Combine( folder, key[..2], key );

		string compileKey, name, why = "never compiled from this source";

		/// <summary>
		/// The job by name, and why no earlier run of it could be used.
		/// </summary>
		internal string Why => $"{name}: {why}";

		internal bool Describes => describe;

		/// <summary>
		/// The result of an earlier run that read what is there to read now, with its outputs
		/// copied into staging; or null.
		/// </summary>
		internal object Restore( object compiler )
		{
			var kept = new DirectoryInfo( Folder );
			if ( !kept.Exists )
				return null;

			// A description lists what a compile will read, but not what the describing itself read (a model's
			// meshes name its materials). A compile does list those, so a description is only taken while a
			// compile of the same source is kept whose inputs are all as they are now.
			if ( describe && !CompiledFromWhatIsThere() )
			{
				why = "no compile of it is kept that read the files as they are now";
				return null;
			}

			var files = kept.GetFiles( "*.txt" );
			Array.Sort( files, static ( a, b ) => b.LastWriteTimeUtc.CompareTo( a.LastWriteTimeUtc ) );
			foreach ( var file in files )
			{
				var manifest = Manifest.Parse( File.ReadAllLines( file.FullName ) );
				if ( manifest is null )
					continue;
				if ( Changed( manifest, compiler ) is { } changed )
				{
					why = changed;
					continue;
				}

				if ( !CopyOutputs( manifest ) )
				{
					// A blob went when the cache was pruned: what refers to it goes too.
					Undo();
					file.Delete();
					continue;
				}

				CacheStore.Touch( file.FullName );
				Interlocked.Add( ref savedMs, (long)(manifest.Seconds * 1000) );
				if ( describe ) Interlocked.Increment( ref described );
				else Interlocked.Increment( ref restored );
				return manifest.ToResult( roots );
			}
			return null;
		}

		bool CompiledFromWhatIsThere()
		{
			var compiles = new DirectoryInfo( Path.Combine( folder, compileKey[..2], compileKey ) );
			if ( !compiles.Exists )
				return false;

			foreach ( var file in compiles.GetFiles( "*.txt" ) )
			{
				if ( Manifest.Parse( File.ReadAllLines( file.FullName ) ) is { } manifest && InputsChanged( manifest ) is null )
					return true;
			}
			return false;
		}

		/// <summary>
		/// What an earlier run read that is not the same now, or null when everything is.
		/// </summary>
		string Changed( Manifest manifest, object compiler )
		{
			if ( InputsChanged( manifest ) is { } input )
				return input;

			foreach ( var read in manifest.Reads )
			{
				// A file of the same name in a mount above hides the one read before.
				if ( !string.Equals( roots.Find( read.Source ), read.Source, StringComparison.OrdinalIgnoreCase ) )
					return $"{read.Source} is now found in another mount";
				if ( Roots.InStaging( read.File ) )
					continue;
				if ( !string.Equals( roots.Find( read.File ), read.File, StringComparison.OrdinalIgnoreCase ) )
					return $"{read.File} is now found in another mount";
				if ( roots.Resolve( read.File ) is not { } file )
					return $"{read.File} is in a mount this build does not have";

				var exists = File.Exists( file );
				if ( read.OrderOnly || describe )
				{
					if ( exists != (read.Hash != "0") )
						return $"{read.File} {(exists ? "appeared" : "is gone")}";
				}
				else if ( (exists ? HashOf( file ) : "0") != read.Hash )
					return $"{read.File} is not what was read";
			}

			return SameFingerprints( manifest, compiler ) ? null : "a compiler's version changed";
		}

		/// <summary>
		/// The input file of an earlier run that is not the same now, or null when all are.
		/// </summary>
		string InputsChanged( Manifest manifest )
		{
			foreach ( var input in manifest.Inputs )
			{
				if ( Roots.InStaging( input.Path ) )
					continue;
				if ( roots.Resolve( input.Path ) is not { } path )
					return $"{input.Path} is in a mount this build does not have";

				var exists = File.Exists( path );
				if ( exists != input.Exists )
					return $"{input.Path} {(exists ? "appeared" : "is gone")}";
				if ( !exists )
					continue;

				if ( !string.Equals( roots.Find( input.Path ), input.Path, StringComparison.OrdinalIgnoreCase ) )
					return $"{input.Path} is now found in another mount";
				if ( HashOf( path ) != input.Hash )
					return $"{input.Path} changed";
			}
			return null;
		}

		static bool SameFingerprints( Manifest manifest, object compiler )
		{
			if ( manifest.Specials.Count == 0 )
				return true;

			List<(string Compiler, uint Data, string Name)> unknown = null;
			lock ( fingerprints )
			{
				foreach ( var special in manifest.Specials )
				{
					if ( !fingerprints.ContainsKey( (special.Compiler, special.Data, special.Name) ) )
						(unknown ??= []).Add( (special.Compiler, special.Data, special.Name) );
				}
			}

			if ( unknown is not null )
			{
				var ask = (IList)Activator.CreateInstance( api.ListOfSpecial );
				foreach ( var (name, data, what) in unknown )
					ask.Add( api.NewSpecial.Invoke( [name, data, what, 0u] ) );

				var answers = (IEnumerable)api.Fingerprints.Invoke( compiler, [ask] );
				var i = 0;
				lock ( fingerprints )
				{
					foreach ( var answer in answers )
						fingerprints[unknown[i++]] = (uint?)answer;
				}
			}

			lock ( fingerprints )
			{
				foreach ( var special in manifest.Specials )
				{
					if ( fingerprints[(special.Compiler, special.Data, special.Name)] != special.Fingerprint )
						return false;
				}
			}
			return true;
		}

		bool CopyOutputs( Manifest manifest )
		{
			foreach ( var output in manifest.Outputs )
			{
				var blob = new FileInfo( CacheStore.BlobPath( output.Blob ) );
				if ( !blob.Exists || blob.Length != output.Size )
					return false;
			}

			var now = DateTime.UtcNow;
			foreach ( var output in manifest.Outputs )
			{
				var to = Path.GetFullPath( Path.Combine( staging, output.Key ) );
				Directory.CreateDirectory( Path.GetDirectoryName( to ) );
				(written ??= []).Add( to );
				var blob = CacheStore.BlobPath( output.Blob );
				File.Copy( blob, to, true );

				// A compile's outputs are new files: anything that compares times finds these newer than their sources too.
				File.SetLastWriteTimeUtc( to, now );
				CacheStore.Touch( blob );
			}
			return true;
		}

		/// <summary>
		/// Takes back what a restore that did not finish wrote: the compile that follows starts from empty staging.
		/// </summary>
		internal void Undo()
		{
			if ( written is null )
				return;
			foreach ( var file in written )
			{
				try { File.Delete( file ); }
				catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException ) { }
			}
			written = null;
		}

		/// <summary>
		/// Keeps a successful run with what it read, unless any of that changed while it ran.
		/// </summary>
		internal bool Keep( object result, double seconds )
		{
			if ( !(bool)api.Success.GetValue( result ) )
				return false;

			var manifest = new Manifest { Seconds = seconds, Log = (string)api.ResultLog.GetValue( result ) ?? "" };

			foreach ( var input in (IEnumerable)api.Inputs.GetValue( result ) )
			{
				var path = (string)api.InputPath.GetValue( input );
				var exists = (bool)api.InputExists.GetValue( input );
				var checksum = (uint)api.InputChecksum.GetValue( input );
				var token = roots.Token( path );
				var hash = "-";
				if ( !Roots.InStaging( token ) )
				{
					// The compile saw other contents than are there now: what it made cannot be named after these.
					if ( File.Exists( path ) != exists )
						return false;
					if ( exists )
					{
						hash = HashOf( path );
						if ( uint.Parse( hash.AsSpan( 8 ), NumberStyles.HexNumber ) != checksum )
							return false;
					}
				}
				manifest.Inputs.Add( new( token, exists, checksum, (bool)api.InputGame.GetValue( input ), hash ) );
			}

			foreach ( var read in (IEnumerable)api.Prerequisites.GetValue( result ) )
			{
				var from = (string)api.ReadSource.GetValue( read );
				var compiled = (string)api.ReadCompiled.GetValue( read );
				var orderOnly = (bool)api.ReadOrderOnly.GetValue( read );
				var file = Path.GetFullPath( compiled ?? from + "_c" );
				var token = roots.Token( file );
				var hash = "0";
				if ( !Roots.InStaging( token ) )
				{
					// Published while this ran: which of the two the job read is not known.
					if ( publishedAt.TryGetValue( file, out var at ) && at > startedAt )
						return false;
					if ( File.Exists( file ) )
					{
						if ( File.GetLastWriteTimeUtc( file ) >= started )
							return false;
						hash = orderOnly || describe ? "1" : HashOf( file );
					}
				}
				manifest.Reads.Add( new( roots.Token( from ), compiled is null ? "-" : roots.Token( compiled ), orderOnly, token, hash ) );
			}

			foreach ( var special in (IEnumerable)api.Specials.GetValue( result ) )
				manifest.Specials.Add( new( (string)api.SpecialCompiler.GetValue( special ), (uint)api.SpecialData.GetValue( special ), (string)api.SpecialName.GetValue( special ), (uint)api.SpecialFingerprint.GetValue( special ) ) );

			foreach ( var argument in (IEnumerable<string>)api.Arguments.GetValue( result ) )
				manifest.Arguments.Add( argument );

			foreach ( var output in (IEnumerable<string>)api.Outputs.GetValue( result ) )
			{
				var relative = Path.GetRelativePath( staging, output ).Replace( '\\', '/' );
				if ( Path.IsPathRooted( relative ) || relative == ".." || relative.StartsWith( "../", StringComparison.Ordinal ) )
					return false;
				var (hash, size) = CacheStore.PutFile( output );
				manifest.Outputs.Add( new( relative, size, hash ) );
			}

			var text = manifest.ToString();
			var kept = new DirectoryInfo( Folder );
			if ( kept.Exists )
			{
				var files = kept.GetFiles( "*.txt" );
				Array.Sort( files, static ( a, b ) => b.LastWriteTimeUtc.CompareTo( a.LastWriteTimeUtc ) );
				for ( var i = Kept - 1; i < files.Length; i++ )
					files[i].Delete();
			}
			CacheStore.PutText( Path.Combine( Folder, $"{CacheStore.Sha( text )[..16]}.txt" ), text );
			return true;
		}
	}

	/// <summary>
	/// The hash of a file's contents as the content build computes it (XXH3-64, the low half of
	/// which is the checksum a compile reports), read again only when its size or time changed.
	/// </summary>
	static string HashOf( string path )
	{
		var file = new FileInfo( path );
		var (size, time) = (file.Length, file.LastWriteTimeUtc.Ticks);
		if ( hashes.TryGetValue( path, out var known ) && known.Size == size && known.Time == time )
			return known.Hash;

		var hash = api.HashFile( path );
		hashes[path] = (size, time, hash);
		return hash;
	}

	/// <summary>
	/// The folders a job reads from and writes to, by a name that is the same in every clone:
	/// each mount by its mod and its place among the mounts of that mod, the job's staging, and
	/// the engine's folder. A path in none of them keeps its full path.
	/// </summary>
	sealed class Roots
	{
		readonly List<(string Name, string Folder)> mounts = [];
		readonly List<(string Name, string Folder)> longestFirst;

		internal readonly string Staging;

		/// <summary>
		/// The mounts' names in mount order: part of what a compile is kept under.
		/// </summary>
		internal readonly string Names;

		internal Roots( IEnumerable jobMounts, string staging )
		{
			Staging = Folder( staging );
			var counts = new Dictionary<string, int>( StringComparer.OrdinalIgnoreCase );
			foreach ( ITuple mount in jobMounts )
			{
				var mod = ((string)mount[0]).ToLowerInvariant();
				counts[mod] = counts.GetValueOrDefault( mod ) + 1;
				mounts.Add( ($"m:{mod}#{counts[mod]}", Folder( (string)mount[1] )) );
			}

			Names = string.Join( ';', mounts.Select( static x => x.Name ) );
			longestFirst = [.. mounts, ("e", Folder( engine ))];
			longestFirst.Sort( static ( a, b ) => b.Folder.Length.CompareTo( a.Folder.Length ) );
		}

		static string Folder( string path ) => Path.GetFullPath( path ).TrimEnd( Path.DirectorySeparatorChar ) + Path.DirectorySeparatorChar;

		internal static bool InStaging( string token ) => token.StartsWith( "s|", StringComparison.Ordinal );

		internal string Token( string path )
		{
			var full = Path.GetFullPath( path );
			if ( full.StartsWith( Staging, StringComparison.OrdinalIgnoreCase ) )
				return $"s|{full[Staging.Length..].Replace( '\\', '/' )}";

			foreach ( var (name, folder) in longestFirst )
			{
				if ( full.StartsWith( folder, StringComparison.OrdinalIgnoreCase ) )
					return $"{name}|{full[folder.Length..].Replace( '\\', '/' )}";
			}
			return $"a|{full}";
		}

		internal string Resolve( string token )
		{
			var bar = token.IndexOf( '|' );
			if ( bar < 0 )
				return null;

			var (name, rest) = (token[..bar], token[(bar + 1)..]);
			if ( name == "a" )
				return rest;
			if ( name == "s" )
				return Path.Combine( Staging, rest );

			foreach ( var (known, folder) in longestFirst )
			{
				if ( known == name )
					return Path.Combine( folder, rest );
			}
			return null;
		}

		/// <summary>
		/// Where a file of a mount is found now: the same path in the last mount that has it,
		/// as the compiler looks for it; the token itself when no mount has it, or it is in none.
		/// </summary>
		internal string Find( string token )
		{
			var bar = token.IndexOf( '|' );
			if ( bar < 0 || !token.StartsWith( "m:", StringComparison.Ordinal ) )
				return token;

			var rest = token[(bar + 1)..];
			for ( var i = mounts.Count - 1; i >= 0; i-- )
			{
				if ( File.Exists( Path.Combine( mounts[i].Folder, rest ) ) )
					return $"{mounts[i].Name}|{rest}";
			}
			return token;
		}
	}

	/// <summary>
	/// A run of a job as it is kept: one line per fact, tab separated.
	/// </summary>
	sealed class Manifest
	{
		internal record struct Output( string Key, long Size, string Blob );
		internal record struct Input( string Path, bool Exists, uint Checksum, bool Game, string Hash );
		internal record struct Special( string Compiler, uint Data, string Name, uint Fingerprint );
		internal record struct Read( string Source, string Compiled, bool OrderOnly, string File, string Hash );

		internal double Seconds;
		internal string Log = "";
		internal readonly List<Output> Outputs = [];
		internal readonly List<Input> Inputs = [];
		internal readonly List<Special> Specials = [];
		internal readonly List<string> Arguments = [];
		internal readonly List<Read> Reads = [];

		public override string ToString()
		{
			var text = new StringBuilder( 1024 );
			text.Append( Format ).Append( '\n' );
			text.Append( "seconds\t" ).Append( Seconds.ToString( "0.###", CultureInfo.InvariantCulture ) ).Append( '\n' );
			text.Append( "log\t" ).Append( Convert.ToBase64String( Encoding.UTF8.GetBytes( Log ) ) ).Append( '\n' );
			foreach ( var x in Outputs ) text.Append( $"output\t{x.Key}\t{x.Size}\t{x.Blob}\n" );
			foreach ( var x in Inputs ) text.Append( $"input\t{x.Path}\t{(x.Exists ? 1 : 0)}\t{x.Checksum:x8}\t{(x.Game ? 1 : 0)}\t{x.Hash}\n" );
			foreach ( var x in Specials ) text.Append( $"special\t{x.Compiler}\t{x.Data}\t{x.Name}\t{x.Fingerprint:x8}\n" );
			foreach ( var x in Arguments ) text.Append( $"arg\t{x}\n" );
			foreach ( var x in Reads ) text.Append( $"read\t{x.Source}\t{x.Compiled}\t{(x.OrderOnly ? 1 : 0)}\t{x.File}\t{x.Hash}\n" );
			text.Append( "end\n" );
			return text.ToString();
		}

		/// <summary>
		/// Null for anything but a whole manifest of this format.
		/// </summary>
		internal static Manifest Parse( string[] lines )
		{
			if ( lines.Length < 4 || lines[0] != Format || lines[^1] != "end" )
				return null;

			var manifest = new Manifest();
			for ( var i = 1; i < lines.Length - 1; i++ )
			{
				var f = lines[i].Split( '\t' );
				switch ( f[0], f.Length )
				{
					case ("seconds", 2 ): manifest.Seconds = double.Parse( f[1], CultureInfo.InvariantCulture ); break;
					case ("log", 2 ): manifest.Log = Encoding.UTF8.GetString( Convert.FromBase64String( f[1] ) ); break;
					case ("output", 4 ): manifest.Outputs.Add( new( f[1], long.Parse( f[2] ), f[3] ) ); break;
					case ("input", 6 ): manifest.Inputs.Add( new( f[1], f[2] == "1", uint.Parse( f[3], NumberStyles.HexNumber ), f[4] == "1", f[5] ) ); break;
					case ("special", 5 ): manifest.Specials.Add( new( f[1], uint.Parse( f[2] ), f[3], uint.Parse( f[4], NumberStyles.HexNumber ) ) ); break;
					case ("arg", 2 ): manifest.Arguments.Add( f[1] ); break;
					case ("read", 6 ): manifest.Reads.Add( new( f[1], f[2], f[3] == "1", f[4], f[5] ) ); break;
					default: return null;
				}
			}
			return manifest;
		}

		/// <summary>
		/// The compiler's result for this run, with every path where it is in this job.
		/// </summary>
		internal object ToResult( Roots roots )
		{
			var outputs = new List<string>( Outputs.Count );
			foreach ( var x in Outputs )
				outputs.Add( Path.GetFullPath( Path.Combine( roots.Staging, x.Key ) ) );

			var inputs = (IList)Activator.CreateInstance( api.ListOfInput );
			foreach ( var x in Inputs )
				inputs.Add( api.NewInput.Invoke( [roots.Resolve( x.Path ), x.Exists, x.Checksum, x.Game] ) );

			var specials = (IList)Activator.CreateInstance( api.ListOfSpecial );
			foreach ( var x in Specials )
				specials.Add( api.NewSpecial.Invoke( [x.Compiler, x.Data, x.Name, x.Fingerprint] ) );

			var reads = (IList)Activator.CreateInstance( api.ListOfRead );
			foreach ( var x in Reads )
				reads.Add( api.NewRead.Invoke( [roots.Resolve( x.Source ), x.Compiled == "-" ? null : roots.Resolve( x.Compiled ), x.OrderOnly] ) );

			return api.NewResult.Invoke( [true, Log, outputs, inputs, specials, new List<string>( Arguments ), reads] );
		}
	}

	/// <summary>
	/// The compilers and generators of code that is not the engine's: a project's or an addon's,
	/// compiled when the editor starts and again when it changes. What they do to a compile is
	/// not in any file a compile reports, so what they take part in is never taken from the cache.
	/// </summary>
	sealed class Code
	{
		/// <summary>
		/// Some loaded code makes textures or other resources from parameters (a ResourceGenerator):
		/// any asset can embed one, so nothing is cached while it is loaded.
		/// </summary>
		internal bool Generators;

		/// <summary>
		/// The source types and embedded compilers that loaded code compiles.
		/// </summary>
		internal readonly HashSet<string> Compilers = new( StringComparer.OrdinalIgnoreCase );

		internal static Code Read()
		{
			var code = new Code();
			foreach ( var assembly in AppDomain.CurrentDomain.GetAssemblies() )
			{
				// Code the editor compiled is loaded from memory. What is loaded from a file is the engine's,
				// part of the engine's identity, or has no compilers (.NET, toolgun).
				if ( assembly.IsDynamic || !string.IsNullOrEmpty( assembly.Location ) )
					continue;

				Type[] types;
				try { types = assembly.GetTypes(); }
				catch ( ReflectionTypeLoadException e ) { types = e.Types; }

				foreach ( var type in types )
				{
					if ( type is null || type.IsAbstract )
						continue;
					for ( var parent = type.BaseType; parent is not null; parent = parent.BaseType )
					{
						var name = parent.IsGenericType ? parent.GetGenericTypeDefinition().FullName : parent.FullName;
						if ( name is "Sandbox.Resources.ResourceGenerator" or "Sandbox.Resources.ResourceGenerator`1" )
						{
							if ( !code.Generators )
								Log.Write( $"compile: {Patch} is off while {assembly.GetName().Name} is loaded: its {type.Name} makes resources in code the cache cannot see" );
							code.Generators = true;
						}
						else if ( name == "Sandbox.Resources.ResourceCompiler" )
						{
							foreach ( var attribute in type.GetCustomAttributesData() )
							{
								if ( attribute.AttributeType.Name == "ResourceIdentityAttribute" && attribute.ConstructorArguments.Count == 1 && attribute.ConstructorArguments[0].Value is string identity )
									code.Compilers.Add( identity );
							}
						}
					}
				}
			}

			// Said again only when the list changed: a compiler is made for every hotload.
			var list = string.Join( ", ", code.Compilers.Order() );
			if ( list.Length > 0 && Interlocked.Exchange( ref said, list ) != list )
				Log.Write( $"compile: {Patch} leaves these to their compilers, which are not the engine's: {list}" );
			return code;
		}

		static string said;

		/// <summary>
		/// Whether a source embeds a resource one of these compilers makes ("$compiler": "name").
		/// </summary>
		internal bool Embeds( byte[] source )
		{
			if ( source.AsSpan().IndexOf( "$compiler"u8 ) < 0 )
				return false;

			var text = Encoding.UTF8.GetString( source );
			foreach ( var name in Compilers )
			{
				if ( text.Contains( $"\"{name}\"", StringComparison.OrdinalIgnoreCase ) )
					return true;
			}
			return false;
		}
	}

	/// <summary>
	/// The content build's types as this patch uses them, found by name and checked for shape.
	/// </summary>
	sealed class Api
	{
		internal MethodInfo Compile, Published, Fingerprints, BuildAsync, Build;
		internal PropertyInfo InProcess, Force;
		internal PropertyInfo JobRoot, JobMounts, JobSource, JobStaging, JobArgs, JobMode, RootMod, RootPath;
		internal PropertyInfo Success, ResultLog, Outputs, Inputs, Specials, Arguments, Prerequisites;
		internal PropertyInfo InputPath, InputExists, InputChecksum, InputGame;
		internal PropertyInfo SpecialCompiler, SpecialData, SpecialName, SpecialFingerprint;
		internal PropertyInfo ReadSource, ReadCompiled, ReadOrderOnly;
		internal ConstructorInfo NewResult, NewInput, NewSpecial, NewRead;
		internal Type ListOfInput, ListOfSpecial, ListOfRead;
		internal Func<string, string> HashFile;

		internal static Api Find( Assembly content )
		{
			const string Space = "Sandbox.ContentBuild.";
			var compiler = content.GetType( Space + "ResourceCompiler" );
			var builder = content.GetType( Space + "ContentBuilder" );
			var request = content.GetType( Space + "BuildRequest" );
			var report = content.GetType( Space + "BuildReport" );
			var contract = content.GetType( Space + "IAssetCompiler" );
			var job = content.GetType( Space + "CompileJob" );
			var root = content.GetType( Space + "ContentRoot" );
			var result = content.GetType( Space + "CompileResult" );
			var input = content.GetType( Space + "InputFact" );
			var special = content.GetType( Space + "SpecialDependency" );
			var read = content.GetType( Space + "PrerequisiteRead" );
			var hashing = content.GetType( Space + "Hashing" );
			if ( compiler is null || builder is null || request is null || report is null || contract is null || job is null || root is null || result is null || input is null || special is null || read is null || hashing is null )
			{
				Patches.Skipped( Patch, "Sandbox.ContentBuild's ResourceCompiler, ContentBuilder, CompileJob, CompileResult or their parts" );
				return null;
			}

			var strings = typeof( IReadOnlyList<string> );
			Type ListOf( Type item ) => typeof( IReadOnlyList<> ).MakeGenericType( item );
			var api = new Api
			{
				Compile = compiler.GetMethod( "Compile", Patches.Instance, [job, typeof( CancellationToken )] ),
				Published = compiler.GetMethod( "Published", Patches.Instance, [strings] ),
				Fingerprints = compiler.GetMethod( "Fingerprints", Patches.Instance, [ListOf( special )] ),
				BuildAsync = builder.GetMethod( "BuildAsync", Patches.Statics, [request, contract, typeof( CancellationToken )] ),
				Build = builder.GetMethod( "Build", Patches.Statics, [request, contract, typeof( CancellationToken )] ),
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
				NewResult = result.GetConstructor( [typeof( bool ), typeof( string ), strings, ListOf( input ), ListOf( special ), strings, ListOf( read )] ),
				NewInput = input.GetConstructor( [typeof( string ), typeof( bool ), typeof( uint ), typeof( bool )] ),
				NewSpecial = special.GetConstructor( [typeof( string ), typeof( uint ), typeof( string ), typeof( uint )] ),
				NewRead = read.GetConstructor( [typeof( string ), typeof( string ), typeof( bool )] ),
				ListOfInput = typeof( List<> ).MakeGenericType( input ),
				ListOfSpecial = typeof( List<> ).MakeGenericType( special ),
				ListOfRead = typeof( List<> ).MakeGenericType( read ),
			};

			var hashFile = hashing.GetMethod( "File", Patches.Statics, [typeof( string )] );
			bool Is( PropertyInfo property, Type type ) => property?.PropertyType == type;
			var shaped = api.Compile?.ReturnType == result
				&& api.Published?.ReturnType == typeof( void )
				&& api.Fingerprints?.ReturnType == ListOf( typeof( uint? ) )
				&& api.BuildAsync?.ReturnType == typeof( Task<> ).MakeGenericType( report )
				&& api.Build?.ReturnType == report
				&& api.InProcess is not null && Is( api.Force, typeof( bool ) )
				&& Is( api.JobRoot, root ) && Is( api.JobMounts, typeof( IReadOnlyList<(string Mod, string Path)> ) )
				&& Is( api.JobSource, typeof( string ) ) && Is( api.JobStaging, typeof( string ) ) && Is( api.JobArgs, strings )
				&& api.JobMode is { PropertyType.IsEnum: true }
				&& Enum.GetNames( api.JobMode.PropertyType ).AsSpan().SequenceEqual( ["Compile", "Describe", "Adopt"] )
				&& Is( api.RootMod, typeof( string ) ) && Is( api.RootPath, typeof( string ) )
				&& Is( api.Success, typeof( bool ) ) && Is( api.ResultLog, typeof( string ) ) && Is( api.Outputs, strings )
				&& Is( api.Inputs, ListOf( input ) ) && Is( api.Specials, ListOf( special ) ) && Is( api.Arguments, strings ) && Is( api.Prerequisites, ListOf( read ) )
				&& Is( api.InputPath, typeof( string ) ) && Is( api.InputExists, typeof( bool ) ) && Is( api.InputChecksum, typeof( uint ) ) && Is( api.InputGame, typeof( bool ) )
				&& Is( api.SpecialCompiler, typeof( string ) ) && Is( api.SpecialData, typeof( uint ) ) && Is( api.SpecialName, typeof( string ) ) && Is( api.SpecialFingerprint, typeof( uint ) )
				&& Is( api.ReadSource, typeof( string ) ) && Is( api.ReadCompiled, typeof( string ) ) && Is( api.ReadOrderOnly, typeof( bool ) )
				&& api.NewResult is not null && api.NewInput is not null && api.NewSpecial is not null && api.NewRead is not null
				&& hashFile?.ReturnType == typeof( string );
			if ( !shaped )
			{
				Patches.Skipped( Patch, "the shape of Sandbox.ContentBuild's compile job, result or compiler" );
				return null;
			}

			api.HashFile = hashFile.CreateDelegate<Func<string, string>>();

			// What a compile reports the low half of: the 16 hex digits of a file's XXH3-64. A compile is
			// only kept when the two agree, so another hash here would keep nothing rather than something wrong.
			var probe = Path.Combine( CacheStore.Root, "tmp", Guid.NewGuid().ToString( "N" ) );
			try
			{
				File.WriteAllText( probe, "toolgun" );
				var hash = api.HashFile( probe );
				if ( hash.Length != 16 || !ulong.TryParse( hash, NumberStyles.HexNumber, null, out _ ) )
				{
					Patches.Skipped( Patch, "Hashing.File as the XXH3-64 of a file in hex" );
					return null;
				}
			}
			finally
			{
				File.Delete( probe );
			}
			return api;
		}
	}
}
