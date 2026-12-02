using System.Reflection;
using System.Runtime.InteropServices;

namespace Toolgun.Hook.Mac;

/// <summary>
/// Fixes for s&amp;box's Windows build under Wine on macOS, where Vulkan is MoltenVK on Metal.
/// They apply there only: on Windows, and under Proton on Linux, s&amp;box runs as shipped.
/// </summary>
internal static class Wine
{
	static int started;

	/// <summary>
	/// Called for every assembly that loads. The fixes go in when Sandbox.Engine loads: s&amp;box has
	/// set up where its assemblies (MonoMod among them) load from by then, and the engine has not
	/// started its renderer yet.
	/// </summary>
	internal static void Loaded( Assembly assembly, string name )
	{
		if ( name != "Sandbox.Engine" || Interlocked.Exchange( ref started, 1 ) != 0 )
			return;
		try
		{
			var host = HostSystem();
			if ( host != "Darwin" )
				return;
			Log.Write( "mac: under Wine on macOS" );
			GizmoLines.Install( assembly );
			OfflineSteam.Install( assembly );
			// Every Vulkan call of the program ends in winevulkan, whatever loader it goes
			// through; loading it early is harmless, as the program's own Vulkan loads it anyway.
			if ( !NativeLibrary.TryLoad( "winevulkan.dll", out var vulkan ) )
			{
				Log.Write( "mac: Vulkan fixes skipped: no winevulkan.dll" );
				return;
			}
			VulkanLimits.Install( vulkan );
			FailedPipelines.Install( vulkan );
		}
		catch ( Exception e )
		{
			Log.Write( $"mac: fixes not made, s&box runs as shipped: {e}" );
		}
	}

	[UnmanagedFunctionPointer( CallingConvention.Cdecl )]
	delegate void HostVersion( out IntPtr sysname, out IntPtr release );

	/// <summary>
	/// The system Wine runs on (Darwin, Linux), from Wine's own ntdll export; null on Windows.
	/// </summary>
	static string HostSystem()
	{
		if ( !OperatingSystem.IsWindows() )
			return null;
		var ntdll = NativeLibrary.Load( "ntdll.dll" );
		if ( !NativeLibrary.TryGetExport( ntdll, "wine_get_host_version", out var export ) )
			return null;
		Marshal.GetDelegateForFunctionPointer<HostVersion>( export )( out var sysname, out _ );
		return Marshal.PtrToStringAnsi( sysname );
	}
}
