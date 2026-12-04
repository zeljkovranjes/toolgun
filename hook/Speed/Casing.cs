using System.Reflection;
using Mono.Cecil.Cil;
using MonoMod.Cil;
using MonoMod.RuntimeDetour;

namespace Toolgun.Hook.Speed;

/// <summary>
/// Linux only. s&amp;box finds files whatever their case by listing each folder once
/// (Sandbox.CaseInsensitivePhysicalFileSystem.GetDirectoryEntries). It only needs the names,
/// but lists with DirectoryInfo.GetFileSystemInfos, which also asks the disk about every
/// single entry - one more round trip per file, for the tens of thousands of files the asset
/// system resolves at startup. This patch changes that one call into a listing by name alone;
/// the rest of the method - what is cached, when a listing is read again or dropped - runs as
/// s&amp;box wrote it. Two shapes are known: GetDirectoryEntries(string) (s&amp;box 26.12 and
/// sbox-public before December 2026) and GetDirectoryEntries(ReadOnlySpan&lt;char&gt;, bool missed),
/// which also lists a folder again once its time moved; both list exactly once.
/// </summary>
internal static class Casing
{
	const string Patch = "casing";

	// Kept so the change lives as long as the program.
	static ILHook hook;

	static readonly MethodInfo listing = typeof( DirectoryInfo ).GetMethod( nameof( DirectoryInfo.GetFileSystemInfos ), Type.EmptyTypes );

	internal static void Install( Assembly filesystem )
	{
		if ( !OperatingSystem.IsLinux() )
			return;

		var type = filesystem.GetType( "Sandbox.CaseInsensitivePhysicalFileSystem" );
		var entries = type?.GetNestedType( "DirectoryEntries", BindingFlags.NonPublic | BindingFlags.Public );
		var methods = type?.GetMethods( Speedup.Instance ).Where( x => x.Name == "GetDirectoryEntries" ).ToArray();
		if ( entries is null || methods is not [{ } method] || method.ReturnType != entries || method.GetParameters() is not [{ } first, ..]
			|| (first.ParameterType != typeof( string ) && first.ParameterType != typeof( ReadOnlySpan<char> )) )
		{
			Speedup.Skipped( Patch, "CaseInsensitivePhysicalFileSystem.GetDirectoryEntries(string or ReadOnlySpan<char>) returning DirectoryEntries" );
			return;
		}

		var calls = 0;
		hook = Detours.IL( method, il =>
		{
			calls = il.Instrs.Count( static x => x.MatchCallOrCallvirt( listing ) );
			if ( calls != 1 )
				return;

			var cursor = new ILCursor( il );
			cursor.GotoNext( static x => x.MatchCallOrCallvirt( listing ) );
			cursor.Next.OpCode = OpCodes.Call;
			cursor.Next.Operand = il.Import( typeof( Casing ).GetMethod( nameof( Names ), BindingFlags.Static | BindingFlags.NonPublic ) );
		} );

		if ( calls != 1 )
		{
			// Nothing was changed: the copy runs as the original does. Taken out so it costs nothing.
			hook.Dispose();
			hook = null;
			Speedup.Skipped( Patch, $"the one DirectoryInfo.GetFileSystemInfos() of CaseInsensitivePhysicalFileSystem.GetDirectoryEntries (it has {calls})" );
			return;
		}

		Log.Write( $"speed: {Patch} installed" );
	}

	/// <summary>
	/// What DirectoryInfo.GetFileSystemInfos() lists, with the same options and the same
	/// exceptions, made from the names alone: a FileInfo made from a path knows its name without
	/// asking the disk, and the names are all GetDirectoryEntries reads of them.
	/// </summary>
	static FileSystemInfo[] Names( DirectoryInfo directory )
	{
		var infos = new List<FileSystemInfo>();
		foreach ( var path in Directory.EnumerateFileSystemEntries( directory.FullName ) )
			infos.Add( new FileInfo( path ) );
		return infos.ToArray();
	}
}
