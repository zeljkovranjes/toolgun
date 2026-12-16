using System.Runtime.InteropServices;
using System.Text;
using HumanoidMocap.EditorTools.Inference;

namespace HumanoidMocap.Worker;

// OpenCL 1.2 on Linux. Only the ViT-H transformer blocks move to the card;
// patch embeddings, model-specific heads and temporal inference stay native CPU.
internal sealed unsafe class RadeonVision : IDisposable
{
    const string Lib = "libOpenCL.so.1";
    [DllImport(Lib)] static extern int clGetPlatformIDs(uint n, nint* platforms, out uint count);
    [DllImport(Lib)] static extern int clGetDeviceIDs(nint platform, ulong type, uint n, nint* devices, out uint count);
    [DllImport(Lib)] static extern int clGetDeviceInfo(nint device, uint key, nuint size, void* value, nuint* length);
    [DllImport(Lib)] static extern nint clCreateContext(nint properties, uint count, nint* devices, nint notify, nint data, out int status);
    [DllImport(Lib)] static extern nint clCreateCommandQueue(nint context, nint device, ulong flags, out int status);
    [DllImport(Lib)] static extern nint clCreateProgramWithSource(nint context, uint count, byte** strings, nuint* sizes, out int status);
    [DllImport(Lib)] static extern int clBuildProgram(nint program, uint n, nint* device, string options, nint notify, nint data);
    [DllImport(Lib)] static extern nint clCreateKernel(nint program, string name, out int status);
    [DllImport(Lib)] static extern nint clCreateBuffer(nint context, ulong flags, nuint bytes, void* data, out int status);
    [DllImport(Lib)] static extern int clSetKernelArg(nint kernel, uint index, nuint size, void* arg);
    [DllImport(Lib)] static extern int clEnqueueNDRangeKernel(nint queue, nint kernel, uint dims, nuint* offset, nuint* size, nuint* group, uint count, nint events, nint signal);
    [DllImport(Lib)] static extern int clEnqueueWriteBuffer(nint queue, nint buffer, uint block, nuint start, nuint bytes, void* data, uint count, nint events, nint signal);
    [DllImport(Lib)] static extern int clEnqueueReadBuffer(nint queue, nint buffer, uint block, nuint start, nuint bytes, void* data, uint count, nint events, nint signal);
    [DllImport(Lib)] static extern int clReleaseMemObject(nint buffer);
    [DllImport(Lib)] static extern int clReleaseKernel(nint kernel);
    [DllImport(Lib)] static extern int clReleaseProgram(nint program);
    [DllImport(Lib)] static extern int clReleaseCommandQueue(nint queue);
    [DllImport(Lib)] static extern int clReleaseContext(nint context);

    static readonly Lazy<nint> Card = new(FindCard);
    static string? failed;
    internal static bool Enabled => failed == null && Card.Value != 0;
    internal static string? Status => failed ?? (Enabled ? "ViTPose and HMR2 ran on Radeon (OpenCL FP32)." : null);
    internal static void Disable(Exception error) => failed = $"Radeon compute unavailable ({error.Message}); using CPU vision.";
    static nint FindCard()
    {
        if (!OperatingSystem.IsLinux() || Environment.GetEnvironmentVariable("HUMANOID_MOCAP_DEVICE") is { } mode && mode != "opencl" && mode != "auto") return 0;
        try
        {
            nint* platforms = stackalloc nint[16];
            nint* devices = stackalloc nint[16];
            if (clGetPlatformIDs(16, platforms, out var n) != 0) return 0;
            for (int p=0; p<Math.Min(n,16); p++)
            {
                if (clGetDeviceIDs(platforms[p], 4, 16, devices, out var count) != 0) continue;
                for (int i=0; i<Math.Min(count,16); i++)
                {
                    uint vendor, shared;
                    ulong bytes;
                    if (clGetDeviceInfo(devices[i],0x1001,4,&vendor,null)==0 && vendor==0x1002 &&
                        clGetDeviceInfo(devices[i],0x1035,4,&shared,null)==0 && shared==0 &&
                        clGetDeviceInfo(devices[i],0x101f,8,&bytes,null)==0 && bytes >= (4UL<<30)) return devices[i];
                }
            }
        }
        catch (DllNotFoundException) { }
        catch (EntryPointNotFoundException) { }
        return 0;
    }

    static void Check(int code)
    {
        if (code != 0) throw new InvalidOperationException($"OpenCL error {code}");
    }
    nint context, queue, program, project, norm, attend, x, normalized, qkv, hidden;
    readonly List<nint> buffers = new();
    readonly record struct Layer(nint Weight, nint Bias);
    readonly record struct Block(Layer Norm1, Layer Qkv, Layer Projection, Layer Norm2, Layer Up, Layer Down);
    readonly Block[] blocks = new Block[32];

