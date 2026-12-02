using System.Collections;
using System.Reflection;
using Detour = MonoMod.RuntimeDetour.Hook;

namespace Toolgun.Hook.Speed;

/// <summary>
/// Linux only. s&amp;box finds files whatever their case by listing each folder once
/// (Sandbox.CaseInsensitivePhysicalFileSystem.GetDirectoryEntries). It only needs the names,
/// but lists with DirectoryInfo.GetFileSystemInfos, which also asks the disk about every
/// single entry - one more round trip per file, for the tens of thousands of files the asset
/// system resolves at startup. This patch lists the same folders by name alone. What is
/// cached, and when it is dropped, stays as s&amp;box wrote it.
/// </summary>
internal static class Casing
{
	const string Patch = "casing";

	// Kept so the detour lives as long as the program.
	static Detour hook;
	static FieldInfo cacheField;
	static ConstructorInfo entriesConstructor;
	static bool failed;

	internal static void Install( Assembly filesystem )
	{
		if ( !OperatingSystem.IsLinux() )
			return;

		var type = filesystem.GetType( "Sandbox.CaseInsensitivePhysicalFileSystem" );
		var method = type?.GetMethod( "GetDirectoryEntries", Speedup.Instance, [typeof( string )] );
		var entries = type?.GetNestedType( "DirectoryEntries", BindingFlags.NonPublic | BindingFlags.Public );
		cacheField = type?.GetField( "_directoryCache", Speedup.Instance );
		entriesConstructor = entries?.GetConstructor( BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic, [typeof( FileSystemInfo[] )] );
		if ( method is null || entriesConstructor is null || cacheField is null || method.ReturnType != entries
			|| !typeof( IDictionary ).IsAssignableFrom( cacheField.FieldType ) )
		{
			Speedup.Skipped( Patch, "CaseInsensitivePhysicalFileSystem.GetDirectoryEntries(string), its cache or DirectoryEntries" );
			return;
		}

		hook = new Detour( method, Entries );
		Log.Write( $"speed: {Patch} installed" );
	}

	static object Entries( Func<object, string, object> orig, object self, string directory )
	{
		if ( failed )
			return orig( self, directory );

		IDictionary cache;
		try
		{
			cache = (IDictionary)cacheField.GetValue( self );
			if ( cache[directory] is { } known )
				return known;
		}
		catch ( Exception e )
		{
			failed = true;
			Speedup.Failed( Patch, e );
			return orig( self, directory );
		}

		if ( !Directory.Exists( directory ) )
			return null;

		try
		{
			// A FileInfo made from a path knows its name without asking the disk.
			var infos = new List<FileSystemInfo>();
			foreach ( var path in Directory.EnumerateFileSystemEntries( directory ) )
				infos.Add( new FileInfo( path ) );

			var entries = entriesConstructor.Invoke( [infos.ToArray()] );
			cache[directory] = entries;
			return entries;
		}
		catch ( Exception e ) when ( e is IOException or UnauthorizedAccessException )
		{
			// As the original: a folder that cannot be listed has no entries to offer.
			return null;
		}
		catch ( Exception e )
		{
			failed = true;
			Speedup.Failed( Patch, e );
			return orig( self, directory );
		}
	}
}
