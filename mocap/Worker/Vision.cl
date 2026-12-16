// ViT-H: 192 image tokens, plus WiLoR's 18 pose, shape and camera tokens.
// Workgroups multiply 64x64 tiles. A row-major [out,in] weight stays resident
// in the device; transpose it in local memory rather than copying a checkpoint.
__kernel void project(__global const float *x, __global const float *w,
    __global const float *bias, __global float *out, int depth, int width, int mode)
{
    int c = get_local_id(0), r = get_local_id(1);
    int col = get_group_id(0)*64, row = get_group_id(1)*64;
    __local float a[64][16], b[16][65];
    float4 y[4] = {0};
    for (int p = 0; p < depth; p += 16) {
        for (int i = r; i < 64; i += 16) {
            a[i][c] = x[(row+i)*depth+p+c];
            b[c][i] = w[(col+i)*depth+p+c];
        }
        barrier(CLK_LOCAL_MEM_FENCE);
        #pragma unroll
        for (int k = 0; k < 16; ++k) {
            float4 t = vload4(c, b[k]);
            #pragma unroll
            for (int i = 0; i < 4; ++i) y[i] = fma(t, a[r+16*i][k], y[i]);
        }
        barrier(CLK_LOCAL_MEM_FENCE);
    }
    float4 shift = vload4(c, bias+col);
    for (int i = 0; i < 4; ++i) {
        __global float *dst = out+(row+r+i*16)*width+col;
        float4 value = y[i]+shift;
        if (mode==1) value += vload4(c, dst);
        if (mode==2) value *= 0.5f*(1.0f+erf(value*0.7071067811865476f));
        vstore4(value, c, dst);
    }
}

inline float reduce_sum(float x, __local float *s) {
    int i = get_local_id(0);
    s[i] = x;
    barrier(CLK_LOCAL_MEM_FENCE);
    for (int d = 64; d; d >>= 1) {
        if (i < d) s[i] += s[i+d];
        barrier(CLK_LOCAL_MEM_FENCE);
    }
    float total = s[0];
    barrier(CLK_LOCAL_MEM_FENCE);
    return total;
}

__kernel void normalize_tokens(__global const float *x, __global const float *gain,
    __global const float *bias, __global float *out)
{
    __local float sums[128];
    int i = get_local_id(0), base = get_group_id(0)*1280;
    float v[10], sum = 0;
    for (int a=0; a<10; ++a) { v[a] = x[base+i+a*128]; sum += v[a]; }
    float mean = reduce_sum(sum,sums)/1280.0f;
    sum = 0;
    for (int a=0; a<10; ++a) { v[a] -= mean; sum += v[a]*v[a]; }
    float scale = rsqrt(reduce_sum(sum,sums)/1280.0f+1e-6f);
    for (int a=0; a<10; ++a) {
        int j = i+a*128;
        out[base+j] = v[a]*scale*gain[j]+bias[j];
    }
}

// One workgroup per query and head. Q already contains the temperature.
__kernel void attend(__global const float *qkv, __global float *out)
{
    int i = get_local_id(0), head = get_group_id(0)%16, row = get_group_id(0)/16;
    int base = (row/TOKENS)*TOKENS*3840+head*80;
    __local float score[TOKENS], s[128], query[80];
    if (i<80) query[i] = qkv[row*3840+head*80+i];
    barrier(CLK_LOCAL_MEM_FENCE);
    float peak = -INFINITY;
    for (int j=i; j<TOKENS; j+=128) {
        float4 z = 0;
        for (int k=0; k<20; ++k)
            z = fma(vload4(k,query),vload4(k,qkv+base+j*3840+1280),z);
        score[j] = dot(z,(float4)(1));
        peak = max(peak,score[j]);
    }
    s[i] = peak;
    barrier(CLK_LOCAL_MEM_FENCE);
    for (int d=64; d; d>>=1) {
        if (i<d) s[i] = max(s[i],s[i+d]);
        barrier(CLK_LOCAL_MEM_FENCE);
    }
    peak = s[0];
    barrier(CLK_LOCAL_MEM_FENCE);
    float sum = 0;
    for (int j=i; j<TOKENS; j+=128) { score[j] = exp(score[j]-peak); sum += score[j]; }
    float inv = 1.0f/reduce_sum(sum,s);
    if (i<80) {
        float value = 0;
        for (int j=0; j<TOKENS; ++j) value = fma(score[j],qkv[base+j*3840+2560+i],value);
        out[row*1280+head*80+i] = value*inv;
    }
}
