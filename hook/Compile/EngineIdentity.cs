using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;

namespace Toolgun.Hook.Compile;

/// <summary>
/// What tells one build of the engine from another, for results that are only good for the
/// engine that made them: the name, size and time of every program and library under bin
/// (the native compilers, the managed engine, the asset type table), not the .NET runtime.
/// Any update of s&amp;box changes it, so everything cached before is simply not found.
/// </summary>
internal static class EngineIdentity
{
	static readonly ConcurrentDictionary<string, string> known = new( StringComparer.OrdinalIgnoreCase );
	static readonly ConcurrentDictionary<string, (long Size, long Time, string Hash)> files = new( StringComparer.OrdinalIgnoreCase );

	/// <param name="engine">The folder that holds bin (the one with sbox-dev in it).</param>
	internal static string Of( string engine ) => known.GetOrAdd( engine, static engine =>
	{
		var bin = new DirectoryInfo( Path.Combine( engine, "bin" ) );
		var text = new StringBuilder( 16384 );
		var folders = new List<DirectoryInfo> { bin };
		foreach ( var folder in bin.GetDirectories() )
		{
			if ( !folder.Name.Equals( "dotnet", StringComparison.OrdinalIgnoreCase ) )
				folders.Add( folder );
		}

		foreach ( var folder in folders )
		{
			var all = folder.GetFiles();
			Array.Sort( all, static ( a, b ) => string.CompareOrdinal( a.Name, b.Name ) );
			foreach ( var file in all )
			{
				// Not what compiles: symbols, documentation, logs, and toolgun itself.
				if ( file.Extension.ToLowerInvariant() is ".pdb" or ".xml" or ".log" or ".json" or ".dbg" || file.Name.StartsWith( "toolgun", StringComparison.OrdinalIgnoreCase ) )
					continue;
				text.Append( folder.Name ).Append( '/' ).Append( file.Name ).Append( '\t' ).Append( file.Length ).Append( '\t' ).Append( file.LastWriteTimeUtc.Ticks ).Append( '\n' );
			}
		}
		return CacheStore.Sha( text.ToString() );
	} );

	/// <summary>
	/// The contents of every source file under a folder (the engine's own shaders, which every
	/// shader includes from), as one hash. Each file is read again only when its size or time changed.
	/// </summary>
	internal static string OfSources( string folder )
	{
		var directory = new DirectoryInfo( folder );
		if ( !directory.Exists )
			return "none";

		var all = directory.GetFiles( "*", SearchOption.AllDirectories );
		Array.Sort( all, static ( a, b ) => string.CompareOrdinal( a.FullName, b.FullName ) );
		using var sha = IncrementalHash.CreateHash( HashAlgorithmName.SHA256 );
		foreach ( var file in all )
		{
			if ( file.Name.EndsWith( "_c", StringComparison.OrdinalIgnoreCase ) || file.Extension.Equals( ".meta", StringComparison.OrdinalIgnoreCase ) )
				continue;

			var (size, time) = (file.Length, file.LastWriteTimeUtc.Ticks);
			if ( !files.TryGetValue( file.FullName, out var seen ) || seen.Size != size || seen.Time != time )
				files[file.FullName] = seen = (size, time, CacheStore.ShaFile( file.FullName ));

			sha.AppendData( Encoding.UTF8.GetBytes( file.FullName[directory.FullName.Length..].Replace( '\\', '/' ) ) );
			sha.AppendData( Encoding.UTF8.GetBytes( seen.Hash ) );
		}
		return CacheStore.Hex( sha.GetHashAndReset() );
	}
}
