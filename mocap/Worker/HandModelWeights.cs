using HumanoidMocap.EditorTools.Inference;
using System.Runtime.InteropServices;
using TorchSharp;
using static TorchSharp.torch;
using F=TorchSharp.torch.nn.functional;

namespace HumanoidMocap.Worker;

/// <summary>Data-only checkpoint loading for the pinned native C# hand models.</summary>
internal sealed class HandModelWeights : IDisposable
{
    readonly Dictionary<string,Tensor> values=new(StringComparer.Ordinal);
    public HandModelWeights(string path,string sha256,Func<string,bool> include,CancellationToken cancellation,Func<string,ScalarType?>? reduce=null,bool metal=false)
    {
        if(!FileChecksum.Matches(path,sha256))
                throw new InvalidDataException("Hand model checkpoint checksum mismatch.");
        using var checkpoint=new TorchCheckpoint(path);
        try
        {
            foreach(var (name,info) in checkpoint.Tensors.Where(p=>include(p.Key)))
            {
                cancellation.ThrowIfCancellationRequested();
                using var scope=NewDisposeScope();
                var shaped=empty(info.Shape.Select(x=>(long)x).ToArray(),dtype:ScalarType.Float32,device:CPU);
                var data=MemoryMarshal.Cast<byte,float>(shaped.bytes);
                checkpoint.ReadInto(info,data,cancellation);
                foreach(var value in data)if(!float.IsFinite(value))throw new InvalidDataException("Non-finite hand model weights: "+name);
                // Fold 1/sqrt(head width) into FP32 query rows and bias at load time.
                // Keep the original order of rounding on reduced-precision machines.
                var reduced=reduce?.Invoke(name);
                if(reduced==null && name.StartsWith("backbone.blocks.") && name.Contains(".attn.qkv."))
                {
                    float scale=1/MathF.Sqrt(80);
                    for(int i=0;i<data.Length/3;i++)data[i]*=scale;
                }
                var weight=metal && name.StartsWith("backbone.blocks.")?shaped.to(MPS):
                    reduced is { } type?shaped.to(type):shaped;
                values.Add(name,weight.DetachFromDisposeScope());
            }
        }
        catch{Dispose();throw;}
    }
    public Tensor this[string name]=>values.TryGetValue(name,out var value)?value:throw new InvalidDataException("Missing hand model tensor: "+name);
    public bool Contains(string name)=>values.ContainsKey(name);
    public Tensor Linear(Tensor input,string name)=>F.linear(input,this[name+".weight"],values.GetValueOrDefault(name+".bias"));
    public Tensor Norm(Tensor input,string name,int width,double epsilon=1e-6)=>F.layer_norm(input,new long[]{width},this[name+".weight"],this[name+".bias"],epsilon);
    public Tensor Conv(Tensor input,string name,int stride=1,int padding=0)=>F.conv2d(input,this[name+".weight"],values.GetValueOrDefault(name+".bias"),strides:new long[]{stride,stride},padding:new long[]{padding,padding});
    public Tensor BatchNorm(Tensor input,string name)=>F.batch_norm(input,this[name+".running_mean"],this[name+".running_var"],this[name+".weight"],this[name+".bias"],training:false,eps:1e-5);
    public static float[] Array(Tensor value)=>value.contiguous().data<float>().ToArray();
    public void Dispose(){foreach(var value in values.Values)value.Dispose();values.Clear();}
}
