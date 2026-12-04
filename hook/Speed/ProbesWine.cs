using System.Runtime.InteropServices;

namespace Toolgun.Hook.Speed;

/// <summary>
/// The Windows engine under Wine: tier0.dll (its C runtime linked in) reaches the system through
/// its imports of kernel32's GetFileAttributesExW, GetFileAttributesW, CreateFileW, CreateFileA
/// and FindFirstFileExW. Those entries of its import table are pointed at the functions below,
/// and put back when the patch ends; nothing of the code is changed. A listing is current when
/// the folder at its path has the modification and change time it was listed with, asked for
/// with every answer (NtQueryFullAttributesFile: Wine reads both from the folder itself, and
/// Linux sets both whenever a name is added, taken away or renamed).
///
/// On Windows itself the patch stays out: a missing file is cheap there next to asking for a
/// folder's times, and nothing was measured.
/// </summary>
internal static unsafe class ProbesWine
{
	const int FileNotFound = 2, PathNotFound = 3;
	const uint OpenExisting = 3;
	const uint Directory = 0x10;
	const uint ReadWrite = 4;
	const int MaxEntries = 1024;
	const int NameNotFound = unchecked((int)0xC0000034), NtPathNotFound = unchecked((int)0xC000003A), NotADirectory = unchecked((int)0xC0000103);

	// A folder must have been left alone this long (100 ns units) to be listed: longer than the
	// coarsest clock a filesystem stamps with, so a later change always gets a later time.
	const long Settled = 3 * 10_000_000L;

	[DllImport( "kernel32", ExactSpelling = true )] static extern nint GetModuleHandleW( char* name );
	[DllImport( "kernel32", ExactSpelling = true )] static extern uint GetModuleFileNameW( nint module, char* name, uint size );
	[DllImport( "kernel32", ExactSpelling = true )] static extern nint GetProcAddress( nint module, byte* name );
	[DllImport( "kernel32", ExactSpelling = true, SetLastError = true )] static extern int VirtualProtect( void* address, nuint size, uint protection, uint* old );
	[DllImport( "kernel32", ExactSpelling = true )] static extern nint GetProcessHeap();
	[DllImport( "kernel32", ExactSpelling = true )] static extern int HeapFree( nint heap, uint flags, void* memory );
	[DllImport( "ntdll", ExactSpelling = true )] static extern int NtQueryFullAttributesFile( ObjectAttributes* attributes, NetworkOpenInformation* information );

	[StructLayout( LayoutKind.Sequential )]
	struct UnicodeString { internal ushort Length, MaximumLength; internal char* Buffer; }

	[StructLayout( LayoutKind.Sequential )]
	struct ObjectAttributes
	{
		internal uint Length;
		internal nint RootDirectory;
		internal UnicodeString* ObjectName;
		internal uint Attributes;
		internal void* SecurityDescriptor, SecurityQualityOfService;
	}

	[StructLayout( LayoutKind.Sequential )]
	struct NetworkOpenInformation
	{
		internal long CreationTime, LastAccessTime, LastWriteTime, ChangeTime, AllocationSize, EndOfFile;
		internal uint FileAttributes;
	}

	sealed class Stamped( HashSet<string> names, HashSet<string> twice, char[] path, long written, long changed ) : Probes.Listing( names, twice )
	{
		/// <summary>The folder as the kernel is asked for it (\??\Z:\folder), pinned.</summary>
		internal readonly char[] Path = path;
		internal readonly long Written = written, Changed = changed;
	}

	// One entry of tier0's import table that now points at the patch.
	readonly struct Slot( nint* address, nint original, nint ours )
	{
		internal readonly nint* Address = address;
		internal readonly nint Original = original, Ours = ours;
	}

	static delegate* unmanaged<char*, int, void*, int> realAttributesEx;
	static delegate* unmanaged<char*, uint> realAttributes;
	static delegate* unmanaged<char*, uint, uint, void*, uint, uint, nint, nint> realCreateW;
	static delegate* unmanaged<byte*, uint, uint, void*, uint, uint, nint, nint> realCreateA;
	static delegate* unmanaged<char*, int, void*, int, void*, uint, nint> realFindFirst;

	static delegate* unmanaged[Cdecl]<char*, byte*> unixName;
	static readonly List<Slot> slots = new();
	static string mountTable;

	/// <summary>The checks answered or passed on, by the import they came through.</summary>
	internal static readonly long[] Calls = new long[5];

