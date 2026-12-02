using System.Collections;
using System.Diagnostics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Compile;

/// <summary>
/// Writes how long asset and shader compiles take to the log: each content build with the
/// phases and per-type job times the engine measures but never prints (BuildReport.Phases and
/// JobTime) and how much of the main thread its jobs took, the build the editor waits for at
/// startup, and every shader with its combos. It changes nothing in what the editor does.
/// </summary>
internal static class CompileTiming
{
	internal const string Patch = "compile-timing";

	// Kept so the detours live as long as the program.
	static Detour buildHook, startupHook, shadersHook, shaderHook, pumpHook;

	// Set when reporting threw: from then on every detour only calls what it wraps.
	static volatile bool off;

	// What the main thread did for compiles since the build began: jobs wait for it to mount
	// their staging and to run managed compiles (ContentCompilerHost.Pump).
	static long pumps, pumpTicks, pumpEnded, longestGap;

	static PropertyInfo phases, jobTime, jobs, failed, blocked, adopted, described, error, lockTimeout, maxJobs;

	internal static void InstallContent( Type build, Assembly content )
	{
		var builder = content.GetType( "Sandbox.ContentBuild.ContentBuilder" );
		var request = content.GetType( "Sandbox.ContentBuild.BuildRequest" );
		var report = content.GetType( "Sandbox.ContentBuild.BuildReport" );
		var compiler = content.GetType( "Sandbox.ContentBuild.IAssetCompiler" );
		var buildAsync = request is null || compiler is null ? null : builder?.GetMethod( "BuildAsync", Patches.Statics, [request, compiler, typeof( CancellationToken )] );
		phases = report?.GetProperty( "Phases" );
		jobTime = report?.GetProperty( "JobTime" );
		jobs = report?.GetProperty( "Jobs" );
		failed = report?.GetProperty( "Failed" );
		blocked = report?.GetProperty( "Blocked" );
		adopted = report?.GetProperty( "Adopted" );
		described = report?.GetProperty( "Described" );
		error = report?.GetProperty( "Error" );
		lockTimeout = request?.GetProperty( "LockTimeout" );
		maxJobs = request?.GetProperty( "MaxJobs" );

		if ( buildAsync is null || buildAsync.ReturnType != typeof( Task<> ).MakeGenericType( report )
			|| phases is null || jobTime is null || jobs is null || failed is null || blocked is null || adopted is null || described is null || error is null
			|| lockTimeout?.PropertyType != typeof( TimeSpan ) || maxJobs?.PropertyType != typeof( int ) )
		{
			Patches.Skipped( Patch, "ContentBuilder.BuildAsync(BuildRequest, IAssetCompiler, CancellationToken) or BuildReport" );
		}
		else
		{
			buildHook = Detours.On( buildAsync, AroundBuild );
		}

		var pump = build.Assembly.GetType( "Editor.ContentCompilerHost" )?.GetMethod( "Pump", Patches.Statics, [typeof( int )] );
		if ( pump is null || pump.ReturnType != typeof( void ) )
			Patches.Skipped( Patch, "ContentCompilerHost.Pump(int)" );
		else
			pumpHook = Detours.On( pump, AroundPump );

		var startup = build.GetMethod( "Startup", Patches.Statics );
		if ( startup is null || startup.ReturnType != typeof( Task ) || startup.GetParameters().Length != 1 || startup.GetParameters()[0].ParameterType.IsValueType )
			Patches.Skipped( Patch, "EditorContentBuild.Startup(Project)" );
		else
			startupHook = Detours.On( startup, AroundStartup );
	}

	internal static void InstallShaders( Assembly tools, Assembly engine )
	{
		var all = tools.GetType( "Editor.StartupLoadProject" )?.GetMethod( "CompileAllShaders", Patches.Statics, Type.EmptyTypes );
		if ( all is null || all.ReturnType != typeof( Task ) )
			Patches.Skipped( Patch, "StartupLoadProject.CompileAllShaders()" );
		else
			shadersHook = Detours.On( all, AroundAllShaders );

		var compile = ShaderTypes.Find( engine );
		if ( compile is null )
			Patches.Skipped( Patch, "ShaderCompile.Compile(string, string, ShaderCompileOptions, CancellationToken)" );
		else
			shaderHook = Detours.On( compile.Compile, typeof( CompileTiming ).GetMethod( nameof( AroundShader ), Patches.Statics ).MakeGenericMethod( compile.Options ) );
	}

	// Main thread only, and many times a frame: counts and clock reads, nothing else.
	static void AroundPump( Action<int> orig, int wait )
	{
		var start = Stopwatch.GetTimestamp();
		if ( pumpEnded != 0 && start - pumpEnded > longestGap )
			longestGap = start - pumpEnded;
		orig( wait );
		pumpEnded = Stopwatch.GetTimestamp();
		pumpTicks += pumpEnded - start;
		pumps++;
	}

