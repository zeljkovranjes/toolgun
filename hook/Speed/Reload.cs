using System.Collections;
using System.Reflection;
using System.Runtime.CompilerServices;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// Every hot reload left the code it replaced in memory for good, so the editor grew with each one
/// and never came back down. The old code is collectible; something still pointed at it. Heap dumps
/// of the editor after a few reloads, followed from the GC roots to each old code generation, found
/// two holders, both in s&amp;box's hotloader:
///
/// - DefaultUpgrader.FieldCache, keyed by (old type, new type), drops its entries only for types the
///   hotload replaced. Scripts (Breen) make new binding delegate types on every reload whose
///   signatures name that reload's script types; they are never replaced, so their entries stay, and
///   each one holds its whole script generation, its statics and what those reach.
/// - Hotload.ReferencePath, the field paths a hotload logs, keeps a tree per root for good, and its
///   branches are the fields of every type it ever walked, the old generations' included.
///
/// After each swap this patch removes the entries of collectible types from the upgraders' caches
/// (their fields named ...Cache) and empties the path trees. Both are caches: the next hotload
/// works out again what it needs for the types it meets.
/// </summary>
internal static class Reload
{
	const string Patch = "reload";

	// Kept so the detour lives as long as the program.
	static Detour hook;
	static PropertyInfo hotloadProperty;
	static FieldInfo upgradersField;
	static object paths;
	static MethodInfo clearPaths;
	static bool failed;
	static int reloads;

	internal static void Install( Assembly engine )
	{
		var manager = engine.GetType( "Sandbox.HotloadManager" );
		var swap = manager?.GetMethod( "DoSwap", Speedup.Instance, [typeof( Action )] );
		hotloadProperty = manager?.GetProperty( "Hotload", Speedup.Instance );
		var hotload = hotloadProperty?.PropertyType;
		upgradersField = hotload?.GetField( "AllUpgraders", Speedup.Instance );
		paths = hotload?.GetNestedType( "ReferencePath", BindingFlags.Public | BindingFlags.NonPublic )?.GetField( "_roots", Speedup.Statics )?.GetValue( null );
		clearPaths = paths?.GetType().GetMethod( "Clear", Type.EmptyTypes );
		if ( swap is null || swap.ReturnType != typeof( bool ) || upgradersField is null || !typeof( IDictionary ).IsAssignableFrom( upgradersField.FieldType ) )
		{
			Speedup.Skipped( Patch, "HotloadManager.DoSwap(Action), HotloadManager.Hotload or Hotload.AllUpgraders" );
			return;
		}
		if ( clearPaths is null )
			Speedup.Skipped( Patch + " (paths)", "Hotload.ReferencePath._roots" );

		hook = Detours.On( swap, AfterSwap );
		Log.Write( $"speed: {Patch} installed" );
	}

	static bool AfterSwap( Func<object, Action, bool> orig, object manager, Action beforeSuccess )
	{
		try
		{
			return orig( manager, beforeSuccess );
		}
		finally
		{
			if ( !failed )
				Release( manager );
		}
	}

	static void Release( object manager )
	{
		try
		{
			if ( hotloadProperty.GetValue( manager ) is not { } hotload || upgradersField.GetValue( hotload ) is not IDictionary upgraders )
				return;

			var removed = 0;
			foreach ( var upgrader in upgraders.Values )
				removed += ForgetCollectible( upgrader );
			clearPaths?.Invoke( paths, null );

			Log.Write( $"speed: {Patch}: hot reload {Interlocked.Increment( ref reloads )}, {removed} cache entries of collectible types let go" );
		}
		catch ( Exception e )
		{
			failed = true;
			Speedup.Failed( Patch, e );
		}
	}

	// The upgrader's dictionaries whose field is named ...Cache (backing fields of properties too).
	static int ForgetCollectible( object upgrader )
	{
		var removed = 0;
		for ( var type = upgrader?.GetType(); type is not null && type != typeof( object ); type = type.BaseType )
		{
			foreach ( var field in type.GetFields( Speedup.Instance ) )
			{
				var name = field.Name.EndsWith( ">k__BackingField", StringComparison.Ordinal ) ? field.Name[1..field.Name.IndexOf( '>' )] : field.Name;
				if ( !name.EndsWith( "Cache", StringComparison.Ordinal ) || field.GetValue( upgrader ) is not IDictionary cache || cache.Count == 0 )
					continue;

				List<object> keys = null;
				foreach ( var key in cache.Keys )
				{
					if ( Collectible( key ) )
						(keys ??= new()).Add( key );
				}
				if ( keys is null )
					continue;
				foreach ( var key in keys )
					cache.Remove( key );
				removed += keys.Count;
			}
		}
		return removed;
	}

	// A collectible type, or a tuple with one.
	static bool Collectible( object key )
	{
		if ( key is Type type )
			return type.IsCollectible;
		if ( key is ITuple tuple )
		{
			for ( var i = 0; i < tuple.Length; i++ )
			{
				if ( tuple[i] is Type item && item.IsCollectible )
					return true;
			}
		}
		return false;
	}
}