	internal static Probes.Backend Create( out string why )
	{
		why = null;
		var kernel = NativeLibrary.Load( "kernel32.dll" );
		if ( !NativeLibrary.TryGetExport( kernel, "wine_get_unix_file_name", out var toUnix )
			|| !NativeLibrary.TryGetExport( kernel, "wine_get_dos_file_name", out var toDos ) )
		{
			why = "this is Windows itself, where the patch was not measured";
			return null;
		}

		unixName = (delegate* unmanaged[Cdecl]<char*, byte*>)toUnix;
		char* table;
		fixed ( byte* name = "/proc/self/mountinfo\0"u8 )
			table = ((delegate* unmanaged[Cdecl]<byte*, char*>)toDos)( name );
		if ( table is null )
		{
			why = "Wine has no name for /proc/self/mountinfo";
			return null;
		}
		mountTable = new string( table );
		HeapFree( GetProcessHeap(), 0, table );
		if ( !File.Exists( mountTable ) )
		{
			why = "there is no /proc/self/mountinfo to tell the filesystems apart (not Linux)";
			return null;
		}

		// Measured through Proton, off and on in turn: with the project on NTFS behind FUSE the
		// editor opens a quarter sooner (121 to 90 s), on ext4 a second sooner (45.7 to 45.1 s,
		// the project's load 21.8 to 19.6 s). A missing file costs Wine 22 µs there, an answer 8.
		return new Wine();
	}

	sealed class Wine : Probes.Backend
	{
		internal override bool Windows => true;

		// Every listing is checked against the folder at its own path, whatever is above it.
		internal override bool WalksUnlisted => true;

		internal override bool Hook()
		{
			nint tier0, kernel;
			fixed ( char* name = "tier0.dll" )
				tier0 = GetModuleHandleW( name );
			if ( tier0 == 0 )
				return false;
			fixed ( char* name = "kernel32.dll" )
				kernel = GetModuleHandleW( name );

			var buffer = stackalloc char[1024];
			var loaded = new string( buffer, 0, (int)GetModuleFileNameW( tier0, buffer, 1024 ) );
			var own = System.IO.Path.Combine( AppContext.BaseDirectory, "bin", "win64", "tier0.dll" );
			if ( !string.Equals( System.IO.Path.GetFullPath( loaded ), System.IO.Path.GetFullPath( own ), StringComparison.OrdinalIgnoreCase ) )
				throw new InvalidOperationException( $"tier0.dll is loaded from {loaded}, not from the engine's bin/win64" );

			(string Name, nint Ours)[] wanted =
			[
				("GetFileAttributesExW", (nint)(delegate* unmanaged<char*, int, void*, int>)&AttributesEx),
				("GetFileAttributesW", (nint)(delegate* unmanaged<char*, uint>)&Attributes),
				("CreateFileW", (nint)(delegate* unmanaged<char*, uint, uint, void*, uint, uint, nint, nint>)&CreateW),
				("CreateFileA", (nint)(delegate* unmanaged<byte*, uint, uint, void*, uint, uint, nint, nint>)&CreateA),
				("FindFirstFileExW", (nint)(delegate* unmanaged<char*, int, void*, int, void*, uint, nint>)&FindFirst),
			];

			// Everything is checked before anything is written.
			var found = new List<Slot>();
			foreach ( var (name, entry) in Imports( (byte*)tier0, "KERNEL32.dll" ) )
			{
				// Pointers cannot be tuple members.
				var address = (nint*)entry;
				var index = Array.FindIndex( wanted, x => x.Name == name );
				if ( index < 0 )
					continue;
				nint real;
				fixed ( byte* ansi = System.Text.Encoding.ASCII.GetBytes( name + "\0" ) )
					real = GetProcAddress( kernel, ansi );
				if ( real == 0 || *address != real )
					throw new InvalidOperationException( $"tier0.dll's import of {name} is not kernel32's own: something else changed it" );
				found.Add( new Slot( address, real, wanted[index].Ours ) );
				switch ( index )
				{
					case 0: realAttributesEx = (delegate* unmanaged<char*, int, void*, int>)real; break;
					case 1: realAttributes = (delegate* unmanaged<char*, uint>)real; break;
					case 2: realCreateW = (delegate* unmanaged<char*, uint, uint, void*, uint, uint, nint, nint>)real; break;
					case 3: realCreateA = (delegate* unmanaged<byte*, uint, uint, void*, uint, uint, nint, nint>)real; break;
					case 4: realFindFirst = (delegate* unmanaged<char*, int, void*, int, void*, uint, nint>)real; break;
				}
			}
			if ( found.Count == 0 )
				throw new InvalidOperationException( "tier0.dll imports none of kernel32's file checks by name" );

			foreach ( var slot in found )
			{
				Write( slot.Address, slot.Ours );
				slots.Add( slot );
			}
			return true;
		}

