using System.Collections.Concurrent;
using System.IO.Enumeration;
using System.Reflection;
using System.Runtime.InteropServices;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// While it starts, the native engine asks for every asset's compiled file and its .meta in each
/// search path in turn (core, the base addons, every game mount's Assets and Mounts folders, the
/// project, its libraries, its cloud and transient folders): about half a million checks for files
/// that are not there, nearly all of them in a folder that does not exist either. Under Wine a
/// missing file costs 30 µs on a fast drive and 300 µs on NTFS over FUSE, because Wine walks the
/// path and reads a folder to look for the name in another case; natively it costs 2 µs, and
/// 23 µs over FUSE (far more when thirty threads ask the one ntfs-3g process at once).
///
/// All of the engine's file checks leave through tier0's imports of the system's file functions.
/// This patch points those imports at itself until the editor window shows, and answers "not
/// found" for a path when the listing of the deepest folder on it that exists does not have the
/// next name. It never answers that a file is there, and never anything else about a file: every
/// other call goes to the system as before.
///
/// A "not found" from a listing is only given when the listing is known to be current at that
/// moment: under Wine the folder's modification and change time are asked for with each answer
/// and must be what they were when it was listed (and the folder must have been left alone for
/// three seconds before that, so that a change in the same clock tick cannot hide); natively on
/// Linux the folder is watched with inotify from before it was listed, and the watch is read
/// before each answer. Only folders on filesystems that stamp a folder for every name added
/// are listed, and only names of plain ASCII are answered, compared without case.
///
/// Under Wine it is on wherever the engine runs: with the project on NTFS behind FUSE the
/// editor opens a quarter sooner, on a fast drive a second or two. Natively it is for an engine
/// or a project on a block device behind FUSE (NTFS through ntfs-3g), where a missing file is
/// dear; on the kernel's own filesystems it stays out unless TOOLGUN_PROBES_ALWAYS=1 asks.
/// TOOLGUN_PROBES_CHECK=1 asks the system as well for every answer given, times both and logs
/// any that the system would have answered differently. TOOLGUN_PROBES_TRACE=1 writes, beside
/// the log, the folders of the missing files it left to the system and why.
/// </summary>
internal static unsafe class Probes
{
	const string Patch = "probes";

	/// <summary>
	/// Longer paths are left to the system.
	/// </summary>
	internal const int MaxPath = 1024;

	// A folder is listed once this many checks below it found nothing: listing costs more than a few checks.
	const int MissesToList = 8;
	const int MaxChildren = 512;
	internal const int MaxDrops = 3;

	internal enum Answer
	{
		/// <summary>The system decides.</summary>
		Ask,
		/// <summary>The folder is there and has no such name.</summary>
		NoFile,
		/// <summary>A folder on the way is not there.</summary>
		NoPath,
	}

	internal enum Outcome { Listed, Missing, Opaque, Later }

	internal const int Unknown = 0, Missing = 1, Opaque = 2;

	/// <summary>
	/// What differs between Wine and Linux: how tier0's imports are found and changed, how a folder
	/// is listed, and how a listing is known to be current.
	/// </summary>
	internal abstract class Backend
	{
		/// <summary>Whether paths look like Z:\a\b (and names compare without case) or /a/b.</summary>
		internal abstract bool Windows { get; }

		/// <summary>Whether a folder that cannot be listed may still be walked through to the ones below it.</summary>
		internal abstract bool WalksUnlisted { get; }

		/// <summary>Points tier0's imports at the patch. False while tier0 is not loaded yet.</summary>
		internal abstract bool Hook();

		/// <summary>Puts tier0's imports back.</summary>
		internal abstract void Unhook();

		/// <summary>Called before every lookup, on the asking thread.</summary>
		internal virtual void BeforeLookup() { }

		internal abstract Listing List( Node node, out Outcome outcome );

		/// <summary>Whether the folder is, right now, as it was when listed.</summary>
		internal abstract bool Current( Listing listing );

		internal virtual void Dropped( Node node, Listing listing ) { }

		/// <summary>For the trace: what the backend counted.</summary>
		internal virtual string Describe() => "";
	}

	internal class Listing( HashSet<string> names, HashSet<string> twice )
	{
		internal readonly HashSet<string>.AlternateLookup<ReadOnlySpan<char>> Names = names.GetAlternateLookup<ReadOnlySpan<char>>();
		internal int Count => names.Count;

