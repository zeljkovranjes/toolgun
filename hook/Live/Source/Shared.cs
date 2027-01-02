using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading.Tasks;
using Sandbox;
using Toolgun.Hook;

namespace Toolgun.Live;

/// <summary>
/// A tool's failure as the agent reads it: the message alone. MCP's registry adds a stack to
/// other exceptions, which says nothing about a command that failed.
/// </summary>
public sealed class ToolgunError( string message ) : Exception( message )
{
	public override string StackTrace => null;
}

/// <summary>
/// The toolgun command line, run on the editor's project with the editor's install.
/// </summary>
public static class Cli
{
	/// <summary>How long a command may run before it is ended.</summary>
	public static readonly TimeSpan Timeout = TimeSpan.FromMinutes( 30 );

	/// <summary>The open project's folder.</summary>
	public static string Project => Sandbox.Project.Current?.GetRootPath()
		?? throw new ToolgunError( "No project is open in the editor" );

	/// <summary>
	/// A path an agent gave: absolute, or relative to the project folder, its Assets or an
	/// install addon's Assets (models/citizen/citizen.vmdl). Kept as given when none has it,
	/// for toolgun to read. A relative one stays in the folder it is relative to.
	/// </summary>
	public static string Resolve( string path )
	{
		if ( string.IsNullOrWhiteSpace( path ) )
			return path;
		path = path.Trim();
		if ( Path.IsPathRooted( path ) )
			return path;
		var root = Project;
		var addons = Path.Combine( Api.Engine, "addons" );
		var folders = new[] { root, Path.Combine( root, "Assets" ) }
			.Concat( Directory.Exists( addons ) ? Directory.EnumerateDirectories( addons ).Select( x => Path.Combine( x, "Assets" ) ) : [] );
		foreach ( var folder in folders )
		{
			var full = Path.GetFullPath( Path.Combine( folder, path ) );
			if ( Within( folder, full ) && (File.Exists( full ) || Directory.Exists( full )) )
				return full;
		}
		Inside( path, root );
		return path;
	}

	static bool Within( string folder, string full )
	{
		var relative = Path.GetRelativePath( folder, full );
		return relative != ".." && !relative.StartsWith( "../", StringComparison.Ordinal ) && !relative.StartsWith( "..\\", StringComparison.Ordinal ) && !Path.IsPathRooted( relative );
	}

	/// <summary>
	/// A path in full, relative to a folder of the project unless it is absolute. Only an
	/// absolute one leads out of the project: what an agent writes elsewhere, it has to mean.
	/// </summary>
	public static string Inside( string path, string folder )
	{
		if ( Path.IsPathRooted( path ) )
			return path;
		var full = Path.GetFullPath( Path.Combine( folder, path ) );
		return Within( Project, full ) ? full : throw new ToolgunError( $"{path} leads out of the project: give the whole path if it is meant" );
	}

	// Flags an agent writes itself go to toolgun as they are, which takes them from the
	// project folder: none of their paths may lead out of it either.
	static void CheckPaths( IEnumerable<string> arguments )
	{
		foreach ( var argument in arguments )
		{
			var value = argument.StartsWith( "--", StringComparison.Ordinal ) ? argument[(argument.IndexOf( '=' ) + 1)..] : argument;
			foreach ( var part in value.Split( ',', '=' ) )
			{
				if ( part.Split( '/', '\\' ).Contains( ".." ) )
					Inside( part.Trim(), Project );
			}
		}
	}

	/// <summary>
	/// A file toolgun writes: absolute, or relative to the project's Assets (where s&box finds
	/// it) and then inside the project, with the extension it must have.
	/// </summary>
	public static string Output( string path, string extension )
	{
		if ( string.IsNullOrWhiteSpace( path ) )
			return null;
		path = path.Trim();
		if ( !path.EndsWith( extension, StringComparison.OrdinalIgnoreCase ) )
			path += extension;
		return Inside( path, Path.Combine( Project, "Assets" ) );
	}