		internal override void Unhook()
		{
			foreach ( var slot in slots )
			{
				// Someone else's value stays; ours goes back to what was there.
				if ( *slot.Address == slot.Ours )
					Write( slot.Address, slot.Original );
			}
			slots.Clear();
		}

		internal override Probes.Listing List( Probes.Node node, out Probes.Outcome outcome )
		{
			outcome = Probes.Outcome.Opaque;
			var folder = node.Path.Length == 2 ? node.Path + "\\" : node.Path;
			var path = GC.AllocateUninitializedArray<char>( folder.Length + 4, pinned: true );
			@"\??\".CopyTo( path );
			folder.CopyTo( path.AsSpan( 4 ) );
			if ( path.Length > 32000 )
				return null;

			var status = Query( path, out var written, out var changed, out var attributes );
			if ( status < 0 || (attributes & Directory) == 0 )
			{
				if ( status >= 0 || status is NameNotFound or NtPathNotFound or NotADirectory )
					outcome = Probes.Outcome.Missing;
				return null;
			}

			var unix = UnixName( folder );
			if ( unix is null || !Probes.Stamped( unix, mountTable ) )
				return null;

			var now = DateTime.UtcNow.ToFileTimeUtc();
			if ( written > now - Settled || changed > now - Settled )
			{
				outcome = Probes.Outcome.Later;
				return null;
			}

			var names = Probes.Names( folder, MaxEntries, out var twice, out outcome );
			if ( names is null )
				return null;

			// Unchanged while it was read, or the names may be from two different moments.
			if ( Query( path, out var written2, out var changed2, out _ ) < 0 || written2 != written || changed2 != changed )
			{
				outcome = Probes.Outcome.Later;
				return null;
			}

			var listing = new Stamped( names, twice, path, written, changed );
			Volatile.Write( ref node.Listing, listing );
			return listing;
		}

		internal override bool Current( Probes.Listing listing )
		{
			var stamped = (Stamped)listing;
			return Query( stamped.Path, out var written, out var changed, out var attributes ) >= 0
				&& (attributes & Directory) != 0 && written == stamped.Written && changed == stamped.Changed;
		}

		// For the trace. The engine's other libraries were hooked the same way once, through
		// Proton: not one more check came through them, they all ask tier0.
		internal override string Describe() =>
			$"through GetFileAttributesExW {Calls[0]}, GetFileAttributesW {Calls[1]}, CreateFileW {Calls[2]}, CreateFileA {Calls[3]}, FindFirstFileExW {Calls[4]}";
	}

	static int Query( char[] path, out long written, out long changed, out uint attributes )
	{
		NetworkOpenInformation information = default;
		int status;
		fixed ( char* text = path )
		{
			var name = new UnicodeString { Length = (ushort)(path.Length * 2), MaximumLength = (ushort)(path.Length * 2), Buffer = text };
			// OBJ_CASE_INSENSITIVE, as every Win32 call asks.
			var attributesOf = new ObjectAttributes { Length = (uint)sizeof( ObjectAttributes ), ObjectName = &name, Attributes = 0x40 };
			status = NtQueryFullAttributesFile( &attributesOf, &information );
		}
		written = information.LastWriteTime;
		changed = information.ChangeTime;
		attributes = information.FileAttributes;
		return status;
	}

	/// <summary>
	/// The Linux path of a folder, with the drive's link in Wine's dosdevices followed: null when
	/// Wine has none or it is not a plain absolute path.
	/// </summary>
	static string UnixName( string folder )
	{
		byte* unix;
		fixed ( char* name = folder )
			unix = unixName( name );
		if ( unix is null )
			return null;
		var text = Marshal.PtrToStringUTF8( (nint)unix );
		HeapFree( GetProcessHeap(), 0, unix );
		if ( text is not { Length: > 0 } || text[0] != '/' || text.Contains( "/../", StringComparison.Ordinal ) )
			return null;
		text = text.TrimEnd( '/' );
		return text.Length == 0 ? "/" : text;
	}

