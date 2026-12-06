using System.Diagnostics;
using System.Reflection;
using System.Runtime.CompilerServices;

namespace Toolgun.Hook.Speed;

/// <summary>
/// The patches that make the editor start faster and use less memory. Each one has a name,
/// finds what it changes by name and signature when that assembly loads, and leaves s&amp;box as
/// shipped when the target is gone or has another shape. A patch that throws while running is
/// switched off and the original runs from then on. TOOLGUN_SPEED_OFF=name1,name2 (or all)
/// keeps patches from being installed at all. all leaves timing on, which changes nothing and
/// writes the TOTAL a run with the patches off is compared by; naming timing turns it off too.
/// </summary>
internal static class Speedup
{
	internal const BindingFlags Statics = BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly;
	internal const BindingFlags Instance = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly;

	static readonly HashSet<string> off = ReadOff();
	static readonly HashSet<string> seen = new();
	static readonly bool isEditor = IsEditor();
	static readonly long processStartTicks = ProcessStart();

	/// <summary>
	/// Milliseconds since the process started, which is when the user started waiting.
	/// </summary>
	internal static long SinceStart => (DateTime.UtcNow.Ticks - processStartTicks) / TimeSpan.TicksPerMillisecond;

	/// <summary>
	/// Called for every assembly as it loads; only s&amp;box's own assemblies have patches.
	/// </summary>
	internal static void Loaded( Assembly assembly, string name )
	{
		if ( name is null || !name.StartsWith( "Sandbox.", StringComparison.Ordinal ) )
			return;
		if ( name is not ("Sandbox.Engine" or "Sandbox.Tools" or "Sandbox.Compiling" or "Sandbox.Reflection" or "Sandbox.Filesystem" or "Sandbox.Mounting") )
			return;
		if ( !isEditor )
			return;

		bool first;
		lock ( seen )
		{
			if ( !seen.Add( name ) )
				return;
			first = seen.Count == 1;
		}

		if ( first )
			Trace.StartIfAsked();

		try
		{
			Apply( assembly, name );
		}
		catch ( Exception e )
		{
			Log.Write( $"speed: patches for {name} were not made: {e}" );
		}
	}

	// MonoMod is only resolved in here and below, once s&box has set up where its assemblies load from.
	[MethodImpl( MethodImplOptions.NoInlining )]
	static void Apply( Assembly assembly, string name )
	{
		switch ( name )
		{
			case "Sandbox.Reflection":
				// Decides for itself whether it is off: outside Windows the editor cannot start without it.
				PreJit.Install( assembly );
				break;
			case "Sandbox.Filesystem":
				Install( "casing", () => Casing.Install( assembly ) );
				Install( "exists", () => Exists.InstallFilesystem( assembly ) );
				break;
			case "Sandbox.Mounting":
				Install( "mounts", () => Mounts.InstallMounting( assembly ) );
				break;
			case "Sandbox.Compiling":
				Install( "refcache", () => RefCache.Install( assembly ) );
				Install( "codecache", () => CodeCache.Install( assembly ) );
				break;
			case "Sandbox.Engine":
				Install( "timing", () => Timing.InstallEngine( assembly ) );
				Install( "stamps", () => Stamps.Install( assembly ) );
				Install( "inventory", () => Inventory.Install( assembly ) );
				Install( "exists", () => Exists.InstallEngine( assembly ) );
				Install( "mounts", () => Mounts.InstallEngine( assembly ) );
				Install( "probes", () => Probes.InstallEngine( assembly ) );
				Install( "mcp", () => McpEarly.Install( assembly ) );
				Install( "reload", () => Reload.Install( assembly ) );
				break;
			case "Sandbox.Tools":
				Install( "timing", () => Timing.InstallTools( assembly ) );
				Install( "trim", () => Trim.Install( assembly ) );
				Mounts.Watch( assembly );
				Install( "probes", () => Probes.InstallTools( assembly ) );
				break;
		}
	}

	/// <summary>
	/// Whether a patch may be installed: not named in TOOLGUN_SPEED_OFF, nor covered by all
	/// (every patch but timing).
	/// </summary>
	internal static bool Enabled( string patch ) => !off.Contains( patch ) && (patch == "timing" || !off.Contains( "all" ));

	static void Install( string patch, Action install )
	{
		if ( !Enabled( patch ) )
		{
			Log.Write( $"speed: {patch} is off (TOOLGUN_SPEED_OFF)" );
			return;
		}

		try
		{
			install();
		}
		catch ( Exception e )
		{
			Log.Write( $"speed: {patch} not installed, s&box runs as shipped: {e}" );
		}
	}

	/// <summary>
	/// Logs once that a patch found no target, so s&amp;box runs as shipped there.
	/// </summary>
	internal static void Skipped( string patch, string missing )
	{
		Log.Write( $"speed: {patch} skipped, s&box runs as shipped: {missing} is gone or has changed" );
	}

	/// <summary>
	/// Logs a patch that threw while running. The caller switches itself off and runs the original.
	/// </summary>
	internal static void Failed( string patch, Exception e )
	{
		Log.Write( $"speed: {patch} failed and is now off, s&box runs as shipped: {e}" );
	}

	// The patches are for the editor (sbox-dev); the game and s&box's other programs run as shipped.
	static bool IsEditor()
	{
		try
		{
			// The program's own assembly, whatever the file that started it is called.
			if ( Assembly.GetEntryAssembly()?.GetName().Name is { } entry )
				return entry.Equals( "sbox-dev", StringComparison.OrdinalIgnoreCase );

			using var process = Process.GetCurrentProcess();
			return process.ProcessName.StartsWith( "sbox-dev", StringComparison.OrdinalIgnoreCase );
		}
		catch
		{
			return false;
		}
	}

	/// <summary>
	/// The folder of the hook's log, where the switches for launches whose environment cannot be
	/// set (Steam under Proton) are read from.
	/// </summary>
	internal static string Folder => Path.GetDirectoryName( Environment.GetEnvironmentVariable( "TOOLGUN_HOOK_LOG" )
		?? Path.Combine( Path.GetDirectoryName( typeof( Speedup ).Assembly.Location ) ?? ".", "hook.log" ) ) ?? ".";

	// TOOLGUN_SPEED_OFF, plus the names in a file speed-off beside the log.
	static HashSet<string> ReadOff()
	{
		var set = new HashSet<string>( StringComparer.OrdinalIgnoreCase );
		var value = Environment.GetEnvironmentVariable( "TOOLGUN_SPEED_OFF" ) ?? "";
		try
		{
			var file = Path.Combine( Folder, "speed-off" );
			if ( File.Exists( file ) )
				value += "," + File.ReadAllText( file );
		}
		catch ( IOException )
		{
		}
		foreach ( var name in value.Split( [',', ';', ' ', '\n', '\r'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries ) )
			set.Add( name );
		return set;
	}

	static long ProcessStart()
	{
		try
		{
			using var process = Process.GetCurrentProcess();
			return process.StartTime.ToUniversalTime().Ticks;
		}
		catch
		{
			return DateTime.UtcNow.Ticks;
		}
	}
}
