using System.Collections.Concurrent;
using System.Runtime.InteropServices;

namespace Toolgun.Hook.Speed;

/// <summary>
/// The native Linux engine: libtier0.so reaches the system through libc's stat64, lstat64,
/// fopen64, open64 and opendir, each through a slot of its global offset table. The slots are
/// pointed at the functions below, and put back when the patch ends. A folder is watched with
/// inotify from before it is listed, and the watch is read before every answer: the kernel queues
/// the event for a new name before the call that made the name returns, so a listing that has no
/// event waiting is what the folder holds.
/// </summary>
internal static unsafe class ProbesLinux
{
	const int ENOENT = 2;
	const int O_CREAT = 0x40;
	const int IN_NONBLOCK = 0x800, IN_CLOEXEC = 0x80000;
	const uint IN_MOVED_TO = 0x80, IN_CREATE = 0x100, IN_DELETE_SELF = 0x400, IN_MOVE_SELF = 0x800,
		IN_Q_OVERFLOW = 0x4000, IN_IGNORED = 0x8000, IN_ONLYDIR = 0x01000000;
	const short POLLPRI = 2, POLLERR = 8;
	const int PROT_READ = 1, PROT_WRITE = 2;
	const int MaxEntries = 4096;
	const string MountTable = "/proc/self/mountinfo";

	[DllImport( "libc", SetLastError = true )] static extern int inotify_init1( int flags );
	[DllImport( "libc", SetLastError = true )] static extern int inotify_add_watch( int fd, byte* path, uint mask );
	[DllImport( "libc" )] static extern int inotify_rm_watch( int fd, int wd );
	[DllImport( "libc" )] static extern nint read( int fd, void* buffer, nuint count );
	[DllImport( "libc", SetLastError = true )] static extern int open( byte* path, int flags );
	[DllImport( "libc" )] static extern int close( int fd );
	[DllImport( "libc" )] static extern int poll( PollFd* fds, nuint count, int timeout );
	[DllImport( "libc", SetLastError = true )] static extern int mprotect( void* address, nuint length, int protection );
	[DllImport( "libc" )] static extern byte* realpath( byte* path, byte* resolved );

	[StructLayout( LayoutKind.Sequential )]
	struct PollFd { internal int Fd; internal short Events, Revents; }

	[StructLayout( LayoutKind.Sequential )]
	struct Phdr { internal uint Type, Flags; internal ulong Offset, VirtualAddress, PhysicalAddress, FileSize, MemorySize, Align; }

	[StructLayout( LayoutKind.Sequential )]
	struct Dyn { internal long Tag; internal ulong Value; }

	[StructLayout( LayoutKind.Sequential )]
	struct Rela { internal ulong Offset, Info; internal long Addend; }

	[StructLayout( LayoutKind.Sequential )]
	struct Sym { internal uint Name; internal byte Info, Other; internal ushort Section; internal ulong Value, Size; }

	sealed class Watched( HashSet<string> names, HashSet<string> twice, int watch ) : Probes.Listing( names, twice )
	{
		internal readonly int Watch = watch;
	}

	// One slot of tier0's offset table that now points at the patch.
	readonly struct Slot( nint* address, nint original, nint ours )
	{
		internal readonly nint* Address = address;
		internal readonly nint Original = original, Ours = ours;
	}

	static delegate* unmanaged<byte*, void*, int> realStat, realLstat;
	static delegate* unmanaged<byte*, byte*, nint> realFopen;
	static delegate* unmanaged<byte*, int, uint, int> realOpen;
	static delegate* unmanaged<byte*, nint> realOpendir;

	static readonly List<Slot> slots = new();
	static readonly object gate = new();
	static readonly ConcurrentDictionary<int, Probes.Node> watches = new();
	static int inotify = -1, mountTable = -1;
	static nuint tierBase, tierEnd;
	static Phdr* tierHeaders;
	static int tierHeaderCount;

