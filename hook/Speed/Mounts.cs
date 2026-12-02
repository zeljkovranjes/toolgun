using System.Collections;
using System.Diagnostics;
using System.Reflection;
using System.Text;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// When a project opens, s&amp;box loads every game mount in mounts/ and each mount looks for its
/// game on the main thread (BaseGameMount.InitializeInternal). The Source 1 mounts index every
/// file, archive and map of an installed Half-Life 2 and its episodes there: 1.3 to 3 s natively
/// and 5 to 10 s under Proton, with nothing else running. Yet nothing that opens the project
/// reads a mount before "Init Mounts" much later, and most projects never mount one at all.
///
/// This patch lets the mounts of a mounts/ assembly do that work on one below-normal thread,
/// one mount after another in the order s&amp;box registered them, while the main thread goes on
/// loading the project. Whoever asks the mount host for a mount (MountHost.GetSource, All,
/// UnregisterTypes: every way to reach one) waits until all of them are ready first, so nothing
/// gets a mount that has not finished; the editor window waits for them too. A mount that
/// fails on the thread is initialized again on the thread that asks for it, and one that fails
/// there too is dropped and logged as s&amp;box does.
///
/// One thing happens in another order: s&amp;box runs an assembly's static constructors after its
/// mounts have looked for their games, here they run first (on the main thread, where s&amp;box
/// runs them), so that the mounts' thread never runs one. A static constructor that asks the
/// mount host about a mount gets it finished all the same; one that kept its own reference to
/// a mount and read it directly would find it not looked for yet. No mount s&amp;box ships does
/// (26.12: every use goes through Mounting.Directory).
/// </summary>
internal static class Mounts
{
	const string Patch = "mounts";

	// Kept so the detours live as long as the program.
	static readonly List<Detour> hooks = new();

	static bool hostReady, engineReady;
	static volatile bool over;
	static volatile bool failed;

	// The mounts waiting for their work, in the order s&box registered them. Guarded by itself.
	static readonly List<Pending> queue = new();
	static volatile int open;
	static Thread worker;
	static long waitedMs;
	static int joins, deferred;

	// The mounts registered by the Directory.LoadAssembly call running on this thread.
	[ThreadStatic] static List<Pending> loading;

	static Action<object, string, object> forget;
	static Func<object, bool> quiet;
	static Func<object, string> ident;

	static bool Active => hostReady && engineReady && !over && !failed;

