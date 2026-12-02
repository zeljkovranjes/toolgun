using System.Diagnostics;
using System.Reflection;
using System.Runtime;
using System.Runtime.InteropServices;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// Opening a project leaves a lot behind that nothing uses any more: what the loaders read
/// and threw away. .NET and the C allocator keep that memory for later instead of giving it
/// back. Once, four seconds after the editor window shows, this patch asks both to give it
/// back: one compacting collection of the whole .NET heap, and on Linux glibc's malloc_trim.
/// The editor stops while the collection runs.
/// </summary>
internal static class Trim
{
	const string Patch = "trim";
	const int AfterWindowMs = 4000;

	// Kept so the detour lives as long as the program, and the timer until it has fired.
	static Detour hook;
	static Timer timer;

	[DllImport( "libc", EntryPoint = "malloc_trim" )]
	static extern int MallocTrim( nuint pad );

	internal static void Install( Assembly tools )
	{
		var startup = tools.GetType( "Editor.EditorMainWindow" )?.GetMethod( "Startup", Speedup.Instance, Type.EmptyTypes );
		if ( startup is null )
		{
			Speedup.Skipped( Patch, "EditorMainWindow.Startup()" );
			return;
		}

		hook = Detours.On( startup, AfterStartup );
		Log.Write( $"speed: {Patch} installed" );
	}

	static void AfterStartup( Action<object> orig, object window )
	{
		orig( window );
		timer ??= new Timer( _ => Run(), null, AfterWindowMs, Timeout.Infinite );
	}

	static void Run()
	{
		try
		{
			Memory.Snapshot( "before trim" );
			var clock = Stopwatch.StartNew();

			// A background collection had given nothing back fifteen seconds later (measured), so this
			// is the one that stops the editor while it runs: 0.7 s on a small project's heap.
			GCSettings.LargeObjectHeapCompactionMode = GCLargeObjectHeapCompactionMode.CompactOnce;
			GC.Collect( GC.MaxGeneration, GCCollectionMode.Aggressive, blocking: true, compacting: true );
			var collected = clock.ElapsedMilliseconds;

			if ( OperatingSystem.IsLinux() )
				MallocTrim( 0 );

			Log.Write( $"speed: {Patch}: collection {collected} ms, allocator {clock.ElapsedMilliseconds - collected} ms" );
			Memory.Snapshot( "after trim" );
		}
		catch ( Exception e )
		{
			Speedup.Failed( Patch, e );
		}
	}
}