		/// <summary>
		/// Whether the folder holds this name in more than one spelling (LegacyPhong.shader_c and
		/// legacyphong.shader_c): which of them a path means is the system's to say.
		/// </summary>
		internal bool Twice( ReadOnlySpan<char> name ) => twice is not null && twice.GetAlternateLookup<ReadOnlySpan<char>>().Contains( name );
	}

	/// <summary>
	/// A folder some check went through. Its path is as the system spells it where that is known.
	/// </summary>
	internal sealed class Node( string path, Node parent )
	{
		/// <summary>Without a trailing separator: "Z:" and "" for the roots.</summary>
		internal readonly string Path = path;
		internal readonly Node Parent = parent;
		internal Listing Listing;
		internal volatile int State;
		internal int Misses, Threshold = MissesToList, Drops, Laters, Building;
		internal int Generation;
		internal long NotBefore;
		ConcurrentDictionary<string, Node> children;

		internal ConcurrentDictionary<string, Node> Children => children;

		internal Node Child( ReadOnlySpan<char> name, string spelled, StringComparer comparer )
		{
			var table = children;
			if ( table is null )
			{
				Interlocked.CompareExchange( ref children, new ConcurrentDictionary<string, Node>( comparer ), null );
				table = children;
			}
			if ( table.GetAlternateLookup<ReadOnlySpan<char>>().TryGetValue( name, out var child ) )
				return child;
			if ( table.Count >= MaxChildren )
				return null;
			spelled ??= name.ToString();
			return table.GetOrAdd( spelled, new Node( string.Concat( Path, backend.Windows ? "\\" : "/", spelled ), this ) );
		}

		internal void Forget() => children = null;
	}

	static Backend backend;
	static StringComparer childNames;
	static readonly Node[] drives = new Node[26];
	static Node root;

	static volatile bool active;
	static bool hooked, done, failed;
	static int attempts;
	static readonly object gate = new();

	// Kept so the detours and the timer live as long as the program.
	static Detour scopeHook, windowHook;
	static FieldInfo startupTiming;
	static Timer limit;

	internal static readonly bool Check = !string.IsNullOrEmpty( Environment.GetEnvironmentVariable( "TOOLGUN_PROBES_CHECK" ) );
	internal static readonly bool Trace = !string.IsNullOrEmpty( Environment.GetEnvironmentVariable( "TOOLGUN_PROBES_TRACE" ) );
	internal static long Answered, Asked, Listed, Relisted, Wrong;
	static long systemTicks, patchTicks;
	static readonly ConcurrentDictionary<string, (int Count, long Ticks)> unanswered = new();

	internal static bool Active => active;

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

		if ( RuntimeInformation.ProcessArchitecture != Architecture.X64 )
		{
			Log.Write( $"speed: {Patch} is for x64 only, s&box runs as shipped" );
			return;
		}

		string why;
		if ( OperatingSystem.IsWindows() )
			backend = ProbesWine.Create( out why );
		else if ( OperatingSystem.IsLinux() )
			backend = ProbesLinux.Create( out why );
		else
			why = "there is no tier0 of this system to patch";
		if ( backend is null )
		{
			Log.Write( $"speed: {Patch} not installed, s&box runs as shipped: {why}" );
			return;
		}