	internal static void InstallMounting( Assembly mounting )
	{
		var host = mounting.GetType( "Sandbox.Mounting.MountHost" );
		var mount = mounting.GetType( "Sandbox.Mounting.BaseGameMount" );
		var initialize = mount?.GetMethod( "InitializeInternal", Speedup.Instance, [host] );
		var get = host?.GetMethod( "GetSource", Speedup.Instance, [typeof( string )] );
		var all = host?.GetProperty( "All", Speedup.Instance )?.GetMethod;
		var unregister = host?.GetMethod( "UnregisterTypes", Speedup.Instance, [typeof( Assembly )] );
		var sources = host?.GetField( "Sources", Speedup.Instance );
		var waiting = host?.GetField( "PendingMounts", Speedup.Instance );
		var name = mount?.GetProperty( "Ident", BindingFlags.Instance | BindingFlags.Public )?.GetMethod;
		if ( host is null || mount is null || initialize?.ReturnType != typeof( void ) || get?.ReturnType != mount || unregister is null
			|| all?.ReturnType != typeof( IReadOnlyCollection<> ).MakeGenericType( mount )
			|| sources?.FieldType != typeof( Dictionary<,> ).MakeGenericType( typeof( string ), mount )
			|| waiting?.FieldType != typeof( HashSet<string> ) || name?.ReturnType != typeof( string ) )
		{
			Speedup.Skipped( Patch, "MountHost.GetSource/All/UnregisterTypes/Sources/PendingMounts or BaseGameMount.InitializeInternal/Ident" );
			return;
		}

		// Every way to a mount must wait for it. A member of the host this patch does not know could
		// hand one out without waiting, so with one s&box runs as shipped.
		string[] known = [".ctor", "Dispose", "Initialize", "GetSource", "Mount", "Unmount", "RegisterTypes", "UnregisterTypes",
			"get_All", "get_Steam", "set_Steam", "get_IsDedicatedServer", "set_IsDedicatedServer", "get_Settings"];
		const BindingFlags Declared = BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly;
		var unknown = host.GetMembers( Declared ).OfType<MethodBase>().FirstOrDefault( x => !known.Contains( x.Name ) && !x.Name.StartsWith( '<' ) );
		var fields = host.GetFields( Declared ).Count( x => x.FieldType.IsGenericType && !typeof( Delegate ).IsAssignableFrom( x.FieldType )
			&& x.FieldType.GetGenericArguments().Contains( mount ) );
		if ( unknown is not null || fields != 1 )
		{
			Speedup.Skipped( Patch, unknown is null ? "MountHost's one table of mounts" : $"MountHost (new member {unknown.Name})" );
			return;
		}

		var patches = typeof( Patches<,> ).MakeGenericType( host, mount );
		MethodInfo Target( string method ) => patches.GetMethod( method, BindingFlags.Static | BindingFlags.NonPublic );
		Target( nameof( Patches<object, object>.Bind ) ).Invoke( null, [sources, waiting, name] );

		Keep( Detours.On( initialize, Target( nameof( Patches<object, object>.Initialize ) ) ) );
		Keep( Detours.On( get, Target( nameof( Patches<object, object>.GetSource ) ) ) );
		Keep( Detours.On( all, Target( nameof( Patches<object, object>.All ) ) ) );
		Keep( Detours.On( unregister, Target( nameof( Patches<object, object>.UnregisterTypes ) ) ) );
		hostReady = true;
		if ( engineReady )
			Log.Write( $"speed: {Patch} installed" );
	}

	internal static void InstallEngine( Assembly engine )
	{
		var directory = engine.GetType( "Sandbox.Mounting.Directory" );
		var load = directory?.GetMethods( Speedup.Statics ).Where( x => x.Name == "LoadAssembly" ).ToArray();
		var parameters = load is { Length: 1 } ? load[0].GetParameters() : null;
		if ( parameters is not { Length: 2 } || parameters[0].ParameterType != typeof( Assembly )
			|| parameters[1].ParameterType.IsValueType || load[0].ReturnType != typeof( void ) )
		{
			Speedup.Skipped( Patch, "Mounting.Directory.LoadAssembly(Assembly, BaseFileSystem)" );
			return;
		}

		var target = typeof( EnginePatches<> ).MakeGenericType( parameters[1].ParameterType )
			.GetMethod( nameof( EnginePatches<object>.LoadAssembly ), BindingFlags.Static | BindingFlags.NonPublic );
		Keep( Detours.On( load[0], target ) );
		engineReady = true;
		if ( hostReady )
			Log.Write( $"speed: {Patch} installed" );
	}

	/// <summary>
	/// The editor window waits for the mounts, and from then on they start as s&amp;box wrote it.
	/// Not behind the patch's switch: a verify launch writes its list of mounts here without the
	/// patch too. Where the window's startup cannot be followed the patch does not start: it must
	/// know when the load is over.
	/// </summary>
	internal static void Watch( Assembly tools )
	{
		var installed = hostReady && engineReady;
		if ( !installed && !Verify.Wanted )
			return;

		var startup = tools.GetType( "Editor.EditorMainWindow" )?.GetMethod( "Startup", Speedup.Instance, Type.EmptyTypes );
		try
		{
			if ( startup is not null )
			{
				Keep( Detours.On( startup, Startup ) );
				return;
			}
		}
		catch ( Exception e )
		{
			Log.Write( $"speed: {Patch}: the editor window's startup could not be followed: {e.Message}" );
		}

		over = true;
		if ( installed )
			Speedup.Skipped( Patch, "EditorMainWindow.Startup()" );
	}

