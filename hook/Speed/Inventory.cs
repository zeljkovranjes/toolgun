using System.Reflection;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// At startup s&amp;box blocks until Steam has delivered the inventory item definitions
/// (Sandbox.Services.Inventory.WaitForSteamInventoryItems), for up to five seconds when Steam
/// is slow or offline. The editor needs none of them to open a project, and they still arrive
/// through Steam's callback whenever Steam sends them. This patch lets the editor wait a
/// third of a second at most.
/// </summary>
internal static class Inventory
{
	const string Patch = "inventory";
	const int WaitMs = 300;

	// Kept so the detour lives as long as the program.
	static Detour hook;

	internal static void Install( Assembly engine )
	{
		var method = engine.GetType( "Sandbox.Services.Inventory" )?.GetMethod( "WaitForSteamInventoryItems", Speedup.Statics, [typeof( CancellationToken )] );
		if ( method is null || method.ReturnType != typeof( Task ) )
		{
			Speedup.Skipped( Patch, "Inventory.WaitForSteamInventoryItems(CancellationToken)" );
			return;
		}

		hook = Detours.On( method, Wait );
		Log.Write( $"speed: {Patch} installed" );
	}

	// The original gives up when its token is cancelled; ours is cancelled sooner.
	static async Task Wait( Func<CancellationToken, Task> orig, CancellationToken token )
	{
		using var sooner = CancellationTokenSource.CreateLinkedTokenSource( token );
		sooner.CancelAfter( WaitMs );
		var started = Environment.TickCount64;
		await orig( sooner.Token );
		Timing.Mark( $"inventory wait took {Environment.TickCount64 - started} ms" );
	}
}
