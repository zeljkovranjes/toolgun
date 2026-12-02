using System.Reflection;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Mac;

/// <summary>
/// s&amp;box signs in to its backend with a Steam web API ticket (Sandbox.Api.GetAccountInformation):
/// it asks Steam for one and polls for 10 seconds before it gives up ("Couldn't get a Steam web
/// authentication ticket") and runs offline, and the editor waits for that before it compiles its
/// projects. toolgun starts Steam in its Wine offline (src/domain/wine.odin), and a Steam that is
/// not logged on to Steam's servers never issues a ticket, so every start lost those 10 seconds.
/// When Steam says it is not logged on (SteamNative.User.IsLoggedOn), the sign-in here ends at once
/// with the empty result s&amp;box gets when no ticket comes, and s&amp;box goes offline as it would
/// have. A logged-on Steam signs in as shipped.
/// </summary>
internal static class OfflineSteam
{
	// Kept so the detour lives as long as the program.
	static Detour hook;
	static MethodInfo available, loggedOn;
	static object offline;
	static int skipped;

	internal static void Install( Assembly engine )
	{
		const BindingFlags Static = BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
		var signIn = engine.GetType( "Sandbox.Api" )?.GetMethod( "GetAccountInformation", Static, Type.EmptyTypes );
		var user = engine.GetType( "SteamNative.User" );
		available = user?.GetMethod( "IsAvailable", Static, Type.EmptyTypes );
		loggedOn = user?.GetMethod( "IsLoggedOn", Static, Type.EmptyTypes );
		var result = signIn?.ReturnType is { IsGenericType: true } task && task.GetGenericTypeDefinition() == typeof( Task<> )
			? task.GetGenericArguments()[0]
			: null;
		if ( result is null || available?.ReturnType != typeof( bool ) || loggedOn?.ReturnType != typeof( bool ) )
		{
			Log.Write( "mac: offline sign-in left as shipped: no Sandbox.Api.GetAccountInformation() or SteamNative.User.IsLoggedOn()" );
			return;
		}
		// What s&box's sign-in gives without a ticket: the default result.
		offline = typeof( Task ).GetMethod( nameof( Task.FromResult ) ).MakeGenericMethod( result )
			.Invoke( null, [result.IsValueType ? Activator.CreateInstance( result ) : null] );
		hook = new Detour( signIn, SignIn );
		Log.Write( "mac: the backend sign-in is skipped while Steam is offline" );
	}

	static object SignIn( Func<object> orig )
	{
		if ( !(bool)available.Invoke( null, null ) || (bool)loggedOn.Invoke( null, null ) )
			return orig();
		if ( Interlocked.Exchange( ref skipped, 1 ) == 0 )
			Log.Write( "mac: Steam is not logged on, so it has no web ticket to give: s&box starts offline without waiting for one" );
		return offline;
	}
}
