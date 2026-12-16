using System.Runtime.InteropServices;
using HumanoidMocap.EditorTools.Inference;
using Microsoft.ML.OnnxRuntime;

namespace HumanoidMocap.Worker;

/// <summary>The 32 transformer blocks and final norm shared by ViTPose-H, HMR2 and WiLoR, run on the
/// graphics card through ONNX Runtime (DirectML on Windows, optional CUDA on Windows and Linux). They are
/// over 90% of the capture's work: about 0.7 s per image on a desktop CPU, about 12 ms here on a
/// Radeon RX 9070. The patch embedding, extra tokens and every model head stay in TorchSharp.
/// The graph is assembled once from the downloaded checkpoint into a cache folder (see
/// <see cref="OnnxGraph"/>); nothing converted is ever distributed. Both Windows providers use float16 products;
/// the residual stream, layer norms, softmax and GELU stay float32.</summary>
public sealed class GpuBackbone : IDisposable
{
    public const string BuilderVersion="vit-backbone-v6";
    /// <summary>What the graph takes and returns. <see cref="Tokens"/>: embedded tokens in, normalized tokens out (WiLoR,
    /// whose extra hand tokens are made in TorchSharp). <see cref="Hmr2Features"/>: a 256x192 image in, the 1024 HMR2 head
    /// features out. <see cref="Heatmaps"/>: a 256x192 image in, the 17 ViTPose joint heatmaps out.</summary>
    /// <see cref="WilorMaps"/>: WiLoR tokens in, normalized tokens plus its refinement feature maps out.
    public enum Variant{Tokens,Hmr2Features,Heatmaps,WilorMaps}
    /// <summary>A card needs this much dedicated memory; smaller or shared-memory GPUs are slower than the CPU path or run out.</summary>
    public const long MinimumDedicatedBytes=3L<<30;
    const int Width=1280,Blocks=32,Heads=16,HeadWidth=80;
    readonly InferenceSession session;readonly int inputLength;readonly long[] inputShape;readonly string inputName,outputName;readonly string[] outputNames;
    public string Adapter { get; }

