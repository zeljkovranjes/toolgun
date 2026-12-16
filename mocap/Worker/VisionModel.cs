// ViT backbone adapted from OpenMMLab code in GVHMR.
// Copyright (c) OpenMMLab. All rights reserved. See ../Inference/Gvhmr.LICENSE.
using HumanoidMocap.EditorTools.Inference;
using System.Runtime.InteropServices;
using TorchSharp;
using static TorchSharp.torch;
using F=TorchSharp.torch.nn.functional;

namespace HumanoidMocap.Worker;

/// <summary>C# inference for the exact HMR2 feature and ViTPose-H checkpoints used by GVHMR.
/// Native LibTorch operators with optional graphics acceleration. No Python interpreter or IPC.
/// Source: GVHMR ee960bb6 network/hmr2 and utils/preproc/vitpose_pytorch.</summary>
public sealed class VisionModel : IDisposable
{
    public enum Kind{Hmr2Features,VitPoseHeatmaps}
    readonly Dictionary<string,Tensor> weights=new(StringComparer.Ordinal);
    readonly Kind kind;bool disposed;int running;GpuBackbone? gpu;
    RadeonVision? radeon;
    // LibTorch on Apple silicon includes Metal Performance Shaders. Keep the
    // transformer resident; only embedded crops and final tokens cross devices.
    static string? metalFailure;
    internal static bool MetalEnabled => OperatingSystem.IsMacOS() && RuntimeInformation.ProcessArchitecture==Architecture.Arm64
        && metalFailure is null && Environment.GetEnvironmentVariable("HUMANOID_MOCAP_DEVICE") is null or "auto" or "metal";
    internal static string? MetalStatus => metalFailure ?? (MetalEnabled ? "ViTPose and HMR2 ran on Apple Metal (MPS FP32)." : null);
    bool metal;
    readonly string checkpointPath;readonly Action<string>? report;
    /// <summary>The graphics card running the transformer blocks, or "CPU".</summary>
    public string Device=>gpu?.Adapter??(metal?"Apple Metal":radeon is null?"CPU":"Radeon OpenCL");
    /// <summary>Numeric type of the 32 backbone blocks' matrix products; see <see cref="WilorModel.ChoosePrecision"/>.</summary>
    public string Precision { get; }
    /// <param name="gpuCache">Cache for graphics-card graphs. OpenCL and Metal need no graph files.</param>
    /// <param name="batch">Images per graphics-card pass for <see cref="RunBatch"/>: about a quarter faster per image from two up.</param>
    public VisionModel(string checkpointPath,Kind kind,CancellationToken cancellation=default,Action<int,int>? loading=null,string? precision=null,string? gpuCache=null,Action<string>? report=null,int batch=1)
    {
        this.kind=kind;this.checkpointPath=checkpointPath;this.report=report;Precision=precision??WilorModel.ChoosePrecision();
        if(Precision is not (WilorModel.Float32 or WilorModel.BFloat16))throw new ArgumentException("Unsupported vision precision.");
        var expected=kind==Kind.Hmr2Features?"2dcf79638109781d1ae5f5c44fee5f55bc83291c210653feead9b7f04fa6f20e":"50e33f4077ef2a6bcfd7110c58742b24c5859b7798fb0eedd6d2215e0a8980bc";
        if(!FileChecksum.Matches(checkpointPath,expected))throw new InvalidDataException("Vision checkpoint checksum mismatch.");
        if(gpuCache is not null)gpu=GpuBackbone.TryCreate(checkpointPath,expected,kind==Kind.VitPoseHeatmaps?GpuBackbone.Variant.Heatmaps:GpuBackbone.Variant.Hmr2Features,192,gpuCache,report,cancellation,batch);
        // With a GPU the whole network, head included, lives there; nothing is loaded here unless it fails.
        if(gpu is null)
        {
            metal=MetalEnabled;
            try { LoadProcessorWeights(cancellation,loading); }
            catch(Exception error) when(metal && error is not (OperationCanceledException or InvalidDataException or IOException))
            {
                UseProcessor(error,cancellation);
            }
        }
    }
    void UseProcessor(Exception error,CancellationToken cancellation)
    {
        metal=false;
        metalFailure=$"Apple Metal unavailable ({error.Message.Split('\n')[0]}); using CPU vision.";
        report?.Invoke(metalFailure);
        ClearWeights();
        LoadProcessorWeights(cancellation);
    }
    void ClearWeights()
    {
        foreach(var weight in weights.Values)weight.Dispose();
        weights.Clear();
    }
    void LoadProcessorWeights(CancellationToken cancellation,Action<int,int>? loading=null)
    {
        static bool BlockMatrix(string name)=>name.StartsWith("backbone.blocks.")&&(name.Contains(".attn.qkv.")||name.Contains(".attn.proj.")||name.Contains(".mlp.fc1.")||name.Contains(".mlp.fc2."));
        using var checkpoint=new TorchCheckpoint(checkpointPath);
        if(RadeonVision.Enabled)
        {
            try
            {
                using var prepared=PreparedWeights.Open(checkpointPath,kind==Kind.Hmr2Features?PreparedWeights.Hmr:PreparedWeights.Pose);
                radeon=new RadeonVision(checkpoint,prepared,cancellation);
                report?.Invoke("Radeon OpenCL · FP32 vision");
            }
            catch(Exception error) when(error is not OperationCanceledException)
            {
                RadeonVision.Disable(error);
                report?.Invoke(RadeonVision.Status!);
            }
        }
        var required=checkpoint.Tensors.Where(p=>p.Key.StartsWith("backbone.")||p.Key.StartsWith(kind==Kind.Hmr2Features?"smpl_head.transformer.":"keypoint_head.")).ToArray();
        using var decoder=kind==Kind.Hmr2Features?PreparedWeights.Open(checkpointPath,PreparedWeights.Decoder):null;
        try
        {
            var count=0;
            foreach(var (name,info) in required)
            {
                cancellation.ThrowIfCancellationRequested();
                using var scope=NewDisposeScope();
                if(radeon!=null && name.StartsWith("backbone.blocks.",StringComparison.Ordinal) || weights.ContainsKey(name))continue;
                var valueOnly=name.EndsWith(".0.fn.to_qkv.weight",StringComparison.Ordinal);
                var shape=info.Shape.Select(v=>(long)v).ToArray();
                if(valueOnly && decoder!=null)shape[0]/=3;
                var shaped=empty(shape,dtype:ScalarType.Float32,device:CPU);
                var values=MemoryMarshal.Cast<byte,float>(shaped.bytes);
                if(valueOnly && decoder!=null)decoder.Read(name,values);
                else checkpoint.ReadInto(info,values,cancellation);
                foreach(var value in values)
                    if(!float.IsFinite(value))throw new InvalidDataException("Non-finite vision weights.");
                // A single decoder token has softmax([x]) = [1]. Only V can
                // contribute. Keep the last third of the QKV projection.
                var weight=valueOnly && decoder==null
                    ?shaped.slice(0,1024,1536,1).clone()
                    :metal&&name.StartsWith("backbone.blocks.",StringComparison.Ordinal)?shaped.to(MPS)
                    :Precision==WilorModel.BFloat16&&BlockMatrix(name)?shaped.to(ScalarType.BFloat16):shaped;
                weights.Add(name,weight.DetachFromDisposeScope());
                loading?.Invoke(++count,required.Length);
            }
            if(metal)report?.Invoke("Apple Metal · MPS FP32 vision");
        }
        catch{ClearWeights();radeon?.Dispose();radeon=null;throw;}
    }
    Tensor Weight(string name)=>weights.TryGetValue(name,out var value)?value:throw new InvalidDataException("Missing vision weight: "+name);
    Tensor Linear(Tensor x,string name)=>F.linear(x,Weight(name+".weight"),weights.GetValueOrDefault(name+".bias"));
    Tensor BlockLinear(Tensor x,string name)=>Linear(metal||Precision==WilorModel.Float32?x:x.to(ScalarType.BFloat16),name);
    Tensor Norm(Tensor x,string name,int width,double epsilon)=>F.layer_norm(x,new long[]{width},Weight(name+".weight"),Weight(name+".bias"),epsilon);
    /// <summary>Process the original and mirrored pose, or up to four HMR crops, in one backbone pass.</summary>
    public float[][] RunBatch(IReadOnlyList<float[]> images,CancellationToken cancellation=default)
    {
        ObjectDisposedException.ThrowIf(disposed,this);
        if(gpu is not null&&images.Count>0)
        {
            if(images.Any(i=>i.Length!=3*256*192||i.Any(v=>!float.IsFinite(v))))throw new ArgumentException("Vision input must be finite RGB CHW 256x192.");
            if(Interlocked.Exchange(ref running,1)!=0)throw new InvalidOperationException("Vision model already running.");
            try
            {
                var onCard=gpu.RunBatch(images,new[]{kind==Kind.VitPoseHeatmaps?"heatmaps":"features"})[0];
                if(onCard.Any(o=>o.Any(v=>!float.IsFinite(v))))throw new ArithmeticException("Non-finite graphics-card prediction.");
                return onCard;
            }
            catch(Exception error) when(error is not OperationCanceledException)
            {
                report?.Invoke($"The graphics card failed ({error.Message.Split('\n')[0]}); continuing on the processor");
                GpuBackbone.Disable(gpu.Adapter,error);gpu.Dispose();gpu=null;LoadProcessorWeights(cancellation);
            }
            finally{Volatile.Write(ref running,0);}
        }
        if(images.Count<2||images.Count>4)return images.Select(i=>Run(i,cancellation)).ToArray();
        if(Interlocked.Exchange(ref running,1)!=0)throw new InvalidOperationException("Vision model already running.");
        try{return RunProcessor(images,cancellation,null);}
        finally{Volatile.Write(ref running,0);}
    }
    public float[] Run(float[] image,CancellationToken cancellation=default,Action<string>? progress=null)
    {
        ObjectDisposedException.ThrowIf(disposed,this);
        if(image.Length!=3*256*192||image.Any(v=>!float.IsFinite(v)))throw new ArgumentException("Vision input must be finite RGB CHW 256x192.");
        if(Interlocked.Exchange(ref running,1)!=0)throw new InvalidOperationException("Vision model already running.");
        try
        {
            if(gpu is not null)
            {
                try
                {
                    var onCard=gpu.Run(image);
                    if(onCard.Any(v=>!float.IsFinite(v)))throw new ArithmeticException("Non-finite graphics-card prediction.");
                    return onCard;
                }
                catch(Exception error) when(error is not OperationCanceledException)
                {
                    // A driver reset or lost device mid-job: finish on the processor rather than fail the capture.
                    report?.Invoke($"The graphics card failed ({error.Message.Split('\n')[0]}); continuing on the processor");
                    GpuBackbone.Disable(gpu.Adapter,error);gpu.Dispose();gpu=null;LoadProcessorWeights(cancellation);
                }
            }
            return RunProcessor(new[]{image},cancellation,progress)[0];
        }
        finally{Volatile.Write(ref running,0);}
    }
    float[][] RunProcessor(IReadOnlyList<float[]> images,CancellationToken cancellation,Action<string>? progress)
    {
            using var noGrad=no_grad();using var scope=NewDisposeScope();
            // Keep the convolution and head per image: the feature head attends
            // to one frame only. A separate batch axis isolates attention maps.
            var batch=images.Count;
            var tokens=new Tensor[batch];
            for(var i=0;i<batch;i++)
            {
                cancellation.ThrowIfCancellationRequested();
                var image=images[i];
                if(image.Length!=3*256*192||image.Any(v=>!float.IsFinite(v)))throw new ArgumentException("Vision input must be finite RGB CHW 256x192.");
                var pixels=tensor(image).reshape(1,3,256,192);
                var patches=F.conv2d(pixels,Weight("backbone.patch_embed.proj.weight"),Weight("backbone.patch_embed.proj.bias"),strides:new long[]{16,16});
                tokens[i]=patches.flatten(2).transpose(1,2);
            }
            var x=(batch==1?tokens[0]:cat(tokens,0))+Weight("backbone.pos_embed").slice(1,1,193,1)+Weight("backbone.pos_embed").slice(1,0,1,1);
            if(radeon!=null)
            {
                try
                {
                    x=x.contiguous();
                    radeon.Run(x.bytes,cancellation);
                }
                catch(Exception error) when(error is not OperationCanceledException)
                {
                    RadeonVision.Disable(error);
                    report?.Invoke(RadeonVision.Status!);
                    radeon.Dispose();radeon=null;
                    LoadProcessorWeights(cancellation);
                    return RunProcessor(images,cancellation,progress);
                }
            }
            else if(metal)
            {
                try
                {
                    x=Transformer(x.to(MPS),batch,cancellation,progress).cpu();
                    if(!x.isfinite().all().item<bool>())throw new ArithmeticException("Non-finite Metal prediction.");
                }
                catch(Exception error) when(error is not OperationCanceledException)
                {
                    UseProcessor(error,cancellation);
                    return RunProcessor(images,cancellation,progress);
                }
            }
            else x=Transformer(x,batch,cancellation,progress);
            x=Norm(x,"backbone.last_norm",1280,1e-6);
            var result=new float[batch][];
            for(var i=0;i<batch;i++)
            {
                cancellation.ThrowIfCancellationRequested();
                using var head=NewDisposeScope();
                var sample=x.slice(0,i,i+1,1);
                var output=kind==Kind.Hmr2Features?FeatureHead(sample,cancellation):HeatmapHead(sample);
                result[i]=output.contiguous().data<float>().ToArray();
                if(result[i].Any(v=>!float.IsFinite(v)))throw new ArithmeticException("Non-finite vision prediction.");
            }
            return result;
    }
    Tensor Transformer(Tensor x,int batch,CancellationToken cancellation,Action<string>? progress)
    {
            for(var block=0;block<32;block++)
            {
                cancellation.ThrowIfCancellationRequested();using var blockScope=NewDisposeScope();
                // Layer norms, softmax and the residual stream stay float32 at either precision.
                var name="backbone.blocks."+block;var qkv=BlockLinear(Norm(x,name+".norm1",1280,1e-6),name+".attn.qkv").reshape(batch,192,3,16,80).permute(2,0,3,1,4);
                var q=qkv.select(0,0)*(float)(1/Math.Sqrt(80));var k=qkv.select(0,1);var v=qkv.select(0,2);
                var attention=q.matmul(k.transpose(-2,-1)).to(ScalarType.Float32).softmax(-1).to(v.dtype).matmul(v).transpose(1,2).reshape(batch,192,1280);
                var residual=x+BlockLinear(attention,name+".attn.proj").to(ScalarType.Float32);
                var mlp=BlockLinear(F.gelu(BlockLinear(Norm(residual,name+".norm2",1280,1e-6),name+".mlp.fc1")),name+".mlp.fc2").to(ScalarType.Float32);
                var previous=x;x=(residual+mlp).MoveToOuterDisposeScope();previous.Dispose();progress?.Invoke($"Vision transformer {block+1}/32");
            }
            return x;
    }
    Tensor FeatureHead(Tensor context,CancellationToken cancellation)
    {
        const string prefix="smpl_head.transformer.";
        var x=Weight(prefix+"to_token_embedding.bias")+Weight(prefix+"pos_embedding");
        for(var block=0;block<6;block++)
        {
            cancellation.ThrowIfCancellationRequested();using var layer=NewDisposeScope();var name=prefix+"transformer.layers."+block;
            var value=Linear(Norm(x,name+".0.norm",1024,1e-5),name+".0.fn.to_qkv");
            var sa=x+Linear(value,name+".0.fn.to_out.0");
            var q=Linear(Norm(sa,name+".1.norm",1024,1e-5),name+".1.fn.to_q").reshape(1,1,8,64).transpose(1,2);
            var kv=Linear(context,name+".1.fn.to_kv");
            var k=kv.slice(-1,0,512,1).reshape(1,192,8,64).transpose(1,2);
            var v=kv.slice(-1,512,1024,1).reshape(1,192,8,64).transpose(1,2);
            var attention=(q.matmul(k.transpose(-2,-1))*.125f).softmax(-1).matmul(v).transpose(1,2).reshape(1,1,512);
            var ca=sa+Linear(attention,name+".1.fn.to_out.0");
            var mlp=Linear(F.gelu(Linear(Norm(ca,name+".2.norm",1024,1e-5),name+".2.fn.net.0")),name+".2.fn.net.3");
            var previous=x;x=(ca+mlp).MoveToOuterDisposeScope();previous.Dispose();
        }
        return x.reshape(1024);
    }
    Tensor HeatmapHead(Tensor tokens)
    {
        var x=tokens.transpose(1,2).reshape(1,1280,16,12);
        for(var block=0;block<2;block++)
        {
            var name="keypoint_head.deconv_layers.";
            x=F.conv_transpose2d(x,Weight(name+(block*3)+".weight"),strides:new long[]{2,2},padding:new long[]{1,1});
            var bn=name+(block*3+1);
            x=F.batch_norm(x,Weight(bn+".running_mean"),Weight(bn+".running_var"),Weight(bn+".weight"),Weight(bn+".bias"),training:false,eps:1e-5);
            x=F.relu(x);
        }
        return F.conv2d(x,Weight("keypoint_head.final_layer.weight"),Weight("keypoint_head.final_layer.bias"));
    }
    public void Dispose(){if(disposed)return;disposed=true;gpu?.Dispose();radeon?.Dispose();ClearWeights();}
}