	// The by-name imports from one DLL, each with the address of its entry in the import table.
	static List<(string Name, nint Address)> Imports( byte* image, string dll )
	{
		var result = new List<(string, nint)>();
		if ( *(ushort*)image != 0x5a4d )
			throw new InvalidOperationException( "tier0.dll is not a PE image" );
		var headers = image + *(int*)(image + 0x3c);
		if ( *(uint*)headers != 0x4550 || *(ushort*)(headers + 24) != 0x20b )
			throw new InvalidOperationException( "tier0.dll is not a 64-bit PE image" );
		var size = *(uint*)(headers + 24 + 56);
		var imports = *(uint*)(headers + 24 + 112 + 8);
		if ( imports == 0 || imports >= size )
			throw new InvalidOperationException( "tier0.dll has no import table" );

		for ( var descriptor = image + imports; descriptor + 20 <= image + size; descriptor += 20 )
		{
			var lookup = *(uint*)descriptor;
			var name = *(uint*)(descriptor + 12);
			var table = *(uint*)(descriptor + 16);
			if ( name == 0 && table == 0 )
				break;
			if ( name >= size || table >= size || lookup == 0 || lookup >= size
				|| !string.Equals( Marshal.PtrToStringAnsi( (nint)(image + name) ), dll, StringComparison.OrdinalIgnoreCase ) )
				continue;

			for ( var i = 0u; lookup + i * 8 + 8 <= size && table + i * 8 + 8 <= size; i++ )
			{
				var entry = *(ulong*)(image + lookup + i * 8);
				if ( entry == 0 )
					break;
				// By ordinal: no name to know it by.
				if ( entry >> 63 != 0 || entry + 2 >= size )
					continue;
				result.Add( (Marshal.PtrToStringAnsi( (nint)(image + entry + 2) ), (nint)(image + table + i * 8)) );
			}
		}
		return result;
	}

	static void Write( nint* address, nint value )
	{
		uint old;
		if ( VirtualProtect( address, 8, ReadWrite, &old ) == 0 )
			throw new IOException( $"tier0.dll's import table could not be opened for writing ({Marshal.GetLastPInvokeError()})" );
		Volatile.Write( ref *address, value );
		VirtualProtect( address, 8, old, &old );
	}

	[ThreadStatic] static long askedAt, lookTicks;

	/// <summary>
	/// What the patch knows about a path kernel32 was asked for.
	/// </summary>
	static Probes.Answer Look( ReadOnlySpan<char> path, int import, out Probes.Node pending )
	{
		pending = null;
		if ( !Probes.Active )
			return Probes.Answer.Ask;
		try
		{
			Interlocked.Increment( ref Calls[import] );
			var started = Probes.Check ? System.Diagnostics.Stopwatch.GetTimestamp() : 0;
			var answer = Probes.Find( path, out pending );
			Interlocked.Increment( ref answer == Probes.Answer.Ask ? ref Probes.Asked : ref Probes.Answered );
			if ( answer != Probes.Answer.Ask )
			{
				pending = null;
				if ( Probes.Check )
				{
					// The system is asked next, for the same answer: both are timed.
					askedAt = System.Diagnostics.Stopwatch.GetTimestamp();
					lookTicks = askedAt - started;
				}
			}
			else if ( Probes.Trace )
			{
				askedAt = System.Diagnostics.Stopwatch.GetTimestamp();
			}
			return answer;
		}
		catch ( Exception e )
		{
			pending = null;
			Probes.Fail( e );
			return Probes.Answer.Ask;
		}
	}

	static ReadOnlySpan<char> Text( char* path )
	{
		if ( path is null )
			return default;
		var length = 0;
		while ( length <= Probes.MaxPath && path[length] != 0 )
			length++;
		return new ReadOnlySpan<char>( path, length );
	}

