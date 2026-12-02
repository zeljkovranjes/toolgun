using System.Runtime.InteropServices;
using MonoMod.RuntimeDetour;

namespace Toolgun.Hook.Mac;

/// <summary>
/// MoltenVK cannot build some of s&amp;box's pipelines (shaders written around a geometry shader,
/// which Metal lacks; see GizmoLines) and fails them with VK_ERROR_INITIALIZATION_FAILED. The
/// engine asks again every frame, ten times, and each ask is a full shader translation in
/// MoltenVK: some fifteen failed builds a second on an M1. A pipeline that failed so is
/// remembered by its shader modules, layout and render pass, and later asks for it fail at once
/// without going down to MoltenVK. Nothing is cut short before it has failed once.
/// </summary>
internal static class FailedPipelines
{
	const int InitializationFailed = -3;

	// VkGraphicsPipelineCreateInfo on x64: stageCount at 20, pStages at 24, layout at 104,
	// renderPass at 112, subpass at 120. VkPipelineShaderStageCreateInfo: stage at 20, module at
	// 24, 48 bytes in all.
	const int StageCount = 20;
	const int Stages = 24;
	const int Layout = 104;
	const int RenderPass = 112;
	const int Subpass = 120;
	const int Stage = 20;
	const int Module = 24;
	const int StageInfoSize = 48;

	[UnmanagedFunctionPointer( CallingConvention.Winapi )]
	delegate int CreatePipelines( IntPtr device, IntPtr cache, uint count, IntPtr createInfos, IntPtr allocator, IntPtr pipelines );

	delegate int CreatePipelinesHook( CreatePipelines orig, IntPtr device, IntPtr cache, uint count, IntPtr createInfos, IntPtr allocator, IntPtr pipelines );

	// Kept so the detour lives as long as the program.
	static NativeHook hook;
	static readonly HashSet<HashCode128> failed = new();
	static long skipped;

	internal static void Install( IntPtr vulkan )
	{
		if ( !NativeLibrary.TryGetExport( vulkan, "vkCreateGraphicsPipelines", out var function ) )
		{
			Log.Write( "mac: failed pipelines: winevulkan has no vkCreateGraphicsPipelines" );
			return;
		}
		hook = new NativeHook( function, new CreatePipelinesHook( Create ) );
		Log.Write( "mac: failed pipelines are remembered" );
	}

	static int Create( CreatePipelines orig, IntPtr device, IntPtr cache, uint count, IntPtr createInfos, IntPtr allocator, IntPtr pipelines )
	{
		// Only a batch of one is decided here, so a good pipeline never fails with a bad one.
		if ( count != 1 )
			return orig( device, cache, count, createInfos, allocator, pipelines );

		var key = Key( device, createInfos );
		lock ( failed )
		{
			if ( failed.Contains( key ) )
			{
				Marshal.WriteIntPtr( pipelines, IntPtr.Zero );
				if ( ++skipped == 1 )
					Log.Write( "mac: a pipeline MoltenVK failed is asked for again; it now fails without a rebuild" );
				return InitializationFailed;
			}
		}

		var result = orig( device, cache, count, createInfos, allocator, pipelines );
		if ( result == InitializationFailed )
		{
			lock ( failed )
			{
				if ( failed.Add( key ) )
					Log.Write( $"mac: MoltenVK failed a pipeline ({StageBits( createInfos )}); {failed.Count} remembered" );
			}
		}
		return result;
	}

	readonly record struct HashCode128( long High, long Low );

	// The pipeline's device, shader modules and stages, layout, render pass and subpass.
	static HashCode128 Key( IntPtr device, IntPtr createInfo )
	{
		var high = new HashCode();
		var low = new HashCode();
		high.Add( device );
		low.Add( Marshal.ReadIntPtr( createInfo, Layout ) );
		low.Add( Marshal.ReadIntPtr( createInfo, RenderPass ) );
		low.Add( Marshal.ReadInt32( createInfo, Subpass ) );
		var stages = Marshal.ReadIntPtr( createInfo, Stages );
		var stageCount = Marshal.ReadInt32( createInfo, StageCount );
		for ( var i = 0; i < stageCount; i++ )
		{
			high.Add( Marshal.ReadInt32( stages, i * StageInfoSize + Stage ) );
			low.Add( Marshal.ReadIntPtr( stages, i * StageInfoSize + Module ) );
		}
		return new( high.ToHashCode(), low.ToHashCode() );
	}

	// The stage bits of a pipeline, for the log: 0x1 vertex, 0x8 geometry, 0x10 fragment.
	static string StageBits( IntPtr createInfo )
	{
		var stages = Marshal.ReadIntPtr( createInfo, Stages );
		var stageCount = Marshal.ReadInt32( createInfo, StageCount );
		var bits = 0;
		for ( var i = 0; i < stageCount; i++ )
			bits |= Marshal.ReadInt32( stages, i * StageInfoSize + Stage );
		return $"stages 0x{bits:x}";
	}
}
