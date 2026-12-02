using System.Collections;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;

namespace Toolgun.Hook.Speed;

/// <summary>
/// With TOOLGUN_SPEED_VERIFY set, writes what the editor ended up with beside the log, so a
/// launch with the patches can be compared line by line with one without: every project
/// assembly loaded (name, version, module version id, and a hash of its types and their
/// members) and every asset the asset system knows (path, type, guid).
/// </summary>
internal static class Verify
{
	internal static readonly bool Wanted = !string.IsNullOrEmpty( Environment.GetEnvironmentVariable( "TOOLGUN_SPEED_VERIFY" ) );

	internal static void Write( Assembly tools )
	{
		if ( !Wanted )
			return;

		try
		{
			var stem = Environment.GetEnvironmentVariable( "TOOLGUN_HOOK_LOG" ) ?? Path.Combine( Path.GetTempPath(), "toolgun-hook" );
			File.WriteAllLines( stem + ".assemblies.txt", Assemblies() );
			File.WriteAllLines( stem + ".assets.txt", Assets( tools ) );
			Log.Write( $"speed: verify lists written beside {stem}" );
		}
		catch ( Exception e )
		{
			Log.Write( $"speed: verify lists not written: {e}" );
		}
	}

	static List<string> Assemblies()
	{
		const BindingFlags All = BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly;
		var lines = new List<string>();
		foreach ( var assembly in AppDomain.CurrentDomain.GetAssemblies() )
		{
			var name = assembly.GetName();
			if ( name.Name is null || !name.Name.StartsWith( "package.", StringComparison.OrdinalIgnoreCase ) )
				continue;

			Type[] types;
			try { types = assembly.GetTypes(); }
			catch ( ReflectionTypeLoadException e ) { types = Array.FindAll( e.Types, t => t is not null ); }

			var members = new List<string>();
			foreach ( var type in types )
			{
				members.Add( type.FullName );
				foreach ( var member in type.GetMembers( All ) )
					members.Add( $"{type.FullName}::{member.MemberType} {member}" );
			}
			members.Sort( StringComparer.Ordinal );
			var hash = Convert.ToHexString( SHA256.HashData( Encoding.UTF8.GetBytes( string.Join( '\n', members ) ) ) )[..16];
			lines.Add( $"{name.Name}|types {types.Length}|members {members.Count}|shape {hash}|version {name.Version}|mvid {assembly.ManifestModule.ModuleVersionId}" );
		}
		lines.Sort( StringComparer.Ordinal );
		return lines;
	}

	static List<string> Assets( Assembly tools )
	{
		var lines = new List<string>();
		var all = tools.GetType( "Editor.AssetSystem" )?.GetProperty( "All", Speedup.Statics )?.GetValue( null ) as IEnumerable;
		if ( all is null )
			return lines;

		PropertyInfo path = null, type = null, extension = null, guid = null;
		foreach ( var asset in all )
		{
			path ??= asset.GetType().GetProperty( "RelativePath" );
			type ??= asset.GetType().GetProperty( "AssetType" );
			guid ??= asset.GetType().GetProperty( "Guid" );
			var assetType = type?.GetValue( asset );
			extension ??= assetType?.GetType().GetProperty( "FileExtension" );
			lines.Add( $"{path?.GetValue( asset )}|{(assetType is null ? null : extension?.GetValue( assetType ))}|{guid?.GetValue( asset )}" );
		}
		lines.Sort( StringComparer.Ordinal );
		return lines;
	}
}
