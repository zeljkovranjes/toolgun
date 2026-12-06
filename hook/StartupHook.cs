using System.Diagnostics;
using System.Reflection;
using System.Runtime.CompilerServices;
using Toolgun.Hook;

/// <summary>
/// .NET calls Initialize before the program's Main when DOTNET_STARTUP_HOOKS names this
/// assembly. Whatever goes wrong here is logged and swallowed: a hook that throws would
/// stop s&amp;box from starting, and s&amp;box must start as shipped instead.
/// </summary>
internal static class StartupHook
{
	public static void Initialize()
	{
		try
		{
			Hooks.Start();
		}
		catch ( Exception e )
		{
			Log.Write( $"the hook did not start: {e}" );
		}
	}
}

namespace Toolgun.Hook
{
	/// <summary>
	/// Waits for the assemblies it changes to load, then changes them. Each change looks
	/// for what it changes by name first and leaves the program as it is when that is gone.
	/// </summary>
	internal static class Hooks
	{
		static readonly HashSet<string> done = new();

		internal static void Start()
		{
			var process = Process.GetCurrentProcess();
			Log.Write( $"loaded into {process.ProcessName} ({Environment.ProcessId}), .NET {Environment.Version}" );

			AppDomain.CurrentDomain.AssemblyLoad += ( _, e ) => Loaded( e.LoadedAssembly );
			foreach ( var assembly in AppDomain.CurrentDomain.GetAssemblies() )
				Loaded( assembly );
		}

		static void Loaded( Assembly assembly )
		{
			var name = assembly.GetName().Name;
			Speed.Speedup.Loaded( assembly, name );
			Mac.Wine.Loaded( assembly, name );
			if ( name != "Sandbox.Tools" )
				return;

			lock ( done )
			{
				if ( !done.Add( name ) )
					return;
			}

			try
			{
				ApplyEditor( assembly );
			}
			catch ( Exception e )
			{
				Log.Write( $"the editor's changes were not made: {e}" );
			}
		}

		// MonoMod is only resolved here, once s&box has set up where its assemblies load from.
		[MethodImpl( MethodImplOptions.NoInlining )]
		static void ApplyEditor( Assembly tools )
		{
			Each( "loading window tab", () => SplashTab.Install( tools ) );
			Each( "toolgun button and MCP tools", () => Live.Extras.Install( tools ) );
			Each( "compile patches", () => Compile.Compiling.Install( tools ) );
		}

		// One patch that fails to install leaves the others in.
		static void Each( string name, Action install )
		{
			try
			{
				install();
			}
			catch ( Exception e )
			{
				Log.Write( $"{name} skipped: {e.Message}" );
			}
		}
	}

	/// <summary>
	/// toolgun's log, beside the hook: one line per event, with the time and the program.
	/// </summary>
	internal static class Log
	{
		const long Limit = 1 << 20;
		static readonly object gate = new();
		static string path;

		internal static void Write( string message )
		{
			try
			{
				lock ( gate )
				{
					path ??= Environment.GetEnvironmentVariable( "TOOLGUN_HOOK_LOG" )
						?? Path.Combine( Path.GetDirectoryName( typeof( Log ).Assembly.Location ) ?? ".", "hook.log" );

					// Start the log again rather than let it grow without end.
					if ( File.Exists( path ) && new FileInfo( path ).Length > Limit )
						File.Delete( path );

					var process = Process.GetCurrentProcess().ProcessName;
					File.AppendAllText( path, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss}  {process}  {message}{Environment.NewLine}" );
				}
			}
			catch
			{
				// Logging must never stop s&box.
			}
		}
	}
}