		childNames = backend.Windows ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
		root = new Node( "", null );
		scopeHook = Detours.On( scope, Scope );
		// The engine's native side may be up already.
		TryHook();
	}

	/// <summary>
	/// The patch ends when the editor window is made. Where that cannot be followed it ends with
	/// the last step of the project's load, or after ten minutes.
	/// </summary>
	internal static void InstallTools( Assembly tools )
	{
		if ( backend is null )
			return;
		var startup = tools.GetType( "Editor.EditorMainWindow" )?.GetMethod( "Startup", Speedup.Instance, Type.EmptyTypes );
		if ( startup is not null )
			windowHook = Detours.On( startup, Startup );
	}

	static void Startup( Action<object> orig, object window )
	{
		Stop( "the editor window" );
		orig( window );
	}

	static IDisposable Scope( Func<object, string, IDisposable> orig, object self, string name )
	{
		if ( !done && ReferenceEquals( self, startupTiming.GetValue( null ) ) )
		{
			if ( !hooked )
				TryHook();
			else if ( name == "Load Project: LoadWorkingSets" && windowHook is null )
				Stop( name );
		}
		return orig( self, name );
	}

	static void TryHook()
	{
		lock ( gate )
		{
			if ( hooked || done || failed )
				return;
			try
			{
				active = true;
				if ( !backend.Hook() )
				{
					active = false;
					// tier0 loads with the engine; a start that has not loaded it by now never will.
					if ( ++attempts > 64 )
					{
						done = true;
						Speedup.Skipped( Patch, "the engine's own tier0 among the loaded libraries" );
					}
					return;
				}
				hooked = true;
				limit = new Timer( _ => Stop( "ten minutes" ), null, TimeSpan.FromMinutes( 10 ), Timeout.InfiniteTimeSpan );
				AppDomain.CurrentDomain.ProcessExit += ( _, _ ) => Stop( "the end of the program" );
				Timing.Mark( $"{Patch}: answering the native engine's checks for missing files" );
				Log.Write( $"speed: {Patch} installed{(Check ? ", checking every answer against the system" : "")}" );
			}
			catch ( Exception e )
			{
				active = false;
				failed = true;
				Speedup.Failed( Patch, e );
			}
		}
	}

	/// <summary>
	/// Off for good: tier0's imports are put back and every listing is dropped.
	/// </summary>
	internal static void Stop( string why )
	{
		lock ( gate )
		{
			if ( done )
				return;
			done = true;
			active = false;
			if ( !hooked )
				return;
			try
			{
				backend.Unhook();
			}
			catch ( Exception e )
			{
				Log.Write( $"speed: {Patch}: tier0's imports could not be put back, they keep passing every call on: {e.Message}" );
			}
			if ( Trace )
				WriteTrace();
			Array.Clear( drives );
			root = new Node( "", null );
			limit?.Dispose();
			var timed = Check ? $", {Wrong} answers the system would not have given; the system took {Ms( systemTicks )} ms for the answered ones and the patch {Ms( patchTicks )} ms" : "";
			Log.Write( $"speed: {Patch} answered {Answered} of the native engine's {Answered + Asked} file checks from {Listed} folder listings "
				+ $"({Relisted} dropped after a change{timed}), off at {why}" );
		}
	}

	static long Ms( long ticks ) => ticks * 1000 / System.Diagnostics.Stopwatch.Frequency;

	/// <summary>
	/// With TOOLGUN_PROBES_CHECK: how long the patch took to find an answer, and how long the
	/// system then took to give the same one.
	/// </summary>
	internal static void Timed( long patch, long system )
	{
		Interlocked.Add( ref patchTicks, patch );
		Interlocked.Add( ref systemTicks, system );
	}

	/// <summary>
	/// A hook threw: from now on every call goes straight to the system.
	/// </summary>
	internal static void Fail( Exception e )
	{
		if ( failed )
			return;
		failed = true;
		active = false;
		Speedup.Failed( Patch, e );
	}

	/// <summary>
	/// With TOOLGUN_PROBES_CHECK: the system found what the patch said was not there.
	/// </summary>
	internal static void Mismatch( ReadOnlySpan<char> path, Answer answer )
	{
		if ( Interlocked.Increment( ref Wrong ) <= 20 )
			Log.Write( $"speed: {Patch}: WRONG ANSWER {answer} for {path.ToString()}" );
	}

	/// <summary>
	/// With TOOLGUN_PROBES_TRACE: the system found nothing at a path the patch had left to it,
	/// and took this long to say so.
	/// </summary>
	internal static void Unanswered( ReadOnlySpan<char> path, long ticks )
	{
		var slash = path.LastIndexOfAny( '/', '\\' );
		unanswered.AddOrUpdate( slash > 0 ? path[..slash].ToString() : path.ToString(), ( _, took ) => (1, took), static ( _, seen, took ) => (seen.Count + 1, seen.Ticks + took), ticks );
	}

	// The folders of the missing files left to the system, most asked first, each with what the
	// tree knows of the first folder on its path that could not answer.
	static void WriteTrace()
	{
		try
		{
			var lines = new List<string>
			{
				$"answered {Answered}, left to the system {Asked}, of those not found {unanswered.Values.Sum( x => x.Count )} in {unanswered.Count} folders, "
					+ $"which took the system {Ms( unanswered.Values.Sum( x => x.Ticks ) )} ms; {backend.Describe()}",
			};
			foreach ( var (folder, (count, ticks)) in unanswered.OrderByDescending( x => x.Value.Count ).Take( 400 ) )
				lines.Add( $"{count}\t{Ms( ticks )} ms\t{folder}\t{Explain( folder )}" );
			var stem = Environment.GetEnvironmentVariable( "TOOLGUN_HOOK_LOG" ) ?? Path.Combine( Path.GetTempPath(), "toolgun-hook" );
			File.WriteAllLines( stem + ".probes.txt", lines );
		}
		catch ( Exception e )
		{
			Log.Write( $"speed: {Patch}: the trace was not written: {e.Message}" );
		}
	}

	static string Explain( string folder )
	{
		ReadOnlySpan<char> path = folder;
		if ( path.StartsWith( @"\\?\" ) )
			path = path[4..];
		Node node;
		int i;
		if ( backend.Windows )
		{
			if ( path.Length < 2 || path[1] != ':' || !char.IsAsciiLetter( path[0] ) )
				return "not a drive path";
			node = drives[(path[0] | 0x20) - 'a'];
			i = 3;
		}
		else
		{
			if ( path.Length < 1 || path[0] != '/' )
				return "not an absolute path";
			node = root;
			i = 1;
		}

		while ( node is not null )
		{
			var listing = Volatile.Read( ref node.Listing );
			var state = listing is not null ? $"listed ({listing.Count} names)"
				: node.State switch { Missing => "not a folder", Opaque => "not listable", _ => $"not listed yet ({node.Misses} of {node.Threshold} misses)" };
			if ( i >= path.Length )
				return $"{node.Path}: {state}, and the name was in it or could not be answered";
			var j = i;
			while ( j < path.Length && !Separator( path[j] ) )
				j++;
			var name = path[i..j];
			if ( !Plain( name ) )
				return $"{node.Path}: {state}; '{name.ToString()}' is not a plain name";
			if ( listing is not null && !listing.Names.TryGetValue( name, out _ ) )
				return $"{node.Path}: {state}, has no '{name.ToString()}' (listed after the checks)";
			if ( listing is null && !(node.State == Opaque && backend.WalksUnlisted) )
				return $"{node.Path}: {state}";
			var children = node.Children;
			Node next = null;
			if ( children is null || !children.GetAlternateLookup<ReadOnlySpan<char>>().TryGetValue( name, out next ) )
				return $"{node.Path}: {state}; nothing known below '{name.ToString()}'";
			node = next;
			i = j + 1;
		}
		return "nothing known";
	}

	static bool Separator( char c ) => c == '/' || (c == '\\' && backend.Windows);

	// A path that starts with \\?\ goes to the kernel as written: only a backslash separates names.
	static bool Separator( char c, bool verbatim ) => verbatim ? c == '\\' : Separator( c );

	/// <summary>
	/// Whether a name can be answered from a listing the way the system would answer: plain ASCII,
	/// nothing Windows reads specially (wildcards, streams, short names, trailing dots and spaces,
	/// device names), and not "." or "..".
	/// </summary>
	static bool Plain( ReadOnlySpan<char> name )
	{
		if ( name.Length == 0 || name.Length > 255 )
			return false;
		foreach ( var c in name )
		{
			if ( c < 0x20 || c > 0x7e || c is '"' or '*' or ':' or '<' or '>' or '?' or '|' or '\\' or '/' or '~' )
				return false;
		}
		if ( name[^1] is '.' or ' ' || name[0] == ' ' )
			return false;

		// CON, PRN, AUX, NUL, COM1, LPT1, CONIN$ and the like, with or without an extension.
		var dot = name.IndexOf( '.' );
		var stem = dot < 0 ? name : name[..dot];
		if ( stem.Length is >= 3 and <= 7 )
		{
			Span<char> upper = stackalloc char[8];
			var length = stem.ToUpperInvariant( upper );
			ReadOnlySpan<char> device = upper[..length];
			if ( device is "CON" or "PRN" or "AUX" or "NUL" or "CONIN$" or "CONOUT$" )
				return false;
			if ( length == 4 && (device.StartsWith( "COM", StringComparison.Ordinal ) || device.StartsWith( "LPT", StringComparison.Ordinal )) )
				return false;
		}
		return true;
	}

	/// <summary>
	/// What is known about an absolute path without asking the system for it. With Ask and a
	/// folder in <paramref name="pending"/>, that folder is the first on the path that has no
	/// listing: tell it with <see cref="Missed"/> when the system finds nothing either.
	/// </summary>
	internal static Answer Find( ReadOnlySpan<char> path, out Node pending )
	{
		pending = null;
		if ( path.Length > MaxPath )
			return Answer.Ask;

		Node node;
		int i;
		var verbatim = false;
		if ( backend.Windows )
		{
			// \\?\X:\folder\file is X:\folder\file, as the engine's file system writes its paths.
			if ( path.Length > 4 && path[0] == '\\' && path[1] == '\\' && path[2] == '?' && path[3] == '\\' )
			{
				path = path[4..];
				verbatim = true;
			}
			if ( path.Length < 4 || path[1] != ':' || !Separator( path[2], verbatim ) || !char.IsAsciiLetter( path[0] ) )
				return Answer.Ask;
			var drive = (path[0] | 0x20) - 'a';
			node = drives[drive];
			if ( node is null )
			{
				Interlocked.CompareExchange( ref drives[drive], new Node( $"{char.ToUpperInvariant( path[0] )}:", null ), null );
				node = drives[drive];
			}
			i = 3;
		}
		else
		{
			if ( path.Length < 2 || path[0] != '/' )
				return Answer.Ask;
			node = root;
			i = 1;
		}

		// Every name on the path must be one a listing can answer, the last included: the system
		// reports a bad name anywhere (a wildcard, a trailing separator) before a missing folder.
		for ( var from = i; ; )
		{
			var to = from;
			while ( to < path.Length && !Separator( path[to], verbatim ) )
				to++;
			if ( !Plain( path[from..to] ) )
				return Answer.Ask;
			if ( to == path.Length )
				break;
			from = to + 1;
		}

		backend.BeforeLookup();
		while ( true )
		{
			var j = i;
			while ( j < path.Length && !Separator( path[j], verbatim ) )
				j++;
			var name = path[i..j];
			var last = j == path.Length;

			var listing = Volatile.Read( ref node.Listing );
			string spelled = null;
			if ( listing is null )
			{
				var state = node.State;
				if ( state == Unknown )
				{
					pending = node;
					return Answer.Ask;
				}
				if ( state != Opaque || !backend.WalksUnlisted || last )
					return Answer.Ask;
			}
			else
			{
				if ( !listing.Names.TryGetValue( name, out spelled ) )
				{
					if ( backend.Current( listing ) )
						return last ? Answer.NoFile : Answer.NoPath;
					Drop( node, listing );
					return Answer.Ask;
				}
				if ( last || listing.Twice( name ) )
					return Answer.Ask;
				// Natively a name in another case is another file: the folder below is the one asked for.
				if ( !backend.Windows )
					spelled = null;
			}

			node = node.Child( name, spelled, childNames );
			if ( node is null )
				return Answer.Ask;
			i = j + 1;
		}
	}

	/// <summary>
	/// The system found nothing at a path whose first unlisted folder is this one. After enough of
	/// those the folder is listed, on the thread that asked.
	/// </summary>
	internal static void Missed( Node node )
	{
		if ( Interlocked.Increment( ref node.Misses ) < node.Threshold || node.State != Unknown )
			return;
		if ( node.NotBefore != 0 && Environment.TickCount64 < node.NotBefore )
			return;
		if ( Interlocked.CompareExchange( ref node.Building, 1, 0 ) != 0 )
			return;
		try
		{
			if ( Volatile.Read( ref node.Listing ) is not null || node.State != Unknown || !active )
				return;
			var listing = backend.List( node, out var outcome );
			switch ( outcome )
			{
				case Outcome.Listed:
					Interlocked.Increment( ref Listed );
					break;
				case Outcome.Missing:
					node.State = Missing;
					break;
				case Outcome.Opaque:
					node.State = Opaque;
					break;
				default:
					// Written to a moment ago, or while it was read: look again in a second and a
					// half, a few times. A folder that never rests is not one to list.
					if ( ++node.Laters > 5 )
						node.State = Opaque;
					else
						node.NotBefore = Environment.TickCount64 + 1500;
					break;
			}
			node.Misses = 0;
		}
		finally
		{
			Volatile.Write( ref node.Building, 0 );
		}
	}

	/// <summary>
	/// A listing that is no longer what the folder holds. A folder that keeps changing is left alone.
	/// </summary>
	internal static void Drop( Node node, Listing listing )
	{
		if ( Interlocked.CompareExchange( ref node.Listing, null, listing ) != listing )
			return;
		Interlocked.Increment( ref Relisted );
		backend.Dropped( node, listing );
		node.Misses = 0;
		if ( Interlocked.Increment( ref node.Drops ) > MaxDrops )
			node.State = Opaque;
		else
			node.Threshold = MissesToList * 2;
	}

	/// <summary>
	/// The names in a folder, or why it is not listed: too many of them, or one that is not ASCII
	/// (filesystems fold those in ways of their own). Names that differ only in case are one
	/// name here, and come back in <paramref name="twice"/>.
	/// </summary>
	internal static HashSet<string> Names( string directory, int most, out HashSet<string> twice, out Outcome outcome )
	{
		outcome = Outcome.Opaque;
		twice = null;
		try
		{
			var names = new HashSet<string>( StringComparer.OrdinalIgnoreCase );
			var entries = new FileSystemEnumerable<string>( directory, ( ref FileSystemEntry e ) => e.FileName.ToString(),
				new EnumerationOptions { AttributesToSkip = 0, IgnoreInaccessible = false, RecurseSubdirectories = false, ReturnSpecialDirectories = false } );
			foreach ( var name in entries )
			{
				if ( names.Count >= most || !System.Text.Ascii.IsValid( name ) )
					return null;
				if ( !names.Add( name ) )
					(twice ??= new HashSet<string>( StringComparer.OrdinalIgnoreCase )).Add( name );
			}
			outcome = Outcome.Listed;
			return names;
		}
		catch ( Exception e ) when ( e is DirectoryNotFoundException or FileNotFoundException )
		{
			outcome = Outcome.Missing;
			return null;
		}
		catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException or System.Security.SecurityException )
		{
			return null;
		}
	}

	/// <summary>
	/// The filesystems whose folders get a new modification and change time (and an inotify
	/// event) for every name added to them by anything on this machine: the kernel's own disk
	/// filesystems and block devices behind FUSE (ntfs-3g). Not network or cloud filesystems.
	/// </summary>
	static readonly string[] stamped = ["ext4", "ext3", "ext2", "btrfs", "xfs", "f2fs", "bcachefs", "zfs", "tmpfs", "ntfs3", "fuseblk"];

	sealed record Mounts( long Read, (string Point, string Type)[] All );

	static Mounts mounts;

	/// <summary>
	/// Whether a folder (as Linux names it) is on one of those filesystems.
	/// </summary>
	internal static bool Stamped( string unixPath, string table ) => Array.IndexOf( stamped, Filesystem( unixPath, table ) ) >= 0;

	/// <summary>
	/// The type of the filesystem a folder (as Linux names it) is on, from the mount table at
	/// <paramref name="table"/>, read again when it is a second old. Null when no mount holds it.
	/// </summary>
	internal static string Filesystem( string unixPath, string table )
	{
		var known = mounts;
		var now = Environment.TickCount64;
		if ( known is null || now - known.Read > 1000 )
		{
			var all = new List<(string, string)>();
			foreach ( var line in File.ReadLines( table ) )
			{
				// 36 35 98:0 /root /mount/point rw,noatime shared:1 - ext4 /dev/sda1 rw
				var dash = line.IndexOf( " - ", StringComparison.Ordinal );
				var fields = line.Split( ' ', 6 );
				if ( dash < 0 || fields.Length < 6 )
					continue;
				var type = line[(dash + 3)..];
				var space = type.IndexOf( ' ' );
				all.Add( (Unescape( fields[4] ), space < 0 ? type : type[..space]) );
			}
			mounts = known = new Mounts( now, all.ToArray() );
		}

		// The mount a path is on is the longest mount point above it; of two at the same place, the later.
		var best = -1;
		string found = null;
		foreach ( var (point, type) in known.All )
		{
			if ( point.Length < best || !Under( unixPath, point ) )
				continue;
			best = point.Length;
			found = type;
		}
		return found;
	}

	static bool Under( string path, string point )
	{
		if ( point == "/" )
			return true;
		return path.StartsWith( point, StringComparison.Ordinal ) && (path.Length == point.Length || path[point.Length] == '/');
	}

	// The mount table writes a space as \040, and tab, newline and backslash likewise.
	static string Unescape( string text )
	{
		if ( !text.Contains( '\\' ) )
			return text;
		var result = new System.Text.StringBuilder( text.Length );
		for ( var i = 0; i < text.Length; i++ )
		{
			if ( text[i] == '\\' && i + 3 < text.Length && text[i + 1] is >= '0' and <= '3' )
			{
				result.Append( (char)Convert.ToInt32( text.Substring( i + 1, 3 ), 8 ) );
				i += 3;
			}
			else
			{
				result.Append( text[i] );
			}
		}
		return result.ToString();
	}
}