	/// <summary>
	/// Extra flags as on a command line, split at spaces outside quotes.
	/// </summary>
	public static IEnumerable<string> Split( string flags )
	{
		if ( string.IsNullOrWhiteSpace( flags ) )
			yield break;
		var word = new StringBuilder();
		var quote = '\0';
		var any = false;
		foreach ( var c in flags )
		{
			if ( quote != '\0' )
			{
				if ( c == quote )
					quote = '\0';
				else
					word.Append( c );
			}
			else if ( c is '"' or '\'' )
			{
				quote = c;
				any = true;
			}
			else if ( char.IsWhiteSpace( c ) )
			{
				if ( any || word.Length > 0 )
					yield return word.ToString();
				word.Clear();
				any = false;
			}
			else
			{
				word.Append( c );
			}
		}
		if ( quote != '\0' )
			throw new ToolgunError( $"Unclosed quote in extra flags: {flags}" );
		if ( any || word.Length > 0 )
			yield return word.ToString();
	}

	/// <summary>
	/// Runs toolgun in the project folder; with engine, the editor's install is passed as
	/// --engine. Returns the command and what it printed; a command that fails (an exit code
	/// other than 0, or the timeout) is a ToolgunError with its output. What a command that
	/// writes put into the project's Assets is registered with the asset system and compiled,
	/// so the editor has it at once. findings says that exit 1 means the command found faults,
	/// which it lists, and not that it failed: these commands exit with 3 when they could not run.
	/// </summary>
	public static async Task<string> Run( IEnumerable<string> arguments, bool engine = true, bool writes = true, bool findings = false )
	{
		var args = arguments.Where( x => x is not null ).ToList();
		CheckPaths( args );
		if ( engine )
			args.AddRange( ["--engine", Api.Engine] );
		var assets = Path.Combine( Project, "Assets" );
		var started = DateTime.UtcNow.AddSeconds( -1 );
		var result = await Api.Run( args, Project, Timeout );
		var command = "toolgun " + string.Join( " ", args.Select( Quote ) );
		var output = Shorten( result.Output );
		if ( result.TimedOut )
			throw new ToolgunError( $"{command}\nstopped after {Timeout.TotalMinutes:0} minutes\n{output}" );
		// A check that found something has done its work: what it found is the answer.
		if ( result.ExitCode != 0 && !(findings && result.ExitCode == 1) )
			throw new ToolgunError( $"{command}\nexit {result.ExitCode}\n{output}" );
		var registered = writes ? await Register( assets, started ) : "";
		return $"{command}\nexit {result.ExitCode} after {result.Took.TotalSeconds:0.0} s{registered}\n{output}";
	}

	// s&box finds files written outside the editor only on its next scan: the ones toolgun
	// wrote are registered now, on the main thread, and compiled where they compile.
	static async Task<string> Register( string assets, DateTime since )
	{
		if ( !Directory.Exists( assets ) )
			return "";
		var written = Directory.EnumerateFiles( assets, "*", SearchOption.AllDirectories )
			.Where( x => !x.EndsWith( "_c", StringComparison.Ordinal ) && File.GetLastWriteTimeUtc( x ) >= since )
			.ToList();
		if ( written.Count == 0 )
			return "";
		await MainThread.Wait();
		var compiled = 0;
		var failed = new List<string>();
		foreach ( var file in written )
		{
			var asset = Editor.AssetSystem.RegisterFile( file );
			if ( asset is null || !asset.CanRecompile )
				continue;
			if ( asset.Compile( false ) )
				compiled++;
			else
				failed.Add( asset.Path );
		}
		return $"; {written.Count} files written in Assets, {compiled} compiled in the editor"
			+ (failed.Count > 0 ? $", {failed.Count} failed to compile: {string.Join( ", ", failed )} (read_console shows why)" : "");
	}

	static string Quote( string argument ) => argument.Length == 0 || argument.Any( char.IsWhiteSpace ) ? $"\"{argument}\"" : argument;

	// A usage error is followed by toolgun's whole help, which the tool's schema already says;
	// a long output keeps its end, where the result and the errors are.
	static string Shorten( string output )
	{
		const int Limit = 24000;
		var help = output.IndexOf( "toolgun, a toolkit for s&box developers", StringComparison.Ordinal );
		if ( help >= 0 )
			output = output[..help];
		output = output.TrimEnd();
		return output.Length <= Limit ? output : "…\n" + output[^Limit..];
	}
}
