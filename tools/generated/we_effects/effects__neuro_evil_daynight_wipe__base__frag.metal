#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _Globals
{
    float u_cycle;
};

struct main0_out
{
    float4 _fragColor [[color(0)]];
};

struct main0_in
{
    float2 v_TexCoord [[user(locn0)]];
};

fragment main0_out main0(main0_in in [[stage_in]], constant _Globals& _25 [[buffer(0)]], texture2d<float> g_Texture0 [[texture(0)]], sampler g_Texture0Smplr [[sampler(0)]])
{
    main0_out out = {};
    float4 color = g_Texture0.sample(g_Texture0Smplr, in.v_TexCoord);
    float toDay = step(1.0, _25.u_cycle);
    float p = fast::clamp(_25.u_cycle - toDay, 0.0, 1.0);
    float edge = 0.138999998569488525390625 - (1.4049999713897705078125 * powr(p, 1.38999998569488525390625));
    float fade = 1.0 - powr(fast::clamp(1.0 - (p / 0.72200000286102294921875), 0.0, 1.0), 1.71000003814697265625);
    float incoming = fade * smoothstep(edge, edge + 1.2660000324249267578125, in.v_TexCoord.x);
    color.w *= mix(incoming, 1.0 - incoming, toDay);
    out._fragColor = color;
    return out;
}

