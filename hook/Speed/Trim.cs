using System.Diagnostics;
using System.Reflection;
using System.Runtime;
using System.Runtime.InteropServices;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// Opening a project leaves a lot behind that nothing uses any more: what the loaders read
/// and threw away. .NET and the C allocator keep that memory for later instead of giving it
/// back. Once, just before the editor window shows, this patch asks both to give it back:
/// one compacting collection of the whole .NET heap, and on Linux glibc's malloc_trim. The
/// collection stops the program while it runs, so it runs while the loading window is still
/// up: the user is waiting then anyway, and the editor never stutters under their hands.
///
/// When part of the editor is in swap already, the machine is short of memory, and that
/// collection would read all of it back at once: on picasso with 8 GB for the editor, 3 GB in
/// ten seconds on eleven collector threads, with the editor's memory stalled. It is left out
/// then.
/// </summary>
internal static class Trim
{
	const string Patch = "trim";

	// Kept so the detour lives as long as the program.
	static Detour hook;
	static bool done;

	// Swap below this is the odd idle page any machine with swap gives up.
	const long SwappedLimit = 256L << 20;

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

		hook = Detours.On( startup, BeforeStartup );
		Log.Write( $"speed: {Patch} installed" );
	}

	static void BeforeStartup( Action<object> orig, object window )
	{
		if ( !done )
		{
			done = true;
			var swapped = Memory.Swapped();
			if ( swapped >= SwappedLimit )
				Log.Write( $"speed: {Patch} left out: {swapped >> 20} MB of the editor is in swap, and the collection would read it all back" );
			else
				Run();
		}
		orig( window );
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
