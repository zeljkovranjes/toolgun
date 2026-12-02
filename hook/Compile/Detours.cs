using System.Reflection;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Compile;

/// <summary>
/// Makes a detour so that one MonoMod cannot apply costs nothing but that patch. A Hook whose
/// constructor fails while applying (a method MonoMod cannot copy, such as one with function
/// pointers) is left half made, and its finalizer then throws on the finalizer thread, which
/// ends the editor. Here the detour is made unapplied and applied in a second step, and one
/// that does not apply is never finalized.
/// </summary>
internal static class Detours
{
	internal static Detour On( MethodBase source, Delegate target ) => Apply( new Detour( source, target, false ) );

	internal static Detour On( MethodBase source, MethodInfo target ) => Apply( new Detour( source, target, false ) );

	static Detour Apply( Detour detour )
	{
		try
		{
			detour.Apply();
			return detour;
		}
		catch
		{
			GC.SuppressFinalize( detour );
			throw;
		}
	}
}