	static bool windowSeen;

	static void Startup( Action<object> orig, object window )
	{
		if ( !windowSeen )
		{
			windowSeen = true;
			BeforeWindow();
		}
		orig( window );
	}

	static void Keep( Detour detour )
	{
		lock ( hooks )
			hooks.Add( detour );
	}

	static void BeforeWindow()
	{
		try
		{
			Join( "the editor window" );
			over = true;
			if ( deferred > 0 )
			{
				string took;
				lock ( queue )
				{
					took = string.Join( ", ", queue.Where( x => x.Ms >= 20 ).Select( x => $"{x.Name} {x.Ms} ms" ) );
					queue.Clear();
				}
				Log.Write( $"speed: {Patch}: {deferred} mounts looked for their games beside the load ({(took.Length > 0 ? took : "none took 20 ms")}); "
					+ $"the main thread waited {waitedMs} ms for them in {joins} waits" );
			}
			WriteVerify();
		}
		catch ( Exception e )
		{
			Fail( e );
		}
	}

	static void Fail( Exception e )
	{
		if ( failed )
			return;
		failed = true;
		Speedup.Failed( Patch, e );
	}

	/// <summary>
	/// One mount's own work, taken out of the main thread's way.
	/// </summary>
	sealed class Pending( object mount, object host, string name, Action run )
	{
		internal const int Waiting = 0, Running = 1, Failed = 2, Done = 3;

		internal readonly object Mount = mount, Host = host;
		internal readonly string Name = name;
		internal readonly ManualResetEventSlim Finished = new( false );
		internal int State;
		internal bool Released;
		internal Thread Runner;
		internal Exception Error;
		internal long Ms;

		// Runs the mount's work on this thread; the caller has claimed it under the queue's lock.
		internal void Run( bool retry )
		{
			var clock = Stopwatch.StartNew();
			Exception error = null;
			try
			{
				run();
			}
			catch ( Exception e )
			{
				error = e;
			}
			Ms = clock.ElapsedMilliseconds;

			var mine = ReferenceEquals( Thread.CurrentThread, worker );
			lock ( queue )
			{
				Runner = null;
				if ( error is not null && mine && !retry )
				{
					// Perhaps only because it was not the main thread: whoever asks next tries again there.
					Error = error;
					State = Failed;
				}
				else
				{
					State = Done;
					open--;
				}
			}

			if ( error is null )
			{
				Timing.Mark( $"{Patch}: {Name} ready after {Ms} ms{(mine ? " beside the load" : " on the thread that asked")}" );
				if ( retry )
					Fail( new InvalidOperationException( $"the mount {Name} could only look for its game on the thread that asked for it", Error ) );
			}
			else if ( !mine || retry )
			{
				Drop( this, error );
			}
			Finished.Set();
		}
	}

	// As MountHost.Initialize does with a mount that throws: it is not a mount, and the log says why.
	static void Drop( Pending pending, Exception error )
	{
		try
		{
			forget( pending.Host, pending.Name, pending.Mount );
			var log = pending.Host.GetType().GetField( "Log", Speedup.Instance )?.GetValue( pending.Host );
			var message = $"Failed to initialize {pending.Mount.GetType().Name}: {error}";
			var write = log?.GetType().GetMethod( "Error", BindingFlags.Instance | BindingFlags.Public, [typeof( object )] );
			if ( write is not null )
				write.Invoke( log, [message] );
			Log.Write( $"speed: {Patch}: {message}" );
		}
		catch ( Exception e )
		{
			Fail( e );
		}
	}