    static (int Index,string Name)? chosen;static bool probed;
    /// <summary>The GPU this process uses, or null for the CPU. HUMANOID_MOCAP_DEVICE=cpu forces the CPU.</summary>
    public static (int Index,string Name)? Device
    {
        get
        {
            if(probed)return chosen;probed=true;
            if(string.Equals(Environment.GetEnvironmentVariable("HUMANOID_MOCAP_DEVICE"),"cpu",StringComparison.OrdinalIgnoreCase))return null;
#if MOCAP_CUDA
            if(CudaRuntime.Adapter is not { } index)return null;
            return chosen=(index,$"CUDA:{index}");
#else
            if(!OperatingSystem.IsWindows())return null;
            // HUMANOID_MOCAP_ADAPTER picks a DXGI adapter by index (for PCs with two GPUs, and for testing on others).
            if(int.TryParse(Environment.GetEnvironmentVariable("HUMANOID_MOCAP_ADAPTER"),out var forced)&&Dxgi.Adapters().FirstOrDefault(a=>a.Index==forced) is { Name: not null } pick)
                return chosen=(pick.Index,pick.Name);
            try{chosen=Dxgi.LargestAdapter() is { } a&&a.DedicatedBytes>=MinimumDedicatedBytes?(a.Index,a.Name):null;}
            catch(Exception){chosen=null;}
            return chosen;
#endif
        }
    }
#if WINDOWS
    internal static ulong? SelectedNvidiaLuid
    {
        get
        {
            if(Device is not { } device)return null;
            return Dxgi.Adapters(skipSoftware:true).FirstOrDefault(a=>a.Index==device.Index).NvidiaLuid;
        }
    }
#endif
    static string? failure;
    /// <summary>Stops using the graphics card for the rest of this process after it failed mid-job.</summary>
    public static void Disable(string adapter,Exception error)
    {
#if WINDOWS
        if(CudaRuntime.Active)throw new WindowsAcceleration.ProviderFailure(error);
#endif
        failure=$"{adapter}: {error.Message.Split('\n')[0].Trim()}";probed=true;chosen=null;
    }
#if MOCAP_CUDA
    const string Format="cuda-fp32";
#elif WINDOWS
    static string Format=>CudaRuntime.Active?"cuda-fp16":"directml-fp16";
#else
    const string Format="cpu";
#endif
    internal static void Configure(SessionOptions options,int index)
    {
#if WINDOWS
        if(!CudaRuntime.Active){options.AppendExecutionProvider_DML(index);return;}
        index=CudaRuntime.Adapter!.Value;
#endif
#if MOCAP_CUDA || WINDOWS
        using var provider=new OrtCUDAProviderOptions();
        provider.UpdateOptions(new(){
            ["device_id"]=index.ToString(System.Globalization.CultureInfo.InvariantCulture),
            ["use_tf32"]="0",["cudnn_conv_algo_search"]="HEURISTIC"
        });
        options.AppendExecutionProvider_CUDA(provider);
#else
        throw new PlatformNotSupportedException("No graphics provider in this build.");
#endif
    }
    public static string DeviceNote=>failure is not null?$"Vision transformers used the processor after a graphics error ({failure}).":Device is { } d?$"Vision transformers ran on the graphics card ({d.Name}, {Format}).":"Vision transformers ran on the CPU.";
    public static string? KeySuffix=>Device is null?null:Format+"-"+BuilderVersion;
    /// <summary>A GPU backbone for this checkpoint, or null when no suitable GPU is available or it fails its first run.
    /// A failure is reported once through <paramref name="report"/> and the caller falls back to the CPU.</summary>
    /// <param name="batch">Images per graphics-card pass, fixed when the session loads: DirectML runs a size left open
    /// at load about half as fast. Shorter batches are padded.</param>
    public static GpuBackbone? TryCreate(string checkpointPath,string checkpointSha256,Variant variant,int tokens,string cache,Action<string>? report,CancellationToken cancellation,int batch=1)
    {
        if(Device is not { } device)return null;
        try
        {
            var backbone=new GpuBackbone(checkpointPath,checkpointSha256,variant,tokens,cache,device,cancellation,batch);
            var probe=new float[backbone.inputLength];var random=new Random(1);for(var i=0;i<probe.Length;i++)probe[i]=(float)(random.NextDouble()-.5);
            try
            {
                if(backbone.Run(probe).All(float.IsFinite))return backbone;
                throw new ArithmeticException("Invalid graphics prediction.");
            }
            catch { backbone.Dispose();throw; }
        }
        catch(OperationCanceledException){throw;}
        catch(Exception error)
        {
            Disable(device.Name,error);
            report?.Invoke($"The graphics card ({device.Name}) could not be used ({error.Message.Split('\n')[0]}); using the processor instead");
            return null;
        }
    }
    public int Batch { get; }
    GpuBackbone(string checkpointPath,string checkpointSha256,Variant variant,int tokens,string cache,(int Index,string Name) device,CancellationToken cancellation,int batch)
    {
        if(batch<1)throw new ArgumentOutOfRangeException(nameof(batch));Batch=batch;
        if(variant is Variant.Hmr2Features or Variant.Heatmaps&&tokens!=192)throw new ArgumentException("Image input embeds 192 patches.");
        Adapter=device.Name;Directory.CreateDirectory(cache);
        var tokenInput=variant is Variant.Tokens or Variant.WilorMaps;
        inputShape=tokenInput?new long[]{1,tokens,Width}:new long[]{1,3,256,192};inputLength=(int)inputShape.Aggregate(1L,(a,b)=>a*b);
        inputName=tokenInput?"tokens":"image";outputName=variant==Variant.Heatmaps?"heatmaps":"features";
        outputNames=variant==Variant.WilorMaps?new[]{"features","low","middle","high"}:new[]{outputName};
        var format=OperatingSystem.IsWindows()?"fp16":Format;
        var stem=$"vit-h-{checkpointSha256[..16].ToLowerInvariant()}-{variant.ToString().ToLowerInvariant()}-{tokens}t-{format}-{BuilderVersion}";var graphPath=Path.Combine(cache,stem+".onnx");
        using var options=new SessionOptions{GraphOptimizationLevel=GraphOptimizationLevel.ORT_ENABLE_ALL,EnableMemoryPattern=false,ExecutionMode=ExecutionMode.ORT_SEQUENTIAL,LogSeverityLevel=OrtLoggingLevel.ORT_LOGGING_LEVEL_ERROR};
        options.AddFreeDimensionOverrideByName(OnnxGraph.Symbol,batch);
        Configure(options,device.Index);
        if(!File.Exists(graphPath))Build(checkpointPath,cache,stem,variant,tokens,cancellation);
        session=new InferenceSession(graphPath,options);
    }
    /// <summary>Embedded tokens [tokens,1280] or a CHW 256x192 image, as the variant takes; returns normalized
    /// tokens [tokens,1280], HMR2 features [1024] or heatmaps [17,64,48].</summary>

