using System.Diagnostics;
using System.Runtime;
using System.Runtime.Loader;

namespace Toolgun.Hook.Speed;

/// <summary>
/// Writes the editor's memory to the log: resident and peak working set, private bytes, and
/// what the .NET heap holds, when the editor window shows and again once it has settled.
/// </summary>
internal static class Memory
{
	// Kept so the timers are not collected before they fire.
	static readonly List<Timer> timers = new();

	internal static void Snapshot( string when )
	{
		try
		{
			long rss, peak, priv;
			if ( !ReadProc( out rss, out peak, out priv ) )
			{
				using var process = Process.GetCurrentProcess();
				rss = process.WorkingSet64;
				peak = process.PeakWorkingSet64;
				priv = process.PrivateMemorySize64;
			}

			var gc = GC.GetGCMemoryInfo();
			var contexts = 0;
			foreach ( var _ in AssemblyLoadContext.All )
				contexts++;

			Log.Write( $"speed: memory {when}: working set {Mb( rss )} MB, peak {Mb( peak )} MB, private {Mb( priv )} MB; " +
				$".NET heap {Mb( gc.HeapSizeBytes )} MB, committed {Mb( gc.TotalCommittedBytes )} MB, fragmented {Mb( gc.FragmentedBytes )} MB, " +
				$"collections {GC.CollectionCount( 0 )}/{GC.CollectionCount( 1 )}/{GC.CollectionCount( 2 )} pausing {(long)GC.GetTotalPauseDuration().TotalMilliseconds} ms, " +
				$"allocated {Mb( GC.GetTotalAllocatedBytes() )} MB, server GC {GCSettings.IsServerGC}, {GCSettings.LatencyMode}; " +
				$"assemblies {AppDomain.CurrentDomain.GetAssemblies().Length}, load contexts {contexts}; " +
				$"JIT {JitInfo.GetCompiledMethodCount()} methods in {(long)JitInfo.GetCompilationTime().TotalMilliseconds} ms, " +
				$"{(long)JitInfo.GetCompilationTime( currentThread: true ).TotalMilliseconds} ms of it on this thread, {JitInfo.GetCompiledILBytes() >> 10} KB of IL; at {Speedup.SinceStart} ms" );
		}
		catch ( Exception e )
		{
			Log.Write( $"speed: memory could not be read: {e.Message}" );
		}
	}

	/// <summary>
	/// The editor keeps loading after its window shows; these are the settled numbers.
	/// </summary>
	internal static void SnapshotLater()
	{
		foreach ( var seconds in (int[])[15, 45] )
		{
			lock ( timers )
				timers.Add( new Timer( _ => Snapshot( $"{seconds} s after the editor window" ), null, seconds * 1000, Timeout.Infinite ) );
		}
	}

	/// <summary>
	/// How much of the editor the kernel has put in swap (Linux; 0 elsewhere).
	/// </summary>
	internal static long Swapped()
	{
		if ( !OperatingSystem.IsLinux() || !File.Exists( "/proc/self/status" ) )
			return 0;
		foreach ( var line in File.ReadLines( "/proc/self/status" ) )
		{
			if ( line.StartsWith( "VmSwap:", StringComparison.Ordinal ) )
				return Kb( line );
		}
		return 0;
	}

	static long Mb( long bytes ) => bytes >> 20;

	// Linux: the kernel's own numbers. Private is anonymous memory plus what is swapped out.
	static bool ReadProc( out long rss, out long peak, out long priv )
	{
		rss = peak = priv = 0;
		if ( !OperatingSystem.IsLinux() || !File.Exists( "/proc/self/status" ) )
			return false;

		foreach ( var line in File.ReadLines( "/proc/self/status" ) )
		{
			if ( line.StartsWith( "VmRSS:", StringComparison.Ordinal ) ) rss = Kb( line );
			else if ( line.StartsWith( "VmHWM:", StringComparison.Ordinal ) ) peak = Kb( line );
			else if ( line.StartsWith( "RssAnon:", StringComparison.Ordinal ) || line.StartsWith( "VmSwap:", StringComparison.Ordinal ) ) priv += Kb( line );
		}
		return rss > 0;
	}

	static long Kb( string line )
	{
		long value = 0;
		foreach ( var c in line )
		{
			if ( c is >= '0' and <= '9' )
				value = value * 10 + (c - '0');
		}
		return value << 10;
	}
}