    nint Buffer(int floats, float* ptr = null)
    {
        var buffer = clCreateBuffer(context, ptr == null ? 1UL : 36UL, (nuint)floats*4, ptr, out var status);
        Check(status);
        buffers.Add(buffer);
        return buffer;
    }
    nint Kernel(string name)
    {
        var kernel = clCreateKernel(program, name, out var status);
        Check(status);
        return kernel;
    }
    readonly int sequence;
    internal RadeonVision(TorchCheckpoint checkpoint, PreparedWeights? prepared, CancellationToken cancellation, int sequence = 192)
    {
        this.sequence = sequence;
        try
        {
            var device = Card.Value;
            context = clCreateContext(0,1,&device,0,0,out var status); Check(status);
            queue = clCreateCommandQueue(context,device,0,out status); Check(status);
            using var stream = typeof(RadeonVision).Assembly.GetManifestResourceStream("Vision.cl")!;
            using var file = new StreamReader(stream);
            var source = Encoding.UTF8.GetBytes(file.ReadToEnd());
            fixed (byte* text = source)
            {
                byte* ptr = text;
                nuint size = (nuint)source.Length;
                program = clCreateProgramWithSource(context,1,&ptr,&size,out status); Check(status);
            }
            Check(clBuildProgram(program,1,&device,$"-cl-std=CL1.2 -DTOKENS={sequence}",0,0));
            project = Kernel("project"); norm = Kernel("normalize_tokens"); attend = Kernel("attend");
            // Pad the final projection tile, never the attention sequence.
            int tokens = TileRows(4*sequence)*1280;
            x = Buffer(tokens); normalized = Buffer(tokens); qkv = Buffer(tokens*3); hidden = Buffer(tokens*4);
            // Reuse a single transfer buffer across both attention and MLP weights.
            var scratch = new float[5120*1280];
            nint Upload(string name, int length, bool fold)
            {
                var values = scratch.AsSpan(0,length);
                if (fold && prepared != null)
                {
                    cancellation.ThrowIfCancellationRequested();
                    prepared.Read(name,values);
                }
                else checkpoint.ReadInto(checkpoint.Tensors[name],values,cancellation);
                // softmax((Q Kᵀ) / sqrt(80)) = softmax(Q' Kᵀ). Absorb the
                // constant in the query rows and bias once, not per frame.
                if (fold && prepared == null)
                {
                    var scale = 1/MathF.Sqrt(80);
                    for (int i=0; i<length/3; ++i) values[i] *= scale;
                }
                fixed (float* p = values) return Buffer(length,p);
            }
            for (int i=0; i<blocks.Length; i++)
            {
                var prefix = $"backbone.blocks.{i}.";
                Layer Load(string key, int input, int output, bool fold=false) => new(
                    Upload(prefix+key+".weight",input*output,fold), Upload(prefix+key+".bias",output,fold));
                blocks[i] = new(Load("norm1",1,1280),Load("attn.qkv",1280,3840,true),Load("attn.proj",1280,1280),
                    Load("norm2",1,1280),Load("mlp.fc1",1280,5120),Load("mlp.fc2",5120,1280));
            }
        }
        catch { Dispose(); throw; }
    }

    static void Bind(nint kernel, uint index, nint value) => Check(clSetKernelArg(kernel,index,(nuint)sizeof(nint),&value));
    void Dispatch(nint kernel, int width, int rows=0)
    {
        nuint* group = stackalloc nuint[2] { rows == 0 ? 128u : 16u,16 };
        nuint* size = stackalloc nuint[2] { (nuint)width,(nuint)rows };
        Check(clEnqueueNDRangeKernel(queue,kernel,rows==0 ? 1u : 2u,null,size,group,0,0,0));
    }
    static int TileRows(int rows) => (rows+63)&~63;
    void Linear(int rows, Layer layer, nint input, nint output, int depth, int width, int mode)
    {
        Bind(project,0,input); Bind(project,1,layer.Weight); Bind(project,2,layer.Bias); Bind(project,3,output);
        Check(clSetKernelArg(project,4,4,&depth)); Check(clSetKernelArg(project,5,4,&width)); Check(clSetKernelArg(project,6,4,&mode));
        Dispatch(project,width/4,TileRows(rows)/4);
    }
    void Normalize(int rows, Layer layer)
    {
        Bind(norm,0,x); Bind(norm,1,layer.Weight); Bind(norm,2,layer.Bias); Bind(norm,3,normalized);
        Dispatch(norm,rows*128);
    }
    internal void Run(Span<byte> tokens, CancellationToken cancellation)
    {
        int stride = sequence*1280*4;
        if (tokens.Length % stride != 0 || tokens.Length/stride is < 1 or > 4) throw new ArgumentException("Invalid token batch");
        var rows = tokens.Length/(1280*4);
        fixed (byte* ptr = tokens) Check(clEnqueueWriteBuffer(queue,x,1,0,(nuint)tokens.Length,ptr,0,0,0));
        foreach (var block in blocks)
        {
            cancellation.ThrowIfCancellationRequested();
            Normalize(rows,block.Norm1);
            Linear(rows,block.Qkv,normalized,qkv,1280,3840,0);
            Bind(attend,0,qkv); Bind(attend,1,normalized); Dispatch(attend,rows*16*128);
            Linear(rows,block.Projection,normalized,x,1280,1280,1);
            Normalize(rows,block.Norm2);
            Linear(rows,block.Up,normalized,hidden,1280,5120,2);
            Linear(rows,block.Down,hidden,x,5120,1280,1);
        }
        fixed (byte* ptr = tokens) Check(clEnqueueReadBuffer(queue,x,1,0,(nuint)tokens.Length,ptr,0,0,0));
    }
    public void Dispose()
    {
        foreach (var buffer in buffers) clReleaseMemObject(buffer);
        buffers.Clear();
        if (attend != 0) clReleaseKernel(attend);
        if (norm != 0) clReleaseKernel(norm);
        if (project != 0) clReleaseKernel(project);
        if (program != 0) clReleaseProgram(program);
        if (queue != 0) clReleaseCommandQueue(queue);
        if (context != 0) clReleaseContext(context);
        attend = norm = project = program = queue = context = 0;
    }
}