    public float[] Run(float[] input)=>RunBatch(new[]{input},new[]{outputName})[0][0];
    /// <summary>Several inputs in one pass: a graphics card fed one small image at a time sits partly idle (WiLoR's
    /// hands took 29 ms each alone). Returns, per requested output, one array per input.</summary>
    public float[][][] RunBatch(IReadOnlyList<float[]> inputs,string[]? names=null)
    {
        names??=outputNames;
        if(inputs.Count==0)return names.Select(_=>Array.Empty<float[]>()).ToArray();
        if(inputs.Any(i=>i.Length!=inputLength))throw new ArgumentException("Unexpected backbone input size.");
        var results=names.Select(_=>new float[inputs.Count][]).ToArray();
        for(var start=0;start<inputs.Count;start+=Batch)
        {
            // The session's batch is fixed; a short last batch repeats its final input and drops the extra answers.
            var flat=new float[Batch*inputLength];
            for(var i=0;i<Batch;i++)inputs[Math.Min(start+i,inputs.Count-1)].CopyTo(flat,i*inputLength);
            var shape=(long[])inputShape.Clone();shape[0]=Batch;
            using var value=OrtValue.CreateTensorValueFromMemory(flat,shape);
            using var run=new RunOptions();
            using var outputs=session.Run(run,new[]{inputName},new[]{value},names);
            for(var o=0;o<names.Length;o++)
            {
                var all=outputs[o].GetTensorDataAsSpan<float>();var each=all.Length/Batch;
                for(var i=0;i<Batch&&start+i<inputs.Count;i++)results[o][start+i]=all.Slice(i*each,each).ToArray();
            }
        }
        return results;
    }
    public void Dispose()=>session.Dispose();

