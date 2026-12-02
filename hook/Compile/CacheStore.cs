using System.Security.Cryptography;
using System.Text;

namespace Toolgun.Hook.Compile;

/// <summary>
/// Where compiled results are kept between launches, outside s&amp;box and outside every project:
/// files named after the SHA-256 of their contents (blobs), and small text files that say which
/// blobs a compile of known inputs produced. Nothing here is ever changed in place: a file is
/// written beside its place and renamed, so a crash leaves no half file under a final name.
/// TOOLGUN_COMPILE_CACHE names the folder; TOOLGUN_COMPILE_CACHE_GB its size limit (20).
/// </summary>
internal static class CacheStore
{
	/// <summary>
	/// The cache folder, or null when none can be made: the caches are then off.
	/// </summary>
	internal static readonly string Root = FindRoot();

	static int pruning;

	static string FindRoot()
	{
		try
		{
			var folder = Environment.GetEnvironmentVariable( "TOOLGUN_COMPILE_CACHE" );
			if ( string.IsNullOrWhiteSpace( folder ) )
			{
				var cache = Environment.GetEnvironmentVariable( "XDG_CACHE_HOME" );
				if ( string.IsNullOrWhiteSpace( cache ) )
				{
					cache = OperatingSystem.IsWindows()
						? Environment.GetFolderPath( Environment.SpecialFolder.LocalApplicationData )
						: Path.Combine( Environment.GetFolderPath( Environment.SpecialFolder.UserProfile ), OperatingSystem.IsMacOS() ? "Library/Caches" : ".cache" );
				}
				if ( string.IsNullOrWhiteSpace( cache ) )
					return null;
				folder = Path.Combine( cache, "toolgun", "compile" );
			}

			folder = Path.GetFullPath( folder );
			Directory.CreateDirectory( Path.Combine( folder, "blobs" ) );
			Directory.CreateDirectory( Path.Combine( folder, "tmp" ) );
			return folder;
		}
		catch ( Exception e )
		{
			Log.Write( $"compile: no cache folder, the compile caches are off: {e.Message}" );
			return null;
		}
	}

	internal static string Hex( ReadOnlySpan<byte> hash ) => Convert.ToHexStringLower( hash );

	internal static string Sha( string text ) => Hex( SHA256.HashData( Encoding.UTF8.GetBytes( text ) ) );

	internal static string ShaFile( string path )
	{
		using var stream = new FileStream( path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, FileOptions.SequentialScan );
		return Hex( SHA256.HashData( stream ) );
	}

	internal static string BlobPath( string hash ) => Path.Combine( Root, "blobs", hash[..2], hash );

	static string Temp() => Path.Combine( Root, "tmp", Guid.NewGuid().ToString( "N" ) );

	/// <summary>
	/// Keeps a copy of a file under the hash of its contents and returns the hash and the size.
	/// </summary>
	internal static (string Hash, long Size) PutFile( string path )
	{
		var temp = Temp();
		try
		{
			string hash;
			long size;
			using ( var sha = IncrementalHash.CreateHash( HashAlgorithmName.SHA256 ) )
			using ( var from = new FileStream( path, FileMode.Open, FileAccess.Read, FileShare.Read, 1, FileOptions.SequentialScan ) )
			using ( var to = new FileStream( temp, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 ) )
			{
				var buffer = System.Buffers.ArrayPool<byte>.Shared.Rent( 1 << 17 );
				try
				{
					int read;
					while ( (read = from.Read( buffer, 0, buffer.Length )) > 0 )
					{
						sha.AppendData( buffer, 0, read );
						to.Write( buffer, 0, read );
					}
				}
				finally
				{
					System.Buffers.ArrayPool<byte>.Shared.Return( buffer );
				}
				size = to.Length;
				hash = Hex( sha.GetHashAndReset() );
			}
			Keep( temp, BlobPath( hash ) );
			return (hash, size);
		}
		finally
		{
			File.Delete( temp );
		}
	}

	/// <summary>
	/// Keeps bytes under their hash and returns it.
	/// </summary>
	internal static string PutBytes( byte[] bytes )
	{
		var hash = Hex( SHA256.HashData( bytes ) );
		var blob = BlobPath( hash );
		if ( File.Exists( blob ) )
			return hash;

		var temp = Temp();
		try
		{
			File.WriteAllBytes( temp, bytes );
			Keep( temp, blob );
		}
		finally
		{
			File.Delete( temp );
		}
		return hash;
	}

	/// <summary>
	/// Writes a text file in one step, so a reader finds all of it or none.
	/// </summary>
	internal static void PutText( string path, string text )
	{
		var temp = Temp();
		try
		{
			File.WriteAllText( temp, text );
			Keep( temp, path );
		}
		finally
		{
			File.Delete( temp );
		}
	}

	// The same contents under the same name: whichever copy got there first stays.
	static void Keep( string temp, string final )
	{
		if ( File.Exists( final ) )
			return;
		Directory.CreateDirectory( Path.GetDirectoryName( final ) );
		try
		{
			File.Move( temp, final, false );
		}
		catch ( IOException ) when ( File.Exists( final ) )
		{
		}
	}

	/// <summary>
	/// Marks a file as used now, which is what decides the order files go in when the cache is full.
	/// </summary>
	internal static void Touch( string path )
	{
		try
		{
			File.SetLastAccessTimeUtc( path, DateTime.UtcNow );
		}
		catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException )
		{
		}
	}

	/// <summary>
	/// Once per program, a while after it started and off every thread that compiles: when the
	/// cache is over its limit, the files unused for longest go until it is at four fifths of it.
	/// </summary>
	internal static void PruneLater()
	{
		if ( Root is null || Interlocked.Exchange( ref pruning, 1 ) != 0 )
			return;

		var thread = new Thread( () =>
		{
			try
			{
				Thread.Sleep( TimeSpan.FromMinutes( 2 ) );
				Prune();
			}
			catch ( Exception e )
			{
				Log.Write( $"compile: the cache was not pruned: {e.Message}" );
			}
		} )
		{ IsBackground = true, Name = "toolgun cache prune", Priority = ThreadPriority.Lowest };
		thread.Start();
	}

	static void Prune()
	{
		var limit = (double.TryParse( Environment.GetEnvironmentVariable( "TOOLGUN_COMPILE_CACHE_GB" ), out var gb ) && gb > 0 ? gb : 20.0) * (1L << 30);

		// Files a crashed program left half written.
		foreach ( var stale in new DirectoryInfo( Path.Combine( Root, "tmp" ) ).EnumerateFiles() )
		{
			if ( stale.LastWriteTimeUtc < DateTime.UtcNow.AddDays( -1 ) )
				stale.Delete();
		}

		var files = new List<(DateTime Used, long Size, string Path)>();
		long total = 0;
		foreach ( var file in new DirectoryInfo( Root ).EnumerateFiles( "*", SearchOption.AllDirectories ) )
		{
			files.Add( (file.LastAccessTimeUtc, file.Length, file.FullName) );
			total += file.Length;
		}
		if ( total <= limit )
			return;

		var before = total;
		files.Sort( static ( a, b ) => a.Used.CompareTo( b.Used ) );
		foreach ( var file in files )
		{
			if ( total <= limit * 0.8 )
				break;
			try
			{
				File.Delete( file.Path );
				total -= file.Size;
			}
			catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException )
			{
			}
		}
		Log.Write( $"compile: the cache was {before >> 20} MB, over its limit of {(long)limit >> 20} MB: the files unused for longest went, {total >> 20} MB stay" );
	}
}
