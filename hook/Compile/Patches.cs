using System.Reflection;

namespace Toolgun.Hook.Compile;

/// <summary>
/// What every compile patch shares: how targets are looked up, the switch that keeps a patch
/// from being installed (TOOLGUN_SPEED_OFF=name1,name2 or all, the same variable the startup
/// patches read), and the two log lines for a patch that left s&amp;box as shipped.
/// </summary>
internal static class Patches
{
	internal const BindingFlags Statics = BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly;
	internal const BindingFlags Instance = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly;

	static readonly HashSet<string> off = ReadOff();

	/// <summary>
	/// Whether a patch may be installed: not named in TOOLGUN_SPEED_OFF.
	/// </summary>
	internal static bool Enabled( string patch ) => !off.Contains( "all" ) && !off.Contains( patch );

	/// <summary>
	/// Logs once that a patch found no target, so s&amp;box runs as shipped there.
	/// </summary>
	internal static void Skipped( string patch, string missing )
	{
		Log.Write( $"compile: {patch} skipped, s&box runs as shipped: {missing} is gone or has changed" );
	}

	/// <summary>
	/// Logs a patch that threw while running. The caller switches itself off and runs the original.
	/// </summary>
	internal static void Failed( string patch, Exception e )
	{
		Log.Write( $"compile: {patch} failed and is now off, s&box runs as shipped: {e}" );
	}

	static HashSet<string> ReadOff()
	{
		var set = new HashSet<string>( StringComparer.OrdinalIgnoreCase );
		var value = Environment.GetEnvironmentVariable( "TOOLGUN_SPEED_OFF" );
		if ( string.IsNullOrWhiteSpace( value ) )
			return set;
		foreach ( var name in value.Split( [',', ';', ' '], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries ) )
			set.Add( name );
		return set;
	}
}