	internal static Probes.Backend Create( out string why )
	{
		why = null;
		if ( !File.Exists( MountTable ) )
		{
			why = "no /proc/self/mountinfo to tell the filesystems apart";
			return null;
		}

		// On the kernel's own filesystems a missing file costs under two microseconds, less than
		// an answer from here (4 µs measured): the patch is for an engine or a project on a
		// block device behind FUSE (NTFS through ntfs-3g), where it costs 23 µs and far more
		// when thirty threads ask the one ntfs-3g process at once.
		if ( !string.IsNullOrEmpty( Environment.GetEnvironmentVariable( "TOOLGUN_PROBES_ALWAYS" ) ) )
			return new Linux();
		var folders = new List<string> { AppContext.BaseDirectory };
		var arguments = Environment.GetCommandLineArgs();
		var project = Array.FindIndex( arguments, x => x.Equals( "-project", StringComparison.OrdinalIgnoreCase ) );
		if ( project >= 0 && project + 1 < arguments.Length )
			folders.Add( Path.GetDirectoryName( Path.GetFullPath( arguments[project + 1] ) ) );
		foreach ( var folder in folders )
		{
			if ( folder is not null && Real( folder ) is { } real && Probes.Filesystem( real.TrimEnd( '/' ), MountTable ) == "fuseblk" )
				return new Linux();
		}
		why = "neither the engine nor the project is on a filesystem behind FUSE, and elsewhere a missing file is cheap";
		return null;
	}

	// A path with every link followed, as the kernel names it in its tables; null when it is not there.
	static string Real( string path )
	{
		var real = stackalloc byte[4097];
		fixed ( byte* name = System.Text.Encoding.UTF8.GetBytes( path + "\0" ) )
			return realpath( name, real ) is null ? null : Marshal.PtrToStringUTF8( (nint)real );
	}

	sealed class Linux : Probes.Backend
	{
		internal override bool Windows => false;
		internal override bool WalksUnlisted => false;

		internal override bool Hook()
		{
			if ( !Module( Path.Combine( AppContext.BaseDirectory, "bin", "linuxsteamrt64", "libtier0.so" ) ) )
				return false;

			var libc = NativeLibrary.Load( "libc.so.6" );
			var found = Slots( libc );
			if ( found.Count == 0 )
				throw new InvalidOperationException( "libtier0.so has no slot for stat64, lstat64, fopen64, open64 or opendir that points at libc" );

			inotify = inotify_init1( IN_NONBLOCK | IN_CLOEXEC );
			if ( inotify < 0 )
				throw new IOException( $"inotify_init1 failed ({Marshal.GetLastPInvokeError()})" );
			fixed ( byte* table = "/proc/self/mountinfo\0"u8 )
				mountTable = open( table, 0x80000 );
			if ( mountTable < 0 )
				throw new IOException( $"{MountTable} could not be opened ({Marshal.GetLastPInvokeError()})" );

			// Everything is checked before anything is written.
			var writable = Writable();
			foreach ( var slot in found )
			{
				Write( slot.Address, slot.Ours, writable );
				slots.Add( slot );
			}
			return true;
		}

		internal override void Unhook()
		{
			var writable = Writable();
			foreach ( var slot in slots )
			{
				// Someone else's value stays; ours goes back to what was there.
				if ( *slot.Address == slot.Ours )
					Write( slot.Address, slot.Original, writable );
			}
			slots.Clear();
			lock ( gate )
			{
				watches.Clear();
				if ( inotify >= 0 )
					close( inotify );
				if ( mountTable >= 0 )
					close( mountTable );
				inotify = mountTable = -1;
			}
		}

		internal override void BeforeLookup()
		{
			lock ( gate )
				Drain();
		}

		internal override bool Current( Probes.Listing listing ) => true;

