using System.Collections.Concurrent;
using System.IO.Enumeration;
using System.Reflection;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// While the project loads its game resources and custom asset files, s&amp;box asks whether
/// thousands of files exist (Zio's PhysicalFileSystem.FileExistsImpl/DirectoryExistsImpl): every
/// resource is looked up in each mounted folder in turn (the project, its libraries, its cloud
/// and transient folders, the engine's), most of them where it is not, and three times per
/// resource. Each answer is a trip to the disk; under Wine on a slow mount (NTFS over FUSE) a
/// missing file costs over half a millisecond, which made this most of "Load Game".
///
/// This patch answers those questions from a listing of the folder, made once per folder the
/// first time one of its files is asked about; a folder whose parent's listing does not have
/// it is known to be missing without asking. It is only on from "Load Project: Load Game" to the
/// first of "Load Project: DownloadCloudAssets", "Load Project: CompileAllAssets" or the editor
/// window (nothing compiles or downloads in between), and every listing is dropped whenever s&amp;box
/// creates, deletes, moves, copies or writes a file through these file systems.
/// </summary>
internal static class Exists
{
	const string Patch = "exists";
	const string Begin = "Load Project: Load Game";
	static readonly string[] Ends = ["Load Project: DownloadCloudAssets", "Load Project: CompileAllAssets"];

	// Kept so the detours live as long as the program.
	static readonly List<Detour> hooks = new();
	static Detour scopeHook;
	static FieldInfo startupTiming;

	static volatile bool active;
	static bool done;
	static readonly StringComparer names = OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
	static readonly ConcurrentDictionary<string, Listing> listings = new( names );
	internal static int Answered, Listed;

	internal static void InstallEngine( Assembly engine )
	{
		var record = engine.GetType( "Sandbox.Api+Events+EventRecord" );
		var scope = record?.GetMethod( "ScopeTimer", Speedup.Instance, [typeof( string )] );
		startupTiming = engine.GetType( "Sandbox.Engine.Bootstrap" )?.GetField( "StartupTiming", Speedup.Statics );
		if ( scope is null || scope.ReturnType != typeof( IDisposable ) || startupTiming is null )
		{
			Speedup.Skipped( Patch, "Api.Events.EventRecord.ScopeTimer(string) or Bootstrap.StartupTiming" );
			return;
		}
		scopeHook = Detours.On( scope, Scope );
	}