	// The mounts s&box registered while it loaded one mounts/ assembly may start: its static constructors have run.
	static void Release( List<Pending> batch )
	{
		lock ( queue )
		{
			foreach ( var pending in batch )
				pending.Released = true;
			if ( worker is not null || !queue.Exists( x => x.State == Pending.Waiting ) )
				return;
			worker = new Thread( Work ) { IsBackground = true, Name = "toolgun mounts", Priority = ThreadPriority.BelowNormal };
			worker.Start();
		}
	}

	static void Work()
	{
		while ( true )
		{
			Pending next;
			var claimed = false;
			lock ( queue )
			{
				// A mount that failed here is tried again by whoever asks, and those behind it go there
				// too: never two at once.
				next = queue.Find( x => x.State != Pending.Done );
				if ( next is null || next.State == Pending.Failed || (next.State == Pending.Waiting && !next.Released) )
				{
					worker = null;
					return;
				}
				if ( next.State == Pending.Waiting )
				{
					next.State = Pending.Running;
					next.Runner = Thread.CurrentThread;
					claimed = true;
				}
			}

			if ( claimed )
				next.Run( retry: false );
			else
				next.Finished.Wait();
		}
	}

	/// <summary>
	/// Returns once every registered mount has finished, doing on this thread what has not started.
	/// </summary>
	static void Join( string why )
	{
		if ( open == 0 )
			return;

		var me = Thread.CurrentThread;
		long started = 0;
		while ( true )
		{
			Pending next;
			var claimed = false;
			var retry = false;
			lock ( queue )
			{
				// A mount that asks about mounts while it starts gets what is there, as it would
				// from the main thread: it cannot wait for itself, nor for one queued behind it.
				if ( ReferenceEquals( me, worker ) )
					return;
				next = queue.Find( x => x.State != Pending.Done );
				if ( next is null || ReferenceEquals( next.Runner, me ) )
					break;
				if ( next.State is Pending.Waiting or Pending.Failed )
				{
					retry = next.State == Pending.Failed;
					next.State = Pending.Running;
					next.Runner = me;
					next.Finished.Reset();
					claimed = true;
				}
				else if ( worker is { } thread && ReferenceEquals( next.Runner, thread ) )
				{
					// Someone is waiting now: no reason left to stay out of the way.
					try { thread.Priority = ThreadPriority.Normal; } catch ( ThreadStateException ) { }
				}
			}

			if ( started == 0 )
				started = Stopwatch.GetTimestamp();
			if ( claimed )
				next.Run( retry );
			else
				next.Finished.Wait();
		}

		if ( started != 0 )
		{
			var ms = (long)Stopwatch.GetElapsedTime( started ).TotalMilliseconds;
			Interlocked.Add( ref waitedMs, ms );
			Interlocked.Increment( ref joins );
			Timing.Mark( $"{Patch}: {why} waited {ms} ms for the mounts" );
		}
	}

	/// <summary>
	/// The detours on Sandbox.Mounting, typed with its MountHost and BaseGameMount, which the hook
	/// does not compile against.
	/// </summary>
	static class Patches<THost, TMount> where THost : class where TMount : class
	{
		internal static void Bind( FieldInfo sources, FieldInfo waiting, MethodInfo name )
		{
			var getName = name.CreateDelegate<Func<TMount, string>>();
			ident = mount => getName( (TMount)mount );
			quiet = host => ((HashSet<string>)waiting.GetValue( host )).Count == 0;
			forget = ( host, key, mount ) =>
			{
				var table = (Dictionary<string, TMount>)sources.GetValue( host );
				if ( table.TryGetValue( key, out var registered ) && ReferenceEquals( registered, mount ) )
					table.Remove( key );
			};
		}

