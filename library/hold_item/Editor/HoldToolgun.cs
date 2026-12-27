using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading.Tasks;

namespace HoldItem;

/// <summary>Toolgun on this computer. It writes where it is each time it starts.</summary>
public static class HoldToolgun
{
	public const string Missing = "Toolgun was not found. Install it from sbox.chomnr.com/toolgun and open it once.";

	/// <summary>The program for the command line, or null.</summary>
	public static string Find()
	{
		var name = OperatingSystem.IsWindows() ? "toolgun.exe" : "toolgun";
		if ( Environment.GetEnvironmentVariable( "TOOLGUN" ) is { Length: > 0 } set && File.Exists( set ) )
			return set;
		foreach ( var settings in new[] { Environment.SpecialFolder.LocalApplicationData, Environment.SpecialFolder.ApplicationData } )
		{
			var written = Path.Combine( Environment.GetFolderPath( settings ), "toolgun", "location.txt" );
			if ( File.Exists( written ) && Path.Combine( File.ReadAllText( written ).Trim(), name ) is var path && File.Exists( path ) )
				return path;
		}
		return (Environment.GetEnvironmentVariable( "PATH" ) ?? "").Split( Path.PathSeparator )
			.Where( f => f.Length > 0 )
			.Select( f => Path.Combine( f, name ) )
			.FirstOrDefault( File.Exists );
	}

	/// <summary>The s&amp;box that is running, where the models come from.</summary>
	private static string Engine => Editor.FileSystem.Root.GetFullPath( "/" ).TrimEnd( '/', '\\' );

	/// <summary>Runs toolgun and returns why it failed, or null.</summary>
	public static async Task<string> Run( params string[] arguments )
	{
		if ( Find() is not { } program )
			return Missing;
		var start = new ProcessStartInfo( program ) { RedirectStandardError = true, RedirectStandardOutput = true, UseShellExecute = false, CreateNoWindow = true };
		foreach ( var a in arguments )
			start.ArgumentList.Add( a );
		start.Environment["FACEPUNCH_ENGINE"] = Engine;
		try
		{
			using var process = Process.Start( start );
			var output = process.StandardOutput.ReadToEndAsync();
			var error = process.StandardError.ReadToEndAsync();
			await process.WaitForExitAsync();
			await output;
			var text = (await error).Trim();
			if ( process.ExitCode == 0 )
				return null;
			var line = text.Split( '\n' ).FirstOrDefault()?.Trim() ?? "";
			if ( line.Contains( "unknown command" ) || line.Contains( "unknown option" ) || line.Contains( "hold needs item" ) )
				return "This Toolgun is too old for Hold item. Update Toolgun.";
			return line.StartsWith( "toolgun: " ) ? line["toolgun: ".Length..] : line.Length > 0 ? line : "Toolgun stopped without saying why.";
		}
		catch ( Exception e ) when ( e is System.ComponentModel.Win32Exception or InvalidOperationException or IOException )
		{
			return $"Toolgun could not start: {e.Message}";
		}
	}

	/// <summary>Opens a character's hold in Toolgun's window.</summary>
	public static string OpenWindow( string folder )
	{
		if ( Find() is not { } program )
			return Missing;
		var window = Path.Combine( Path.GetDirectoryName( program ), OperatingSystem.IsWindows() ? "toolgun-gui.exe" : "toolgun-gui" );
		if ( !File.Exists( window ) )
			return Missing;
		var start = new ProcessStartInfo( window ) { UseShellExecute = false };
		start.ArgumentList.Add( "--window" );
		start.ArgumentList.Add( "hold" );
		start.ArgumentList.Add( "--hold" );
		start.ArgumentList.Add( folder );
		start.ArgumentList.Add( "--engine" );
		start.ArgumentList.Add( Engine );
		try
		{
			Process.Start( start )?.Dispose();
			return null;
		}
		catch ( Exception e ) when ( e is System.ComponentModel.Win32Exception or InvalidOperationException )
		{
			return $"Toolgun could not start: {e.Message}";
		}
	}
}