		internal override Probes.Listing List( Probes.Node node, out Probes.Outcome outcome )
		{
			var path = node.Path.Length == 0 ? "/" : node.Path;
			outcome = Probes.Outcome.Opaque;
			if ( !Probes.Stamped( path, MountTable ) )
				return null;

			int watch, generation;
			var bytes = System.Text.Encoding.UTF8.GetBytes( path + "\0" );
			lock ( gate )
			{
				if ( inotify < 0 )
					return null;
				fixed ( byte* p = bytes )
					watch = inotify_add_watch( inotify, p, IN_CREATE | IN_MOVED_TO | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR );
				if ( watch < 0 )
				{
					// ENOENT, ENOTDIR: not a folder. Anything else (no watches left): not this one.
					if ( Marshal.GetLastPInvokeError() is ENOENT or 20 )
						outcome = Probes.Outcome.Missing;
					return null;
				}
				// One watch per folder: this folder under another name (a link, a bind mount), or
				// under a node the tree has let go of, gives its listing up. Two names for one
				// folder take it from each other a few times, then one keeps it.
				if ( !watches.TryAdd( watch, node ) )
				{
					var other = watches[watch];
					other.Generation++;
					Interlocked.Exchange( ref other.Listing, null );
					if ( Interlocked.Increment( ref other.Drops ) > Probes.MaxDrops )
						other.State = Probes.Opaque;
					watches[watch] = node;
				}
				generation = node.Generation;
			}

			var names = Probes.Names( path, MaxEntries, out var twice, out outcome );
			lock ( gate )
			{
				Drain();
				if ( names is null || node.Generation != generation || inotify < 0 )
				{
					if ( watches.TryRemove( new KeyValuePair<int, Probes.Node>( watch, node ) ) )
						inotify_rm_watch( inotify, watch );
					if ( names is not null )
						outcome = Probes.Outcome.Later;
					return null;
				}
				var listing = new Watched( names, twice, watch );
				Volatile.Write( ref node.Listing, listing );
				return listing;
			}
		}

		internal override void Dropped( Probes.Node node, Probes.Listing listing )
		{
			lock ( gate )
				Forget( node, listing );
		}
	}

	// Under the gate: the node's watch and everything listed below it, which was reached through it.
	static void Forget( Probes.Node node, Probes.Listing listing )
	{
		node.Generation++;
		if ( listing is Watched watched && watches.TryRemove( new KeyValuePair<int, Probes.Node>( watched.Watch, node ) ) && inotify >= 0 )
			inotify_rm_watch( inotify, watched.Watch );

		var children = node.Children;
		node.Forget();
		if ( children is null )
			return;
		foreach ( var child in children.Values )
			Forget( child, Interlocked.Exchange( ref child.Listing, null ) );
	}

	// Under the gate: every event that is waiting takes its folder's listing away, and a change of
	// the mount table (something mounted over a listed folder) takes them all.
	static void Drain()
	{
		if ( inotify < 0 )
			return;
		var buffer = stackalloc byte[4096];
		while ( true )
		{
			var got = read( inotify, buffer, 4096 );
			if ( got <= 0 )
				break;
			for ( nint at = 0; at + 16 <= got; )
			{
				var watch = *(int*)(buffer + at);
				var mask = *(uint*)(buffer + at + 4);
				var length = *(uint*)(buffer + at + 12);
				at += 16 + (nint)length;
				if ( (mask & IN_Q_OVERFLOW) != 0 )
				{
					Everything();
					continue;
				}
				if ( (mask & IN_IGNORED) != 0 && (mask & ~IN_IGNORED) == 0 )
					continue;
				if ( watches.TryGetValue( watch, out var node ) )
				{
					var listing = Interlocked.Exchange( ref node.Listing, null );
					if ( listing is not null )
						Interlocked.Increment( ref Probes.Relisted );
					// A folder still being listed has no listing yet: its generation tells the lister.
					Forget( node, listing );
					if ( listing is null )
					{
						if ( watches.TryRemove( new KeyValuePair<int, Probes.Node>( watch, node ) ) )
							inotify_rm_watch( inotify, watch );
					}
					node.Misses = 0;
					if ( Interlocked.Increment( ref node.Drops ) > Probes.MaxDrops )
						node.State = Probes.Opaque;
				}
			}
		}

		// The kernel marks an open mount table when anything is mounted or unmounted, and the poll takes the mark.
		var fd = new PollFd { Fd = mountTable, Events = POLLPRI };
		if ( poll( &fd, 1, 0 ) > 0 && (fd.Revents & (POLLPRI | POLLERR)) != 0 )
			Everything();
	}

	static void Everything()
	{
		foreach ( var (watch, node) in watches )
		{
			node.Generation++;
			if ( Interlocked.Exchange( ref node.Listing, null ) is not null )
				Interlocked.Increment( ref Probes.Relisted );
			node.Forget();
			inotify_rm_watch( inotify, watch );
		}
		watches.Clear();
	}