	internal static void InstallFilesystem( Assembly filesystem )
	{
		var zioName = filesystem.GetReferencedAssemblies().FirstOrDefault( x => x.Name == "Zio" );
		var zio = zioName is null ? null : Assembly.Load( zioName );
		var physical = zio?.GetType( "Zio.FileSystems.PhysicalFileSystem" );
		var path = zio?.GetType( "Zio.UPath" );
		var convert = physical?.GetMethod( "ConvertPathToInternal", BindingFlags.Instance | BindingFlags.Public, [path] );
		var file = physical?.GetMethod( "FileExistsImpl", Speedup.Instance, [path] );
		var directory = physical?.GetMethod( "DirectoryExistsImpl", Speedup.Instance, [path] );
		if ( path is null || convert?.ReturnType != typeof( string ) || file?.ReturnType != typeof( bool ) || directory?.ReturnType != typeof( bool ) )
		{
			Speedup.Skipped( Patch, "Zio PhysicalFileSystem.FileExistsImpl/DirectoryExistsImpl(UPath) or ConvertPathToInternal" );
			return;
		}

		// Everything that changes what is on disk drops the listings: the patch must see all of them.
		var writes = new (string Name, Type[] Args, string Kind)[]
		{
			("CreateDirectoryImpl", [path], nameof( Patches<object, object>.Write1 )),
			("DeleteFileImpl", [path], nameof( Patches<object, object>.Write1 )),
			("DeleteDirectoryImpl", [path, typeof( bool )], nameof( Patches<object, object>.Write1B )),
			("MoveDirectoryImpl", [path, path], nameof( Patches<object, object>.Write2 )),
			("MoveFileImpl", [path, path], nameof( Patches<object, object>.Write2 )),
			("CopyFileImpl", [path, path, typeof( bool )], nameof( Patches<object, object>.Write2B )),
			("ReplaceFileImpl", [path, path, path, typeof( bool )], nameof( Patches<object, object>.Write3B )),
			("OpenFileImpl", [path, typeof( FileMode ), typeof( FileAccess ), typeof( FileShare )], nameof( Patches<object, object>.Open )),
		};
		var patches = typeof( Patches<,> ).MakeGenericType( physical, path );
		var targets = new List<(MethodInfo Source, MethodInfo Target)>();
		foreach ( var (name, args, kind) in writes )
		{
			var source = physical.GetMethod( name, Speedup.Instance, args );
			if ( source is null )
			{
				Speedup.Skipped( Patch, $"Zio PhysicalFileSystem.{name}" );
				return;
			}
			targets.Add( (source, patches.GetMethod( kind, BindingFlags.Static | BindingFlags.NonPublic )) );
		}

		patches.GetMethod( nameof( Patches<object, object>.Bind ), BindingFlags.Static | BindingFlags.NonPublic ).Invoke( null, [convert] );
		foreach ( var (source, target) in targets )
			hooks.Add( Detours.On( source, target ) );
		hooks.Add( Detours.On( file, patches.GetMethod( nameof( Patches<object, object>.File ), BindingFlags.Static | BindingFlags.NonPublic ) ) );
		hooks.Add( Detours.On( directory, patches.GetMethod( nameof( Patches<object, object>.Directory ), BindingFlags.Static | BindingFlags.NonPublic ) ) );
		Log.Write( $"speed: {Patch} installed" );
	}

	static IDisposable Scope( Func<object, string, IDisposable> orig, object self, string name )
	{
		if ( !done && ReferenceEquals( self, startupTiming.GetValue( null ) ) )
		{
			if ( name == Begin )
				Start();
			else if ( active && Ends.Contains( name ) )
				Stop( name );
		}
		return orig( self, name );
	}

	static void Start()
	{
		listings.Clear();
		active = true;
		Timing.Mark( "exists: answering from folder listings" );
	}

	/// <summary>
	/// Off for good, listings dropped. Also called when the editor window shows.
	/// </summary>
	internal static void Stop( string why )
	{
		if ( done )
			return;
		done = true;
		active = false;
		listings.Clear();
		if ( Answered > 0 )
			Log.Write( $"speed: {Patch} answered {Answered} file and folder checks from {Listed} folder listings, off at {why}" );
	}

	internal static void Changed()
	{
		listings.Clear();
	}

	static bool Usable( string path )
	{
		// Leave to the disk what a listing cannot answer the way Windows would: short (8.3) names,
		// trailing dots or spaces, wildcards, and anything not fully qualified.
		if ( path is null || path.Length < 4 || !Path.IsPathFullyQualified( path ) )
			return false;
		var name = Path.GetFileName( path.AsSpan() );
		if ( name.IsEmpty || name[^1] is '.' or ' ' || name.IndexOfAny( "~*?\"<>|" ) >= 0 )
			return false;
		return Path.GetDirectoryName( path.AsSpan() ).Length > 0;
	}

	/// <summary>
	/// Whether a file (or a folder) exists, from the listing of its folder; null when the listing
	/// cannot be made, and the disk is asked as before.
	/// </summary>
	internal static bool? Lookup( string path, bool folder )
	{
		if ( !active || !Usable( path ) )
			return null;
		var listing = Get( Path.GetDirectoryName( path ) );
		if ( listing is null )
			return null;
		Interlocked.Increment( ref Answered );
		var name = Path.GetFileName( path );
		return folder ? listing.Folders.Contains( name ) : listing.Files.Contains( name );
	}