	static Task AroundBuild( Func<object, object, CancellationToken, Task> orig, object request, object compiler, CancellationToken token )
	{
		var watch = Stopwatch.StartNew();
		pumps = pumpTicks = pumpEnded = longestGap = 0;
		var task = orig( request, compiler, token );
		if ( off )
			return task;

		try
		{
			// Only the build the loading window waits for takes its time waiting for another build.
			var startup = (TimeSpan)lockTimeout.GetValue( request ) > TimeSpan.Zero;
			var limit = (int)maxJobs.GetValue( request );
			task.ContinueWith( done => Report( done, watch, startup, limit ), TaskScheduler.Default );
		}
		catch ( Exception e )
		{
			Off( e );
		}
		return task;
	}

	static void Report( Task done, Stopwatch watch, bool startup, int limit )
	{
		try
		{
			var ms = watch.ElapsedMilliseconds;
			if ( done.IsFaulted || done.IsCanceled )
			{
				Log.Write( $"compile: content build ({Kind( startup )}) ended after {ms} ms without a report" );
				return;
			}

			var report = done.GetType().GetProperty( "Result" ).GetValue( done );
			var compiles = Count( jobs.GetValue( report ) );

			// The editor checks for changes every time a file changes; only builds that did something are worth a line.
			if ( !startup && compiles == 0 && ms < 250 )
				return;

			var text = new StringBuilder( 256 );
			text.Append( $"compile: content build ({Kind( startup )}) {ms} ms, up to {limit} at once: " );
			foreach ( ITuple phase in (IEnumerable)phases.GetValue( report ) )
				text.Append( $"{phase[0]} {(long)((TimeSpan)phase[1]).TotalMilliseconds} ms, " );
			text.Append( $"{compiles} compiles, {Count( failed.GetValue( report ) )} failed, {Count( blocked.GetValue( report ) )} blocked, " );
			text.Append( $"{Count( adopted.GetValue( report ) )} adopted, {Count( described.GetValue( report ) )} described" );
			if ( error.GetValue( report ) is string why )
				text.Append( $", not built: {why}" );

			var times = (IDictionary)jobTime.GetValue( report );
			lock ( times )
			{
				foreach ( DictionaryEntry entry in times )
				{
					var value = (ITuple)entry.Value;
					text.Append( $"; {entry.Key} x{value[0]} = {((TimeSpan)value[1]).TotalSeconds:0.0} s" );
				}
			}
			if ( pumpHook is not null )
				text.Append( $"; main thread served compiles {Volatile.Read( ref pumps )} times for {Ms( ref pumpTicks )} ms, longest wait between {Ms( ref longestGap )} ms" );
			Log.Write( text.ToString() );
		}
		catch ( Exception e )
		{
			Off( e );
		}
	}

	static long Ms( ref long ticks ) => (long)Stopwatch.GetElapsedTime( 0, Volatile.Read( ref ticks ) ).TotalMilliseconds;

	static string Kind( bool startup ) => startup ? "startup" : "editor";

	static int Count( object list ) => ((ICollection)list).Count;

	static Task AroundStartup( Func<object, Task> orig, object project )
	{
		var watch = Stopwatch.StartNew();
		var task = orig( project );
		task.ContinueWith( _ => Log.Write( $"compile: startup content build finished in {watch.ElapsedMilliseconds} ms" ), TaskScheduler.Default );
		return task;
	}

	static Task AroundAllShaders( Func<Task> orig )
	{
		var watch = Stopwatch.StartNew();
		var task = orig();
		task.ContinueWith( _ => Log.Write( $"compile: startup shader compile finished in {watch.ElapsedMilliseconds} ms" ), TaskScheduler.Default );
		return task;
	}

	static Task AroundShader<TOptions>( Func<string, string, TOptions, CancellationToken, Task> orig, string absolutePath, string relativePath, TOptions options, CancellationToken token )
	{
		var watch = Stopwatch.StartNew();
		var task = orig( absolutePath, relativePath, options, token );
		if ( !off )
			task.ContinueWith( done => ReportShader( done, watch, relativePath ), TaskScheduler.Default );
		return task;
	}

	static void ReportShader( Task done, Stopwatch watch, string path )
	{
		try
		{
			var ms = watch.ElapsedMilliseconds;
			if ( done.IsFaulted || done.IsCanceled )
			{
				Log.Write( $"compile: shader {path} ended after {ms} ms without a result" );
				return;
			}

			var result = done.GetType().GetProperty( "Result" ).GetValue( done );
			var shader = ShaderTypes.Current;
			if ( (bool)shader.Skipped.GetValue( result ) )
			{
				Log.Write( $"compile: shader {path} up to date, checked in {ms} ms" );
				return;
			}

			var text = new StringBuilder( 128 );
			text.Append( $"compile: shader {path} {((bool)shader.Success.GetValue( result ) ? "compiled" : "failed")} in {ms} ms" );
			foreach ( var program in (IEnumerable)shader.Programs.GetValue( result ) )
				text.Append( $", {shader.ProgramName.GetValue( program )} {shader.ProgramCombos.GetValue( program )} combos" );
			Log.Write( text.ToString() );
		}
		catch ( Exception e )
		{
			Off( e );
		}
	}

	// A detour is never removed from inside itself: it stays and only passes calls on.
	static void Off( Exception e )
	{
		if ( off )
			return;
		off = true;
		Patches.Failed( Patch, e );
	}
}