	// Where the engine's own libtier0.so is loaded, from /proc/self/maps, and its program headers.
	static bool Module( string file )
	{
		// The table of mappings names files by their real path.
		file = Real( file );
		if ( file is null )
			return false;

		nuint from = 0;
		var found = false;
		foreach ( var line in File.ReadLines( "/proc/self/maps" ) )
		{
			// 7f10a0000000-7f10a0021000 r--p 00000000 103:02 1234 /path/libtier0.so
			if ( !line.EndsWith( "/libtier0.so", StringComparison.Ordinal ) )
				continue;
			var fields = line.Split( ' ', 6, StringSplitOptions.RemoveEmptyEntries );
			if ( fields.Length < 6 || fields[2] != "00000000" || fields[5] != file )
				continue;
			from = nuint.Parse( fields[0].AsSpan( 0, fields[0].IndexOf( '-' ) ), System.Globalization.NumberStyles.HexNumber );
			found = true;
			break;
		}
		if ( !found )
			return false;

		// \x7fELF, 64 bit; e_phoff at 32, e_phentsize at 54, e_phnum at 56.
		var image = (byte*)from;
		if ( *(uint*)image != 0x464c457f || image[4] != 2 || *(ushort*)(image + 54) != sizeof( Phdr ) )
			throw new InvalidOperationException( "libtier0.so is not a 64-bit ELF image" );
		tierHeaders = (Phdr*)(image + *(ulong*)(image + 32));
		tierHeaderCount = *(ushort*)(image + 56);

		ulong low = ulong.MaxValue, high = 0;
		for ( var i = 0; i < tierHeaderCount; i++ )
		{
			if ( tierHeaders[i].Type != 1 )
				continue;
			low = Math.Min( low, tierHeaders[i].VirtualAddress & ~4095UL );
			high = Math.Max( high, tierHeaders[i].VirtualAddress + tierHeaders[i].MemorySize );
		}
		if ( low == ulong.MaxValue )
			throw new InvalidOperationException( "libtier0.so has nothing loaded" );
		tierBase = from - (nuint)low;
		tierEnd = tierBase + (nuint)high;
		return true;
	}

	// The slots of libtier0.so's relocations for the five functions, each holding libc's address
	// for its name, or one of tier0's own (the stub of a function not called yet).
	static List<Slot> Slots( nint libc )
	{
		Dyn* dynamic = null;
		for ( var i = 0; i < tierHeaderCount; i++ )
		{
			if ( tierHeaders[i].Type == 2 )
				dynamic = (Dyn*)(tierBase + (nuint)tierHeaders[i].VirtualAddress);
		}
		if ( dynamic is null )
			throw new InvalidOperationException( "libtier0.so has no dynamic section" );

		ulong jumps = 0, jumpsSize = 0, relocations = 0, relocationsSize = 0, symbols = 0, strings = 0;
		for ( var entry = dynamic; entry->Tag != 0; entry++ )
		{
			switch ( entry->Tag )
			{
				case 0x17: jumps = entry->Value; break;
				case 2: jumpsSize = entry->Value; break;
				case 7: relocations = entry->Value; break;
				case 8: relocationsSize = entry->Value; break;
				case 6: symbols = entry->Value; break;
				case 5: strings = entry->Value; break;
			}
		}
		if ( symbols == 0 || strings == 0 )
			throw new InvalidOperationException( "libtier0.so has no symbol table" );

		(string Name, nint Ours)[] wanted =
		[
			("stat64", (nint)(delegate* unmanaged<byte*, void*, int>)&Stat),
			("lstat64", (nint)(delegate* unmanaged<byte*, void*, int>)&Lstat),
			("fopen64", (nint)(delegate* unmanaged<byte*, byte*, nint>)&Fopen),
			("open64", (nint)(delegate* unmanaged<byte*, int, uint, int>)&Open),
			("opendir", (nint)(delegate* unmanaged<byte*, nint>)&Opendir),
		];

		var found = new List<Slot>();
		var symbolTable = (Sym*)Pointer( symbols );
		var stringTable = (byte*)Pointer( strings );
		foreach ( var (table, bytes) in new[] { (jumps, jumpsSize), (relocations, relocationsSize) } )
		{
			if ( table == 0 )
				continue;
			var entries = (Rela*)Pointer( table );
			for ( ulong i = 0; i < bytes / (ulong)sizeof( Rela ); i++ )
			{
				// R_X86_64_GLOB_DAT and R_X86_64_JUMP_SLOT hold a function's address and nothing else.
				var type = (uint)entries[i].Info;
				if ( type is not (6 or 7) )
					continue;
				var name = Marshal.PtrToStringUTF8( (nint)(stringTable + symbolTable[entries[i].Info >> 32].Name) );
				var index = Array.FindIndex( wanted, x => x.Name == name );
				if ( index < 0 )
					continue;

				var address = (nint*)(tierBase + (nuint)entries[i].Offset);
				var value = (nuint)(*address);
				var real = NativeLibrary.GetExport( libc, name );
				var lazy = value >= tierBase && value < tierEnd;
				if ( (nint)value != real && !lazy )
					throw new InvalidOperationException( $"libtier0.so's {name} does not point at libc: something else changed it" );
				found.Add( new Slot( address, (nint)value, wanted[index].Ours ) );

				// A stub resolves to libc on first use; the patch calls libc itself.
				switch ( name )
				{
					case "stat64": realStat = (delegate* unmanaged<byte*, void*, int>)real; break;
					case "lstat64": realLstat = (delegate* unmanaged<byte*, void*, int>)real; break;
					case "fopen64": realFopen = (delegate* unmanaged<byte*, byte*, nint>)real; break;
					case "open64": realOpen = (delegate* unmanaged<byte*, int, uint, int>)real; break;
					case "opendir": realOpendir = (delegate* unmanaged<byte*, nint>)real; break;
				}
			}
		}
		return found;
	}

