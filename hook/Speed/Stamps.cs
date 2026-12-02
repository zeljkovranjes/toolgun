using System.Reflection;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// To decide whether a built-in project's cached assembly is still good, s&amp;box lists every
/// code file of every project it ships (Sandbox.Project.EngineCode) - once per built-in
/// project, eight times in a row at startup, each a walk over the same folders. This patch
/// keeps the list for a few seconds, so the eight lookups share one walk. The list a compile
/// records for its own cache (TakeCacheFingerprints) is always taken fresh, and s&amp;box still
/// turns down a cached assembly older than any of its source files.
/// </summary>
internal static class Stamps
{
	const string Patch = "stamps";
	const long KeepMs = 3000;

	// Kept so the detours live as long as the program.
	static Detour codeHook, takeHook;

	static readonly object gate = new();
	static string kept;
	static long keptAt;

	internal static void Install( Assembly engine )
	{
		var project = engine.GetType( "Sandbox.Project" );
		var code = project?.GetMethod( "EngineCode", Speedup.Statics, Type.EmptyTypes );
		var take = project?.GetMethod( "TakeCacheFingerprints", Speedup.Statics, Type.EmptyTypes );
		if ( code is null || code.ReturnType != typeof( string ) || take is null || take.ReturnType != typeof( void ) )
		{
			Speedup.Skipped( Patch, "Project.EngineCode() or Project.TakeCacheFingerprints()" );
			return;
		}

		codeHook = Detours.On( code, Code );
		takeHook = Detours.On( take, Take );
		Log.Write( $"speed: {Patch} installed" );
	}

	static string Code( Func<string> orig )
	{
		lock ( gate )
		{
			var now = Environment.TickCount64;
			if ( kept is not null && now - keptAt < KeepMs )
				return kept;

			kept = orig();
			keptAt = Environment.TickCount64;
			return kept;
		}
	}

	// What a compile is about to read is recorded as it is now, never from an earlier walk.
	static void Take( Action orig )
	{
		lock ( gate )
			kept = null;
		orig();
		lock ( gate )
			kept = null;
	}
}