	static Listing Get( string directory )
	{
		if ( listings.TryGetValue( directory, out var known ) )
			return known;

		Listing listing;
		var parent = Path.GetDirectoryName( directory );
		if ( string.IsNullOrEmpty( parent ) )
		{
			listing = List( directory );
		}
		else
		{
			var above = Get( parent );
			if ( above is null )
				return null;
			listing = above.Folders.Contains( Path.GetFileName( directory ) ) ? List( directory ) : Listing.Missing;
		}

		if ( listing is null )
			return null;
		return listings.GetOrAdd( directory, listing );
	}

	static Listing List( string directory )
	{
		try
		{
			var files = new HashSet<string>( names );
			var folders = new HashSet<string>( names );
			var entries = new FileSystemEnumerable<(string Name, bool Folder)>( directory,
				( ref FileSystemEntry e ) => (e.FileName.ToString(), e.IsDirectory),
				new EnumerationOptions { AttributesToSkip = 0, IgnoreInaccessible = false, RecurseSubdirectories = false } );
			foreach ( var (name, folder) in entries )
				(folder ? folders : files).Add( name );
			Interlocked.Increment( ref Listed );
			return new Listing( files, folders );
		}
		catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException )
		{
			return null;
		}
	}

	sealed class Listing( HashSet<string> files, HashSet<string> folders )
	{
		internal static readonly Listing Missing = new( new HashSet<string>(), new HashSet<string>() );
		internal HashSet<string> Files { get; } = files;
		internal HashSet<string> Folders { get; } = folders;
	}

	/// <summary>
	/// The detours, typed with Zio's PhysicalFileSystem (TFs) and UPath (TPath), which the hook
	/// does not compile against.
	/// </summary>
	static class Patches<TFs, TPath>
	{
		static Func<TFs, TPath, string> convert;
		static bool failed;

		internal static void Bind( MethodInfo method ) => convert = method.CreateDelegate<Func<TFs, TPath, string>>();

		static bool? Answer( TFs self, TPath path, bool folder )
		{
			if ( failed || !active )
				return null;
			try
			{
				return Lookup( convert( self, path ), folder );
			}
			catch ( Exception e )
			{
				failed = true;
				Speedup.Failed( Patch, e );
				return null;
			}
		}

		internal static bool File( Func<TFs, TPath, bool> orig, TFs self, TPath path ) => Answer( self, path, false ) ?? orig( self, path );

		internal static bool Directory( Func<TFs, TPath, bool> orig, TFs self, TPath path ) => Answer( self, path, true ) ?? orig( self, path );

		internal static void Write1( Action<TFs, TPath> orig, TFs self, TPath a )
		{
			Changed();
			orig( self, a );
			Changed();
		}

		internal static void Write1B( Action<TFs, TPath, bool> orig, TFs self, TPath a, bool b )
		{
			Changed();
			orig( self, a, b );
			Changed();
		}

		internal static void Write2( Action<TFs, TPath, TPath> orig, TFs self, TPath a, TPath b )
		{
			Changed();
			orig( self, a, b );
			Changed();
		}

		internal static void Write2B( Action<TFs, TPath, TPath, bool> orig, TFs self, TPath a, TPath b, bool c )
		{
			Changed();
			orig( self, a, b, c );
			Changed();
		}

		internal static void Write3B( Action<TFs, TPath, TPath, TPath, bool> orig, TFs self, TPath a, TPath b, TPath c, bool d )
		{
			Changed();
			orig( self, a, b, c, d );
			Changed();
		}

		internal static Stream Open( Func<TFs, TPath, FileMode, FileAccess, FileShare, Stream> orig, TFs self, TPath path, FileMode mode, FileAccess access, FileShare share )
		{
			var writes = mode != FileMode.Open || (access & FileAccess.Write) != 0;
			if ( writes )
				Changed();
			var stream = orig( self, path, mode, access, share );
			if ( writes )
				Changed();
			return stream;
		}
	}
}