	// The loader leaves the dynamic section's addresses as offsets in some builds and adds the base in others.
	static nuint Pointer( ulong value ) => value < tierBase ? tierBase + (nuint)value : (nuint)value;

	// The address ranges of this program that can be written, from /proc/self/maps.
	static List<(nuint From, nuint To)> Writable()
	{
		var ranges = new List<(nuint, nuint)>();
		foreach ( var line in File.ReadLines( "/proc/self/maps" ) )
		{
			var space = line.IndexOf( ' ' );
			var dash = line.IndexOf( '-' );
			if ( dash < 0 || space < dash || line.Length < space + 3 || line[space + 2] != 'w' )
				continue;
			ranges.Add( (nuint.Parse( line.AsSpan( 0, dash ), System.Globalization.NumberStyles.HexNumber ),
				nuint.Parse( line.AsSpan( dash + 1, space - dash - 1 ), System.Globalization.NumberStyles.HexNumber )) );
		}
		return ranges;
	}

	static void Write( nint* address, nint value, List<(nuint From, nuint To)> writable )
	{
		var at = (nuint)address;
		if ( writable.Exists( x => at >= x.From && at + 8 <= x.To ) )
		{
			Volatile.Write( ref *address, value );
			return;
		}

		// Made read-only after loading: open the page for the one write.
		var page = at & ~(nuint)4095;
		if ( mprotect( (void*)page, 4096, PROT_READ | PROT_WRITE ) != 0 )
			throw new IOException( $"libtier0.so's offset table could not be opened for writing ({Marshal.GetLastPInvokeError()})" );
		Volatile.Write( ref *address, value );
		mprotect( (void*)page, 4096, PROT_READ );
	}

	/// <summary>
	/// What the patch knows about a path libc was asked for. True when it is known to be missing.
	/// </summary>
	static bool Gone( byte* path, out Probes.Node pending )
	{
		pending = null;
		if ( !Probes.Active || path is null )
			return false;
		try
		{
			Span<char> text = stackalloc char[Probes.MaxPath];
			var length = 0;
			for ( ; path[length] != 0; length++ )
			{
				if ( length == Probes.MaxPath || path[length] > 0x7e )
					return false;
				text[length] = (char)path[length];
			}
			var answer = Probes.Find( text[..length], out pending );
			if ( answer == Probes.Answer.Ask )
			{
				Interlocked.Increment( ref Probes.Asked );
				return false;
			}
			if ( Probes.Check )
			{
				pending = null;
				checking = answer;
				return false;
			}
			Interlocked.Increment( ref Probes.Answered );
			return true;
		}
		catch ( Exception e )
		{
			pending = null;
			Probes.Fail( e );
			return false;
		}
	}

