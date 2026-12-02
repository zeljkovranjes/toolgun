using System.Collections.Concurrent;
using System.Reflection;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// The compiler asks Sandbox.FrameworkReferences.FindByName for each engine assembly a project
/// references (Sandbox.Engine, Sandbox.Tools, ...) and gets a new Roslyn reference every time:
/// the file read again, and its metadata bound again, per compiler and per build. This patch
/// hands every compiler the same reference for the same name, so the file is read once, Roslyn
/// shares what it knows about it between compilations, and a later hotload compile sees that
/// its references have not changed. The assemblies named are the ones this process has loaded
/// from disk, which cannot change while it runs.
/// </summary>
internal static class RefCache
{
	const string Patch = "refcache";

	// Kept so the detour lives as long as the program.
	static Detour hook;
	static readonly ConcurrentDictionary<string, object> references = new( StringComparer.OrdinalIgnoreCase );

	internal static void Install( Assembly compiling )
	{
		var method = compiling.GetType( "Sandbox.FrameworkReferences" )?.GetMethod( "FindByName", Speedup.Statics, [typeof( string )] );
		if ( method is null || method.ReturnType.FullName != "Microsoft.CodeAnalysis.PortableExecutableReference" )
		{
			Speedup.Skipped( Patch, "FrameworkReferences.FindByName(string)" );
			return;
		}

		hook = new Detour( method, Find );
		Log.Write( $"speed: {Patch} installed" );
	}

	// A name that cannot be found throws in the original, and is asked for again next time.
	static object Find( Func<string, object> orig, string name )
	{
		if ( name is null )
			return orig( name );
		if ( references.TryGetValue( name, out var found ) )
			return found;

		var reference = orig( name );
		return reference is null ? null : references.GetOrAdd( name, reference );
	}
}