		internal static void Initialize( Action<TMount, THost> orig, TMount mount, THost host )
		{
			var batch = loading;
			if ( batch is null || !Active )
			{
				orig( mount, host );
				return;
			}

			Pending pending;
			try
			{
				// A mount that s&box means to mount straight after this is left to it.
				if ( !quiet( host ) )
				{
					orig( mount, host );
					return;
				}
				pending = new Pending( mount, host, ident( mount ), () => orig( mount, host ) );
			}
			catch ( Exception e )
			{
				Fail( e );
				orig( mount, host );
				return;
			}

			lock ( queue )
			{
				queue.Add( pending );
				open++;
				deferred++;
			}
			batch.Add( pending );
		}

		internal static TMount GetSource( Func<THost, string, TMount> orig, THost host, string name )
		{
			Join( "MountHost.GetSource" );
			return orig( host, name );
		}

		internal static IReadOnlyCollection<TMount> All( Func<THost, IReadOnlyCollection<TMount>> orig, THost host )
		{
			Join( "MountHost.All" );
			return orig( host );
		}

		internal static void UnregisterTypes( Action<THost, Assembly> orig, THost host, Assembly assembly )
		{
			Join( "MountHost.UnregisterTypes" );
			orig( host, assembly );
		}
	}

	/// <summary>
	/// The detour on Sandbox.Engine's Mounting.Directory.LoadAssembly, typed with its file system.
	/// </summary>
	static class EnginePatches<TFs>
	{
		internal static void LoadAssembly( Action<Assembly, TFs> orig, Assembly assembly, TFs fileSystem )
		{
			if ( !Active || loading is not null )
			{
				orig( assembly, fileSystem );
				return;
			}

			var batch = loading = new List<Pending>();
			try
			{
				orig( assembly, fileSystem );
			}
			finally
			{
				loading = null;
				if ( batch.Count > 0 )
					Release( batch );
			}
		}
	}

	// With TOOLGUN_SPEED_VERIFY: what every mount ended up as, to compare a launch with the patch and one without.
	static void WriteVerify()
	{
		if ( !Verify.Wanted )
			return;
		var engine = AppDomain.CurrentDomain.GetAssemblies().FirstOrDefault( x => x.GetName().Name == "Sandbox.Engine" );
		if ( engine?.GetType( "Sandbox.Mounting.Directory" )?.GetField( "_system", Speedup.Statics )?.GetValue( null ) is not { } host )
			return;

		const BindingFlags Any = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
		var lines = new List<string>();
		if ( host.GetType().GetProperty( "All", Any )?.GetValue( host ) is not IEnumerable mounts )
			return;
		foreach ( var mount in mounts )
		{
			var type = mount.GetType();
			var line = new StringBuilder();
			line.Append( type.GetProperty( "Ident" )?.GetValue( mount ) ).Append( '|' ).Append( type.FullName )
				.Append( "|installed " ).Append( type.GetProperty( "IsInstalled" )?.GetValue( mount ) )
				.Append( "|mounted " ).Append( type.GetProperty( "IsMounted" )?.GetValue( mount ) );

			// The Source 1 mounts keep what they indexed in a private "index": its tables' sizes tell two launches apart.
			FieldInfo index = null;
			for ( var t = type; t is not null && index is null; t = t.BaseType )
				index = t.GetField( "index", Any | BindingFlags.DeclaredOnly );
			if ( index?.GetValue( mount ) is { } indexed )
			{
				foreach ( var field in indexed.GetType().GetFields( Any ).OrderBy( x => x.Name, StringComparer.Ordinal ) )
				{
					if ( field.GetValue( indexed ) is ICollection table )
						line.Append( '|' ).Append( field.Name ).Append( ' ' ).Append( table.Count );
				}
			}
			lines.Add( line.ToString() );
		}
		lines.Sort( StringComparer.Ordinal );

		var stem = Environment.GetEnvironmentVariable( "TOOLGUN_HOOK_LOG" ) ?? Path.Combine( Path.GetTempPath(), "toolgun-hook" );
		File.WriteAllLines( stem + ".mounts.txt", lines );
	}
}