	[ThreadStatic] static Probes.Answer checking;

	// After libc answered: a miss counts towards listing the folder; with the check on, an answer
	// the patch would have given is compared with libc's.
	static void After( byte* path, bool found, int error, Probes.Node pending )
	{
		try
		{
			if ( checking != Probes.Answer.Ask )
			{
				var answer = checking;
				checking = Probes.Answer.Ask;
				Interlocked.Increment( ref Probes.Answered );
				if ( found || error != ENOENT )
					Probes.Mismatch( Marshal.PtrToStringUTF8( (nint)path ), answer );
			}
			else if ( !found && error == ENOENT )
			{
				if ( Probes.Trace )
					Probes.Unanswered( Marshal.PtrToStringUTF8( (nint)path ), 0 );
				if ( pending is not null )
					Probes.Missed( pending );
			}
		}
		catch ( Exception e )
		{
			Probes.Fail( e );
		}
		Marshal.SetLastSystemError( error );
	}

	[UnmanagedCallersOnly]
	static int Stat( byte* path, void* buffer )
	{
		var before = Marshal.GetLastSystemError();
		if ( Gone( path, out var pending ) )
		{
			Marshal.SetLastSystemError( ENOENT );
			return -1;
		}
		Marshal.SetLastSystemError( before );
		var result = realStat( path, buffer );
		if ( pending is not null || checking != Probes.Answer.Ask || Probes.Trace )
			After( path, result == 0, Marshal.GetLastSystemError(), pending );
		return result;
	}

	[UnmanagedCallersOnly]
	static int Lstat( byte* path, void* buffer )
	{
		var before = Marshal.GetLastSystemError();
		if ( Gone( path, out var pending ) )
		{
			Marshal.SetLastSystemError( ENOENT );
			return -1;
		}
		Marshal.SetLastSystemError( before );
		var result = realLstat( path, buffer );
		if ( pending is not null || checking != Probes.Answer.Ask || Probes.Trace )
			After( path, result == 0, Marshal.GetLastSystemError(), pending );
		return result;
	}

	[UnmanagedCallersOnly]
	static nint Fopen( byte* path, byte* mode )
	{
		// Only "r…" needs the file to be there already.
		if ( mode is null || mode[0] != (byte)'r' )
			return realFopen( path, mode );
		var before = Marshal.GetLastSystemError();
		if ( Gone( path, out var pending ) )
		{
			Marshal.SetLastSystemError( ENOENT );
			return 0;
		}
		Marshal.SetLastSystemError( before );
		var result = realFopen( path, mode );
		if ( pending is not null || checking != Probes.Answer.Ask || Probes.Trace )
			After( path, result != 0, Marshal.GetLastSystemError(), pending );
		return result;
	}

	[UnmanagedCallersOnly]
	static int Open( byte* path, int flags, uint mode )
	{
		if ( (flags & O_CREAT) != 0 )
			return realOpen( path, flags, mode );
		var before = Marshal.GetLastSystemError();
		if ( Gone( path, out var pending ) )
		{
			Marshal.SetLastSystemError( ENOENT );
			return -1;
		}
		Marshal.SetLastSystemError( before );
		var result = realOpen( path, flags, mode );
		if ( pending is not null || checking != Probes.Answer.Ask || Probes.Trace )
			After( path, result >= 0, Marshal.GetLastSystemError(), pending );
		return result;
	}

	[UnmanagedCallersOnly]
	static nint Opendir( byte* path )
	{
		var before = Marshal.GetLastSystemError();
		if ( Gone( path, out var pending ) )
		{
			Marshal.SetLastSystemError( ENOENT );
			return 0;
		}
		Marshal.SetLastSystemError( before );
		var result = realOpendir( path );
		if ( pending is not null || checking != Probes.Answer.Ask || Probes.Trace )
			After( path, result != 0, Marshal.GetLastSystemError(), pending );
		return result;
	}
}
