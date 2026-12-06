using System.Diagnostics;
using System.Reflection;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// The editor opens its MCP endpoint (the pipe sbox-cli and agents connect to) last in its
/// start, after Networking.Bootstrap, and that waits for Steam's networking for up to two
/// minutes. With the project loaded the endpoint has all it needs, yet on a busy machine
/// whose Steam answered late (142 s on the user's picasso, 2026-12-04) agents heard "No
/// running editor has … open" with the editor window up the whole time.
///
/// This patch opens the endpoint just before Networking.Bootstrap, under the condition s&amp;box
/// uses right after it (the project's "MCP Communication" setting), so s&amp;box's own start
/// there finds it open and does nothing. Agents see the editor at once; a tool call made while
/// networking still waits is answered when the main thread is free again.
/// </summary>
internal static class McpEarly
{
	const string Patch = "mcp";

	// Kept so the detour lives as long as the program.
	static Detour hook;
	static MethodInfo start;
	static PropertyInfo current, config, ai, enabled;
	static bool done;

	internal static void Install( Assembly engine )
	{
		var bootstrap = engine.GetType( "Sandbox.Networking" )?.GetMethod( "Bootstrap", Speedup.Statics, Type.EmptyTypes );
		start = engine.GetType( "Editor.Mcp.McpPipeServer" )?.GetMethod( "Start", Speedup.Statics, Type.EmptyTypes );
		var project = engine.GetType( "Sandbox.Project" );
		current = project?.GetProperty( "Current", Speedup.Statics );
		config = project?.GetProperty( "Config", Speedup.Instance );
		ai = config?.PropertyType.GetProperty( "AI", Speedup.Instance );
		enabled = ai?.PropertyType.GetProperty( "EnableMcpCommunication", Speedup.Instance );
		if ( bootstrap is null || start is null || current is null || enabled?.PropertyType != typeof( bool ) )
		{
			Speedup.Skipped( Patch, "Networking.Bootstrap(), McpPipeServer.Start() or Project.Current.Config.AI.EnableMcpCommunication" );
			return;
		}

		hook = Detours.On( bootstrap, BeforeNetworking );
		Log.Write( $"speed: {Patch} installed" );
	}

	static void BeforeNetworking( Action orig )
	{
		if ( done )
		{
			orig();
			return;
		}

		done = true;
		var opened = false;
		try
		{
			if ( Wanted() )
			{
				start.Invoke( null, null );
				opened = true;
			}
		}
		catch ( Exception e )
		{
			Speedup.Failed( Patch, e );
		}

		var at = Speedup.SinceStart;
		var clock = Stopwatch.StartNew();
		orig();
		if ( opened )
			Log.Write( $"speed: {Patch}: endpoint open at {at} ms, {clock.ElapsedMilliseconds} ms before s&box would have opened it (networking took that long)" );
	}

	// Project.Current?.Config.AI?.EnableMcpCommunication != false, as s&box asks it for an editor.
	static bool Wanted()
	{
		var project = current.GetValue( null );
		if ( project is null )
			return true;
		var settings = config.GetValue( project );
		if ( settings is null )
			return false;
		var value = ai.GetValue( settings );
		return value is null || (bool)enabled.GetValue( value );
	}
}