    static void Build(string checkpointPath,string cache,string stem,Variant variant,int tokens,CancellationToken cancellation)
    {
        using var checkpoint=new TorchCheckpoint(checkpointPath);
        var dataName=stem+".data";var dataPartial=Path.Combine(cache,dataName+".partial");
        var free=new DriveInfo(Path.GetPathRoot(Path.GetFullPath(cache))!);
        var reduced=OperatingSystem.IsWindows();
        if(free.IsReady&&free.AvailableFreeSpace<((reduced?2L:3L)<<30))throw new IOException($"Not enough free space on {free.Name} to prepare the graphics-card model.");
        using(var data=new FileStream(dataPartial,FileMode.Create,FileAccess.Write,FileShare.None,1<<20))
        {
            var graph=new OnnxGraph(data,dataName);
            string Store(string name,float[] values,long[] shape,bool half)
            {
                if(!half||!reduced)return graph.Weight(name,OnnxGraph.Float,shape,MemoryMarshal.AsBytes(values.AsSpan()));
                var h=new ushort[values.Length];for(var i=0;i<values.Length;i++)h[i]=BitConverter.HalfToUInt16Bits((Half)values[i]);
                return graph.Weight(name,OnnxGraph.Float16,shape,MemoryMarshal.AsBytes(h.AsSpan()));
            }
            string Load(string name)
            {
                cancellation.ThrowIfCancellationRequested();
                return Store(name,checkpoint.ReadFloat(name,cancellation),checkpoint.Tensors[name].Shape.Select(v=>(long)v).ToArray(),false);
            }
            // MatMul consumes [in,out]. Tile the transpose so each destination cache
            // line is completed before advancing to the next group of columns.
            string Linear(string x,string name,bool half=true,bool valueOnly=false)
            {
                cancellation.ThrowIfCancellationRequested();
                var shape=checkpoint.Tensors[name+".weight"].Shape;int rows=shape[0],cols=shape[1];var w=checkpoint.ReadFloat(name+".weight",cancellation);
                // One-token self-attention never uses its Q or K rows.
                if(valueOnly)rows/=3;
                int offset=valueOnly?2*rows:0;
                var t=GC.AllocateUninitializedArray<float>(rows*cols);
                for(var start=0;start<cols;start+=32)
                    for(var r=0;r<rows;r++)
                        for(var c=start;c<Math.Min(start+32,cols);c++)t[c*rows+r]=w[(r+offset)*cols+c];
                var product=graph.Node("MatMul",new[]{x,Store(name+".weightT",t,new long[]{cols,rows},half)});
                if(!checkpoint.Tensors.ContainsKey(name+".bias"))return product;
                var bias=checkpoint.ReadFloat(name+".bias",cancellation);
                return graph.Node("Add",new[]{product,Store(name+".bias",valueOnly?bias[offset..]:bias,new long[]{rows},half)});
            }
            string Norm(string x,string name,float epsilon=1e-6f)=>graph.Node("LayerNormalization",new[]{x,Load(name+".weight"),Load(name+".bias")},a=>a.Int("axis",-1).Float("epsilon",epsilon));
            string LinearSingle(string x,string name)=>Linear(x,name,false);
            string Half(string x)=>reduced?graph.Node("Cast",new[]{x},a=>a.Int("to",OnnxGraph.Float16)):x;
            string Single(string x)=>reduced?graph.Node("Cast",new[]{x},a=>a.Int("to",OnnxGraph.Float)):x;

            string x;
            // The first dimension of every input and output is the batch, chosen per run.
            if(variant is Variant.Tokens or Variant.WilorMaps){graph.Input("tokens",OnnxGraph.Float,-1,tokens,Width);x="tokens";}
            else
            {
                graph.Input("image",OnnxGraph.Float,-1,3,256,192);
                x=graph.Node("Conv",new[]{"image",Load("backbone.patch_embed.proj.weight"),Load("backbone.patch_embed.proj.bias")},a=>a.Ints("kernel_shape",16,16).Ints("strides",16,16));
                x=graph.Node("Transpose",new[]{graph.Node("Reshape",new[]{x,graph.Constant(-1,Width,192)})},a=>a.Ints("perm",0,2,1));
                // The class-token position is added to every patch, as the released models do.
                var pos=checkpoint.ReadFloat("backbone.pos_embed",cancellation);var sum=new float[192*Width];
                for(var t=0;t<192;t++)for(var c=0;c<Width;c++)sum[t*Width+c]=pos[(t+1)*Width+c]+pos[c];
                x=graph.Node("Add",new[]{x,Store("pos_sum",sum,new long[]{1,192,Width},false)});
            }
            if(variant==Variant.Heatmaps)graph.Output("heatmaps",OnnxGraph.Float,-1,17,64,48);
            else if(variant==Variant.Hmr2Features)graph.Output("features",OnnxGraph.Float,-1,1024);
            else graph.Output("features",OnnxGraph.Float,-1,tokens,Width);
            if(variant==Variant.WilorMaps)
            {
                graph.Output("low",OnnxGraph.Float,-1,640,16,12);graph.Output("middle",OnnxGraph.Float,-1,320,32,24);graph.Output("high",OnnxGraph.Float,-1,160,64,48);
            }
            var scale=graph.Scalar((float)(1/Math.Sqrt(HeadWidth)),OnnxGraph.Float);
            var rootHalf=graph.Scalar((float)(1/Math.Sqrt(2)),OnnxGraph.Float);var halfScalar=graph.Scalar(.5f,OnnxGraph.Float);var one=graph.Scalar(1f,OnnxGraph.Float);
            var heads=graph.Constant(-1,tokens,Heads,HeadWidth);var flat=graph.Constant(-1,tokens,Width);
            for(var block=0;block<Blocks;block++)
            {
                var name="backbone.blocks."+block;
                var parts=graph.Node("Split",new[]{Linear(Half(Norm(x,name+".norm1")),name+".attn.qkv")},3,a=>a.Int("axis",-1));
                var q=graph.Node("Transpose",new[]{graph.Node("Reshape",new[]{parts[0],heads})},a=>a.Ints("perm",0,2,1,3));
                var k=graph.Node("Transpose",new[]{graph.Node("Reshape",new[]{parts[1],heads})},a=>a.Ints("perm",0,2,3,1));
                var v=graph.Node("Transpose",new[]{graph.Node("Reshape",new[]{parts[2],heads})},a=>a.Ints("perm",0,2,1,3));
                var logits=graph.Node("Mul",new[]{Single(graph.Node("MatMul",new[]{q,k})),scale});
                var attention=graph.Node("MatMul",new[]{Half(graph.Node("Softmax",new[]{logits},a=>a.Int("axis",-1))),v});
                attention=graph.Node("Reshape",new[]{graph.Node("Transpose",new[]{attention},a=>a.Ints("perm",0,2,1,3)),flat});
                var residual=graph.Node("Add",new[]{x,Single(Linear(attention,name+".attn.proj"))});
                var hidden=Single(Linear(Half(Norm(residual,name+".norm2")),name+".mlp.fc1"));
                // Exact GELU, x/2 (1 + erf(x/sqrt 2)), as the checkpoints were trained with.
                var erf=graph.Node("Erf",new[]{graph.Node("Mul",new[]{hidden,rootHalf})});
                var gelu=graph.Node("Mul",new[]{graph.Node("Mul",new[]{hidden,halfScalar}),graph.Node("Add",new[]{erf,one})});
                x=graph.Node("Add",new[]{residual,Single(Linear(Half(gelu),name+".mlp.fc2"))});
            }
            x=Norm(x,"backbone.last_norm");
            if(variant==Variant.Tokens)graph.Identity(x,"features");
            else if(variant==Variant.WilorMaps)
            {
                // WiLoR's refinement feature maps from the 192 image tokens, as WilorModel.Refine computes them. Float32.
                graph.Identity(x,"features");
                var image=graph.Node("Slice",new[]{x,graph.Constant(18),graph.Constant(210),graph.Constant(1)});
                image=graph.Node("Reshape",new[]{graph.Node("Transpose",new[]{image},a=>a.Ints("perm",0,2,1)),graph.Constant(-1,Width,16,12)});
                const string refine="refine_net.deconv.";
                var low=graph.Node("Conv",new[]{image,Load(refine+"first_conv.0.weight"),Load(refine+"first_conv.0.bias")},a=>a.Ints("kernel_shape",1,1));
                string Up(string input,string convolution,string norm)
                {
                    var up=graph.Node("ConvTranspose",new[]{input,Load(convolution+".weight")},a=>a.Ints("kernel_shape",4,4).Ints("strides",2,2).Ints("pads",1,1,1,1));
                    return graph.Node("Relu",new[]{graph.Node("BatchNormalization",new[]{up,Load(norm+".weight"),Load(norm+".bias"),Load(norm+".running_mean"),Load(norm+".running_var")},a=>a.Float("epsilon",1e-5f))});
                }
                graph.Identity(low,"low");
                graph.Identity(Up(low,refine+"deconv.0.0",refine+"deconv.0.1"),"middle");
                graph.Identity(Up(Up(low,refine+"deconv.1.0",refine+"deconv.1.1"),refine+"deconv.1.3",refine+"deconv.1.4"),"high");
            }
            else if(variant==Variant.Hmr2Features)
            {
                // The HMR2 head: six layers of self-attention on one query token, cross-attention onto the 192 image
                // tokens and an MLP, as VisionModel.FeatureHead. Its input token is a constant: the embedding of zero.
                const string prefix="smpl_head.transformer.";
                var bias=checkpoint.ReadFloat(prefix+"to_token_embedding.bias",cancellation);var position=checkpoint.ReadFloat(prefix+"pos_embedding",cancellation);
                var token=Store("hmr2_token",bias.Select((b,i)=>b+position[i]).ToArray(),new long[]{1,1,1024},false);
                // One query token per image: [batch,1,1024], the batch taken from the image tokens' shape.
                var batch=graph.Node("Slice",new[]{graph.Node("Shape",new[]{x}),graph.Constant(0),graph.Constant(1),graph.Constant(0)});
                var query=graph.Node("Expand",new[]{token,graph.Node("Concat",new[]{batch,graph.Constant(1,1024)},a=>a.Int("axis",0))});
                var headScale=graph.Scalar(.125f,OnnxGraph.Float);var one8=graph.Constant(-1,1,8,64);var context8=graph.Constant(-1,192,8,64);var flat512=graph.Constant(-1,1,512);
                string Attend(string q,string k,string v)
                {
                    var qh=graph.Node("Transpose",new[]{graph.Node("Reshape",new[]{q,one8})},a=>a.Ints("perm",0,2,1,3));
                    var weights=graph.Node("Softmax",new[]{graph.Node("Mul",new[]{graph.Node("MatMul",new[]{qh,k}),headScale})},a=>a.Int("axis",-1));
                    return graph.Node("Reshape",new[]{graph.Node("Transpose",new[]{graph.Node("MatMul",new[]{weights,v})},a=>a.Ints("perm",0,2,1,3)),flat512});
                }
                var h=query;
                for(var layer=0;layer<6;layer++)
                {
                    var name=prefix+"transformer.layers."+layer;
                    var ownV=Linear(Norm(h,name+".0.norm",1e-5f),name+".0.fn.to_qkv",half:false,valueOnly:true);
                    var selfAttended=graph.Node("Add",new[]{h,LinearSingle(ownV,name+".0.fn.to_out.0")});
                    var crossQ=LinearSingle(Norm(selfAttended,name+".1.norm",1e-5f),name+".1.fn.to_q");
                    var kv=graph.Node("Split",new[]{LinearSingle(x,name+".1.fn.to_kv")},2,a=>a.Int("axis",-1));
                    var crossK=graph.Node("Transpose",new[]{graph.Node("Reshape",new[]{kv[0],context8})},a=>a.Ints("perm",0,2,3,1));
                    var crossV=graph.Node("Transpose",new[]{graph.Node("Reshape",new[]{kv[1],context8})},a=>a.Ints("perm",0,2,1,3));
                    var crossAttended=graph.Node("Add",new[]{selfAttended,LinearSingle(Attend(crossQ,crossK,crossV),name+".1.fn.to_out.0")});
                    var inner=LinearSingle(Norm(crossAttended,name+".2.norm",1e-5f),name+".2.fn.net.0");
                    var geluHead=graph.Node("Mul",new[]{graph.Node("Mul",new[]{inner,halfScalar}),graph.Node("Add",new[]{graph.Node("Erf",new[]{graph.Node("Mul",new[]{inner,rootHalf})}),one})});
                    h=graph.Node("Add",new[]{crossAttended,LinearSingle(geluHead,name+".2.fn.net.3")});
                }
                graph.Identity(graph.Node("Reshape",new[]{h,graph.Constant(-1,1024)}),"features");
            }
            else
            {
                // The ViTPose head: two 4x4 stride-2 deconvolutions with batch norm and ReLU, then a 1x1 convolution. Float32.
                x=graph.Node("Reshape",new[]{graph.Node("Transpose",new[]{x},a=>a.Ints("perm",0,2,1)),graph.Constant(-1,Width,16,12)});
                for(var block=0;block<2;block++)
                {
                    var name="keypoint_head.deconv_layers.";var bn=name+(block*3+1);
                    x=graph.Node("ConvTranspose",new[]{x,Load(name+(block*3)+".weight")},a=>a.Ints("kernel_shape",4,4).Ints("strides",2,2).Ints("pads",1,1,1,1));
                    x=graph.Node("BatchNormalization",new[]{x,Load(bn+".weight"),Load(bn+".bias"),Load(bn+".running_mean"),Load(bn+".running_var")},a=>a.Float("epsilon",1e-5f));
                    x=graph.Node("Relu",new[]{x});
                }
                graph.Identity(graph.Node("Conv",new[]{x,Load("keypoint_head.final_layer.weight"),Load("keypoint_head.final_layer.bias")},a=>a.Ints("kernel_shape",1,1)),"heatmaps");
            }
            data.Flush();
            File.WriteAllBytes(Path.Combine(cache,stem+".onnx.partial"),graph.Build("vit-h-backbone"));
        }
        // The graph file appears last, so a half-written build is never mistaken for a finished one.
        File.Move(dataPartial,Path.Combine(cache,dataName),true);
        File.Move(Path.Combine(cache,stem+".onnx.partial"),Path.Combine(cache,stem+".onnx"),true);
    }

