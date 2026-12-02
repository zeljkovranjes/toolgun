using System.Runtime.InteropServices;
using MonoMod.RuntimeDetour;

namespace Toolgun.Hook.Mac;

/// <summary>
/// s&amp;box's renderer refuses a GPU that reports fewer than 65536 sampled images or 2048 samplers
/// in one descriptor set ("maxDescriptorSetSampledImages: 640 does not meet requirements 65536").
/// MoltenVK reports its per-stage Metal counts times five (640 and 80), though Apple GPUs bind
/// them from argument buffers (Tier 2) with no such limit; its update-after-bind limits, which
/// s&amp;box's bindless sets use, are already a million. So on an Apple GPU the two limits are raised
/// where every Vulkan call of the program ends: Wine's winevulkan. Other GPUs are left alone.
/// </summary>
internal static class VulkanLimits
{
	const uint AppleVendor = 0x106B;
	const uint SampledImages = 1_000_000;
	const uint Samplers = 2048;

	// VkPhysicalDeviceProperties on x64: vendorID at 8; limits (VkPhysicalDeviceLimits) at 296,
	// after the 256-byte name and 16-byte cache UUID, aligned to 8. In the limits,
	// maxDescriptorSetSamplers is at 96 and maxDescriptorSetSampledImages at 116.
	const int VendorId = 8;
	const int DescriptorSetSamplers = 296 + 96;
	const int DescriptorSetSampledImages = 296 + 116;
	// VkPhysicalDeviceProperties2: sType and pNext, then the properties.
	const int Properties2 = 16;

	[UnmanagedFunctionPointer( CallingConvention.Winapi )]
	delegate void GetProperties( IntPtr device, IntPtr properties );

	delegate void GetPropertiesHook( GetProperties orig, IntPtr device, IntPtr properties );

	// Kept so the detours live as long as the program.
	static readonly List<NativeHook> hooks = new();
	static int raised;

	internal static void Install()
	{
		// Loading winevulkan early is harmless: the program's own Vulkan loads it anyway.
		if ( !NativeLibrary.TryLoad( "winevulkan.dll", out var vulkan ) )
		{
			Log.Write( "mac: Vulkan limits skipped: no winevulkan.dll" );
			return;
		}
		Detour( vulkan, "vkGetPhysicalDeviceProperties", After );
		Detour( vulkan, "vkGetPhysicalDeviceProperties2", After2 );
		Detour( vulkan, "vkGetPhysicalDeviceProperties2KHR", After2 );
	}

	static void Detour( IntPtr library, string name, GetPropertiesHook hook )
	{
		if ( !NativeLibrary.TryGetExport( library, name, out var function ) )
		{
			Log.Write( $"mac: Vulkan limits: winevulkan has no {name}" );
			return;
		}
		hooks.Add( new NativeHook( function, hook ) );
		Log.Write( $"mac: Vulkan limits installed on {name}" );
	}

	static void After( GetProperties orig, IntPtr device, IntPtr properties )
	{
		orig( device, properties );
		Raise( properties );
	}

	static void After2( GetProperties orig, IntPtr device, IntPtr properties )
	{
		orig( device, properties );
		if ( properties != IntPtr.Zero )
			Raise( properties + Properties2 );
	}

	static void Raise( IntPtr properties )
	{
		if ( properties == IntPtr.Zero || (uint)Marshal.ReadInt32( properties, VendorId ) != AppleVendor )
			return;
		var images = (uint)Marshal.ReadInt32( properties, DescriptorSetSampledImages );
		var samplers = (uint)Marshal.ReadInt32( properties, DescriptorSetSamplers );
		if ( images >= SampledImages && samplers >= Samplers )
			return;
		Marshal.WriteInt32( properties, DescriptorSetSampledImages, (int)Math.Max( images, SampledImages ) );
		Marshal.WriteInt32( properties, DescriptorSetSamplers, (int)Math.Max( samplers, Samplers ) );
		if ( Interlocked.Exchange( ref raised, 1 ) == 0 )
			Log.Write( $"mac: Vulkan limits raised: sampled images per set {images} to {SampledImages}, samplers {samplers} to {Samplers}" );
	}
}
