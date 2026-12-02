using System.Reflection;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// Outside Windows only: what lets the editor start at all with a detour in place.
///
/// s&amp;box compiles every method of its engine assemblies on worker threads as they load
/// (Sandbox.ReflectionUtility.PreJITAsync) and catches the exception from the few that cannot
/// compile there - a P/Invoke into ucrtbase.dll, which only Windows has. Any MonoMod detour
/// puts MonoMod's JIT hook between the runtime and the JIT, and on Linux and macOS .NET 10
/// cannot carry an exception thrown inside the JIT back across that hook: the process aborts
/// ("Unhandled exception. System.DllNotFoundException ... ucrtbase.dll") a second after it
/// starts. So there methods compile when they are first called, as .NET does by default, and
/// this stays on even when TOOLGUN_SPEED_OFF names it. On Windows the exception crosses the
/// hook and PreJIT runs as shipped.
/// </summary>
internal static class PreJit
{
	const string Patch = "prejit";

	// Kept so the detour lives as long as the program.
	static Detour hook;
	static int skipped;

	internal static void Install( Assembly reflection )
	{
		if ( OperatingSystem.IsWindows() )
			return;
		if ( !Speedup.Enabled( Patch ) )
			Log.Write( $"speed: {Patch} stays on outside Windows: with it off the editor aborts in PreJIT" );

		var method = reflection.GetType( "Sandbox.ReflectionUtility" )?.GetMethod( "PreJITAsync", Speedup.Statics, [typeof( Assembly )] );
		if ( method is null || method.ReturnType != typeof( Task ) )
		{
			Speedup.Skipped( Patch, "ReflectionUtility.PreJITAsync(Assembly)" );
			return;
		}

		hook = Detours.On( method, Skip );
		Log.Write( $"speed: {Patch} installed" );
	}

	static Task Skip( Func<Assembly, Task> orig, Assembly assembly )
	{
		if ( Interlocked.Increment( ref skipped ) == 1 )
			Log.Write( $"speed: {Patch}: methods compile on first call from here on (first asked for {assembly.GetName().Name})" );
		return Task.CompletedTask;
	}
}
