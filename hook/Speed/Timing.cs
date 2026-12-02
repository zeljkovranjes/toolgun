using System.Collections;
using System.Reflection;
using System.Text;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// Writes where startup time goes to the log: every phase the engine already times
/// (Bootstrap.StartupTiming, an Api.Events.EventRecord it never prints), when each phase and
/// each loading-window step began, and the time and memory from process start to the editor
/// window. It changes nothing in what the editor does.
/// </summary>
internal static class Timing
{
	const string Patch = "timing";

	// Kept so the detours live as long as the program.
	static Detour submitHook, scopeHook, messageHook, splashHook, windowHook;

	static PropertyInfo recordName, recordData;
	static FieldInfo startupTiming;

	// Marks are kept in memory and written in one go: a log write per mark would slow what it measures.
	static readonly List<(long At, string Text)> marks = new( 256 );
	static bool dumped;

	internal static void InstallEngine( Assembly engine )
	{
		var record = engine.GetType( "Sandbox.Api+Events+EventRecord" );
		var submit = record?.GetMethod( "Submit", Speedup.Instance, [typeof( bool )] );
		var scope = record?.GetMethod( "ScopeTimer", Speedup.Instance, [typeof( string )] );
		recordName = record?.GetProperty( "Name", Speedup.Instance );
		recordData = record?.GetProperty( "Data", Speedup.Instance );
		startupTiming = engine.GetType( "Sandbox.Engine.Bootstrap" )?.GetField( "StartupTiming", Speedup.Statics );
		if ( submit is null || recordName?.PropertyType != typeof( string ) || recordData is null || !typeof( IDictionary ).IsAssignableFrom( recordData.PropertyType ) )
		{
			Speedup.Skipped( Patch, "Api.Events.EventRecord.Submit(bool)/Name/Data" );
			return;
		}

		Log.Write( $"speed: timing installed at {Speedup.SinceStart} ms after process start" );
		submitHook = Detours.On( submit, BeforeSubmit );
		if ( scope is not null && scope.ReturnType == typeof( IDisposable ) )
			scopeHook = Detours.On( scope, AroundScope );
	}

	internal static void InstallTools( Assembly tools )
	{
		var splash = tools.GetType( "Editor.EditorSplashScreen" );
		var message = splash?.GetMethod( "SetMessage", Speedup.Statics, [typeof( string )] );
		var finish = splash?.GetMethod( "StartupFinish", Speedup.Statics, Type.EmptyTypes );
		var startup = tools.GetType( "Editor.EditorMainWindow" )?.GetMethod( "Startup", Speedup.Instance, Type.EmptyTypes );

		if ( finish is null || startup is null )
			Speedup.Skipped( Patch, "EditorSplashScreen.StartupFinish or EditorMainWindow.Startup" );
		if ( message is not null )
			messageHook = Detours.On( message, AroundMessage );
		if ( finish is not null )
			splashHook = Detours.On( finish, AroundSplashFinish );
		if ( startup is not null )
			windowHook = Detours.On( startup, AroundWindowStartup );
	}

	internal static void Mark( string text )
	{
		// Startup's marks only: once they are written nothing is kept.
		if ( dumped )
			return;
		var at = Speedup.SinceStart;
		lock ( marks )
			marks.Add( (at, text) );
	}

	static IDisposable AroundScope( Func<object, string, IDisposable> orig, object self, string name )
	{
		// Other records time other things with the same method; only startup's phases are marked.
		if ( ReferenceEquals( self, startupTiming?.GetValue( null ) ) )
			Mark( $"scope  {name}" );
		return orig( self, name );
	}

	static void AroundMessage( Action<string> orig, string message )
	{
		Mark( $"step   {message}" );
		orig( message );
	}

	static void AroundSplashFinish( Action orig )
	{
		Mark( "splash closing" );
		orig();
	}

	static void AroundWindowStartup( Action<object> orig, object window )
	{
		var before = Speedup.SinceStart;
		orig( window );
		try
		{
			var now = Speedup.SinceStart;
			Mark( "editor window shown" );
			Log.Write( $"speed: TOTAL process start to editor window {now} ms (window startup itself {now - before} ms)" );
			Memory.Snapshot( "editor window shown" );
			Dump( startupTiming?.GetValue( null ), "at editor window" );
			Verify.Write( window.GetType().Assembly );
			Memory.SnapshotLater();
			Trace.StopLater();
			Exists.Stop( "the editor window" );
		}
		catch ( Exception e )
		{
			Log.Write( $"speed: timing could not report the editor window: {e}" );
		}
	}

	static void BeforeSubmit( Action<object, bool> orig, object self, bool andFlush )
	{
		try
		{
			if ( recordName.GetValue( self ) is string name && name.StartsWith( "StartupTiming", StringComparison.Ordinal ) )
				Dump( self, "submitted" );
		}
		catch ( Exception e )
		{
			Log.Write( $"speed: timing could not report the submitted record: {e}" );
		}
		orig( self, andFlush );
	}

	// One log write: the phases the engine timed, then the marks in the order they happened.
	static void Dump( object record, string when )
	{
		var text = new StringBuilder( 4096 );
		text.Append( "speed: startup phases " ).Append( when ).AppendLine( " (ms)" );
		if ( record is not null && recordData.GetValue( record ) is IDictionary data )
		{
			foreach ( DictionaryEntry entry in data )
				text.Append( "    phase  " ).Append( entry.Key ).Append( " = " ).Append( entry.Value ).AppendLine();
		}

		if ( !dumped )
		{
			lock ( marks )
			{
				foreach ( var (at, mark) in marks )
					text.Append( "    at " ).Append( at.ToString().PadLeft( 7 ) ).Append( "  " ).AppendLine( mark );
				marks.Clear();
			}
		}
		dumped |= when == "submitted";
		Log.Write( text.ToString().TrimEnd() );
	}
}