	// After kernel32 answered: a miss counts towards listing the folder; with the check on, an
	// answer the patch would have given is compared with kernel32's, error code and all.
	static void After( ReadOnlySpan<char> path, bool found, Probes.Answer answer, Probes.Node pending )
	{
		var error = Marshal.GetLastSystemError();
		if ( answer != Probes.Answer.Ask && Probes.Check )
			Probes.Timed( lookTicks, System.Diagnostics.Stopwatch.GetTimestamp() - askedAt );
		try
		{
			if ( answer != Probes.Answer.Ask )
			{
				if ( found || error != (answer == Probes.Answer.NoFile ? FileNotFound : PathNotFound) )
					Probes.Mismatch( $"{path} (the system: {(found ? "found" : $"error {error}")})", answer );
			}
			else if ( !found && error is FileNotFound or PathNotFound )
			{
				if ( Probes.Trace )
					Probes.Unanswered( path, System.Diagnostics.Stopwatch.GetTimestamp() - askedAt );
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

	static int Code( Probes.Answer answer ) => answer == Probes.Answer.NoFile ? FileNotFound : PathNotFound;

	[UnmanagedCallersOnly]
	static int AttributesEx( char* path, int level, void* data )
	{
		var before = Marshal.GetLastSystemError();
		var text = Text( path );
		var answer = Look( text, 0, out var pending );
		if ( answer != Probes.Answer.Ask && !Probes.Check )
		{
			Marshal.SetLastSystemError( Code( answer ) );
			return 0;
		}
		Marshal.SetLastSystemError( before );
		var result = realAttributesEx( path, level, data );
		if ( pending is not null || answer != Probes.Answer.Ask || Probes.Trace )
			After( text, result != 0, answer, pending );
		return result;
	}

	[UnmanagedCallersOnly]
	static uint Attributes( char* path )
	{
		var before = Marshal.GetLastSystemError();
		var text = Text( path );
		var answer = Look( text, 1, out var pending );
		if ( answer != Probes.Answer.Ask && !Probes.Check )
		{
			Marshal.SetLastSystemError( Code( answer ) );
			return uint.MaxValue;
		}
		Marshal.SetLastSystemError( before );
		var result = realAttributes( path );
		if ( pending is not null || answer != Probes.Answer.Ask || Probes.Trace )
			After( text, result != uint.MaxValue, answer, pending );
		return result;
	}

	[UnmanagedCallersOnly]
	static nint CreateW( char* path, uint access, uint share, void* security, uint disposition, uint flags, nint template )
	{
		// Only opening what is already there fails for a missing file and changes nothing.
		if ( disposition != OpenExisting )
			return realCreateW( path, access, share, security, disposition, flags, template );
		var before = Marshal.GetLastSystemError();
		var text = Text( path );
		var answer = Look( text, 2, out var pending );
		if ( answer != Probes.Answer.Ask && !Probes.Check )
		{
			Marshal.SetLastSystemError( Code( answer ) );
			return -1;
		}
		Marshal.SetLastSystemError( before );
		var result = realCreateW( path, access, share, security, disposition, flags, template );
		if ( pending is not null || answer != Probes.Answer.Ask || Probes.Trace )
			After( text, result != -1, answer, pending );
		return result;
	}

	[UnmanagedCallersOnly]
	static nint CreateA( byte* path, uint access, uint share, void* security, uint disposition, uint flags, nint template )
	{
		if ( disposition != OpenExisting || path is null )
			return realCreateA( path, access, share, security, disposition, flags, template );
		var before = Marshal.GetLastSystemError();

		// Plain ASCII reads the same in every code page; anything else is left to kernel32.
		Span<char> wide = stackalloc char[Probes.MaxPath];
		var length = 0;
		while ( length < Probes.MaxPath && path[length] is not 0 and <= 0x7e )
		{
			wide[length] = (char)path[length];
			length++;
		}
		ReadOnlySpan<char> text = length < Probes.MaxPath && path[length] == 0 ? wide[..length] : default;

		var answer = Look( text, 3, out var pending );
		if ( answer != Probes.Answer.Ask && !Probes.Check )
		{
			Marshal.SetLastSystemError( Code( answer ) );
			return -1;
		}
		Marshal.SetLastSystemError( before );
		var result = realCreateA( path, access, share, security, disposition, flags, template );
		if ( pending is not null || answer != Probes.Answer.Ask || Probes.Trace )
			After( text, result != -1, answer, pending );
		return result;
	}

	[UnmanagedCallersOnly]
	static nint FindFirst( char* path, int level, void* data, int search, void* filter, uint flags )
	{
		var before = Marshal.GetLastSystemError();
		var text = Text( path );

		// "folder\*.ext": nothing is found without the folder, whatever the pattern.
		var answer = Probes.Answer.Ask;
		Probes.Node pending = null;
		var slash = text.LastIndexOfAny( '\\', '/' );
		if ( slash > 2 && text[(slash + 1)..].IndexOfAny( '*', '?' ) >= 0 )
		{
			if ( Look( text[..slash], 4, out _ ) != Probes.Answer.Ask )
				answer = Probes.Answer.NoPath;
		}
		else
		{
			answer = Look( text, 4, out pending );
		}

		if ( answer != Probes.Answer.Ask && !Probes.Check )
		{
			Marshal.SetLastSystemError( Code( answer ) );
			return -1;
		}
		Marshal.SetLastSystemError( before );
		var result = realFindFirst( path, level, data, search, filter, flags );
		if ( pending is not null || answer != Probes.Answer.Ask || Probes.Trace )
			After( text, result != -1, answer, pending );
		return result;
	}
}