    /// <summary>Picks the DXGI adapter with the most dedicated video memory, skipping software adapters.
    /// DirectML's device index is the DXGI enumeration index.</summary>
    static class Dxgi
    {
        [DllImport("dxgi.dll")] static extern int CreateDXGIFactory1(ref Guid riid,out IntPtr factory);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int EnumAdapters1(IntPtr self,int index,out IntPtr adapter);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int GetDesc1(IntPtr self,out Desc1 desc);
        [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int ReleaseFn(IntPtr self);
        [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]
        struct Desc1
        {
            [MarshalAs(UnmanagedType.ByValTStr,SizeConst=128)] public string Description;
            public uint VendorId,DeviceId,SubSysId,Revision;public nuint DedicatedVideoMemory,DedicatedSystemMemory,SharedSystemMemory;
            public uint LuidLow;public int LuidHigh;public uint Flags;
        }
        static T Method<T>(IntPtr self,int slot) where T:Delegate=>Marshal.GetDelegateForFunctionPointer<T>(Marshal.ReadIntPtr(Marshal.ReadIntPtr(self),slot*IntPtr.Size));
        static void Release(IntPtr p){if(p!=IntPtr.Zero)Method<ReleaseFn>(p,2)(p);}
        public static (int Index,string Name,long DedicatedBytes,ulong? NvidiaLuid)? LargestAdapter()=>Adapters(skipSoftware:true).OrderByDescending(a=>a.DedicatedBytes).Cast<(int,string,long,ulong?)?>().FirstOrDefault();
        /// <summary>Every DXGI adapter with its index, name and dedicated memory.</summary>
        public static List<(int Index,string Name,long DedicatedBytes,ulong? NvidiaLuid)> Adapters(bool skipSoftware=false)
        {
            var list=new List<(int,string,long,ulong?)>();
            var iid=new Guid("770aae78-f26f-4dba-a829-253c83d1b387");
            if(CreateDXGIFactory1(ref iid,out var factory)<0)return list;
            try
            {
                // IDXGIFactory1::EnumAdapters1 is slot 12; IDXGIAdapter1::GetDesc1 is slot 10.
                for(var i=0;Method<EnumAdapters1>(factory,12)(factory,i,out var adapter)>=0;i++)
                {
                    try
                    {
                        if(Method<GetDesc1>(adapter,10)(adapter,out var desc)<0)continue;
                        if(skipSoftware&&(desc.Flags&2)!=0)continue; // DXGI_ADAPTER_FLAG_SOFTWARE
                        var luid=((ulong)(uint)desc.LuidHigh<<32)|desc.LuidLow;
                        list.Add((i,desc.Description.Trim(),(long)desc.DedicatedVideoMemory,desc.VendorId==0x10DE?luid:null));
                    }
                    finally{Release(adapter);}
                }
            }
            finally{Release(factory);}
            return list;
        }
    }
}
