using System.Diagnostics;
using System.Reflection;
using System.Text;

namespace Toolgun.Hook;

/// <summary>
/// What the code compiled in the editor (Live/Source) takes from the hook: its log, detours,
/// and the toolgun programs, run for this editor's project and install.
/// </summary>
public static class Api
{
	// Kept so the detours live as long as the program.
	static readonly List<IDisposable> detours = new();

	/// <summary>A line in toolgun's hook log.</summary>
	public static void Log( string message ) => Hook.Log.Write( message );

	/// <summary>Detours a method for the life of the program (see Detours).</summary>
	public static void Detour( MethodBase source, Delegate target )
	{
		var detour = Detours.On( source, target );
		lock ( detours )
			detours.Add( detour );
	}

	/// <summary>
	/// The toolgun command line: the one whose `toolgun run` started this editor (TOOLGUN_EXE),
	/// else toolgun on the PATH. Null when there is neither.
	/// </summary>
	public static string Toolgun
	{
		get
		{
			var name = OperatingSystem.IsWindows() ? "toolgun.exe" : "toolgun";
			if ( Environment.GetEnvironmentVariable( "TOOLGUN_EXE" ) is { Length: > 0 } given && File.Exists( given ) )
				return given;
			foreach ( var folder in (Environment.GetEnvironmentVariable( "PATH" ) ?? "").Split( Path.PathSeparator ) )
			{
				var path = folder.Length > 0 ? Path.Combine( folder, name ) : null;
				if ( path is not null && File.Exists( path ) )
					return path;
			}
			return null;
		}
	}

	/// <summary>toolgun's window, beside the command line.</summary>
	public static string Window => Toolgun is { } cli
		? Path.Combine( Path.GetDirectoryName( cli ), OperatingSystem.IsWindows() ? "toolgun-gui.exe" : "toolgun-gui" )
		: null;

	/// <summary>The s&amp;box install this editor runs from: the folder of sbox-dev.</summary>
	public static string Engine => Path.GetDirectoryName( Environment.ProcessPath );

	/// <summary>What ties a toolgun window to this editor: one window per editor process.</summary>
	public static string Session => $"sbox-{Environment.ProcessId}";

	/// <summary>
	/// Opens toolgun's window on this editor's project and install, or brings this editor's
	/// window to the front if it is open (toolgun-gui --session hands the request to it), with
	/// one tool's window open when tool names one (its key: retargeter, rigger, asset_check …).
	/// </summary>
	public static void OpenWindow( string project, string tool )
	{
		var gui = Window ?? throw new InvalidOperationException( "toolgun's window was not found: neither TOOLGUN_EXE (set by toolgun run) nor the PATH has toolgun" );
		if ( !File.Exists( gui ) )
			throw new InvalidOperationException( $"toolgun's window is not beside the command line: {gui} is not there" );
		var start = Start( gui );
		start.ArgumentList.Add( "--session" );
		start.ArgumentList.Add( Session );
		start.ArgumentList.Add( "--engine" );
		start.ArgumentList.Add( Engine );
		if ( !string.IsNullOrEmpty( project ) )
		{
			start.ArgumentList.Add( "--project" );
			start.ArgumentList.Add( project );
		}
		if ( !string.IsNullOrEmpty( tool ) )
		{
			start.ArgumentList.Add( "--tool" );
			start.ArgumentList.Add( tool );
		}
		using var process = Process.Start( start );
		Log( $"toolgun window asked for: {project} {tool}".TrimEnd() );
	}

	/// <summary>
	/// Runs the toolgun command line in folder and gives back its exit code and what it
	/// printed (stdout and stderr in order of arrival). One that runs past timeout is ended
	/// with its children.
	/// </summary>
	public static async Task<CliResult> Run( IReadOnlyList<string> arguments, string folder, TimeSpan timeout )
	{
		var cli = Toolgun ?? throw new InvalidOperationException( "the toolgun command line was not found: neither TOOLGUN_EXE (set by toolgun run) nor the PATH has it" );
		var start = Start( cli );
		foreach ( var argument in arguments )
			start.ArgumentList.Add( argument );
		start.WorkingDirectory = folder;
		start.RedirectStandardOutput = true;
		start.RedirectStandardError = true;
		start.StandardOutputEncoding = start.StandardErrorEncoding = Encoding.UTF8;

		var output = new StringBuilder();
		void Line( object _, DataReceivedEventArgs e )
		{
			if ( e.Data is null )
				return;
			lock ( output )
				output.AppendLine( e.Data );
		}

		var clock = Stopwatch.StartNew();
		using var process = new Process { StartInfo = start };
		process.OutputDataReceived += Line;
		process.ErrorDataReceived += Line;
		process.Start();
		process.BeginOutputReadLine();
		process.BeginErrorReadLine();
		using var cancel = new CancellationTokenSource( timeout );
		var timedOut = false;
		try
		{
			await process.WaitForExitAsync( cancel.Token ).ConfigureAwait( false );
		}
		catch ( OperationCanceledException )
		{
			timedOut = true;
			process.Kill( entireProcessTree: true );
			await process.WaitForExitAsync().ConfigureAwait( false );
		}
		// The readers' last lines arrive after the exit.
		process.WaitForExit();
		lock ( output )
			return new CliResult( process.ExitCode, output.ToString(), timedOut, clock.Elapsed );
	}

	// toolgun's programs start without the hook's .NET settings: what toolgun runs (s&box's
	// tools, a .NET reader) must not load the hook or take server GC from this editor.
	static ProcessStartInfo Start( string program )
	{
		var start = new ProcessStartInfo( program ) { UseShellExecute = false };
		foreach ( var name in start.Environment.Keys.ToArray() )
		{
			if ( name == "DOTNET_STARTUP_HOOKS" || name.StartsWith( "DOTNET_gc", StringComparison.OrdinalIgnoreCase ) )
				start.Environment.Remove( name );
		}
		return start;
	}
}

/// <summary>How a toolgun command ended and what it printed.</summary>
public sealed record CliResult( int ExitCode, string Output, bool TimedOut, TimeSpan Took );
