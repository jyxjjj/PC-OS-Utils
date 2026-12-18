#include <metal_stdlib>
using namespace metal;
constant bool hlg [[function_constant(0)]];
constant bool full [[function_constant(1)]];

float3 linearLight(float3 c) {
    return select(c / 12.92f, pow((c + 0.055f) / 1.055f, 2.4f), c > 0.04045f);
}

float glow(float r) {
    return max(0.0f, min(1 - 0.48f*r, 1.52f*(1-r)));
}

kernel void linearize(texture2d<float, access::read_write> image [[texture(0)]],
                      uint2 pixel [[thread_position_in_grid]]) {
    float2 p = (float2(pixel) + 0.5f - float2(3008,1692)) / 3.76f;
    float2 q = abs(p) - float2(576,216);
    float3 bg = float3(0.006f,0.031f,0.072f) *
        (0.91f*glow(length(p/float2(490,445))) + 0.84f*glow(length(q/float2(325,299))));
    bg += float3(0,0.27f,0.69f) * 0.47f * glow(length(p)/204);
    float4 c = image.read(pixel);
    image.write(float4(linearLight(c.rgb + (1-c.a)*bg), 1), pixel);
}

float3 convertRGB(texture2d<float> image, float2 pos) {
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    float2 p = (pos - float2(1920,1080)) / 2.4f;
    float3 rgb = 0;
    for (int i=0;i<4;i++) {
        float2 offset = float2(i&1,i>>1)*0.5f - 0.25f;
        float4 c = image.sample(s,(pos+offset)*(6016.0f/3840));
        rgb += c.rgb*0.25f;
    }
    float core = 1 - smoothstep(16.0f,135.0f,length(p));
    float peak = max(rgb.r,max(rgb.g,rgb.b));
    float gain = 203 + 597*core*smoothstep(0.14f,1.0f,peak) + 210*smoothstep(0.18f,0.7f,rgb.r-rgb.b);
    rgb *= min(gain, 1000/max(peak,0.001f));
    float3 wide = float3(dot(rgb,float3(0.627404,0.329283,0.043313)),
                         dot(rgb,float3(0.069097,0.919540,0.011363)),
                         dot(rgb,float3(0.016391,0.088013,0.895596)));
    if (hlg) {
        // Inverse BT.2100 OOTF for a 1000 nit reference display with gamma 1.2
        float3 display = wide / 1000;
        float luminance = dot(display,float3(0.2627f,0.6780f,0.0593f));
        float3 scene = saturate(display * pow(max(luminance,1e-9f), -1.0f/6));
        float3 high = 0.17883277f * log(max(12*scene - 0.28466892f,1e-9f)) + 0.55991073f;
        return select(sqrt(3*scene),high,scene > 1.0f/12);
    }
    float3 v = pow(wide / 10000, 2610.0f / 16384);
    return pow((3424.0f/4096 + (2413.0f/128)*v)/(1 + (2392.0f/128)*v),2523.0f/32);
}

// Left-sited P010 chroma uses a horizontal 1:2:1 filter and a vertical pair
kernel void encodeVideo(texture2d<float> image [[texture(0)]],
                        texture2d<float, access::write> y [[texture(1)]],
                        texture2d<float, access::write> uv [[texture(2)]],
                        uint2 id [[thread_position_in_grid]]) {
    float3 weights = float3(0.2627f,0.6780f,0.0593f);
    float2 scale = 2*(1-weights.br);
    float2 chroma = 0;
    for (int row=0;row<2;row++) {
        for (int dx=-1;dx<=1;dx++) {
            int2 pixel = max(int2(0),int2(id)*2 + int2(dx,row));
            float3 c = convertRGB(image, float2(pixel)+0.5f);
            float luma = dot(c,weights);
            float code = full ? 1023*luma : 64+876*luma;
            if (dx >= 0) y.write(float4(round(code)*(64.0f/65535)),uint2(pixel));
            chroma += (dx == 0 ? 2.0f : 1.0f)*(c.br-luma)/scale;
        }
    }
    float2 codes = clamp(round(512 + (full ? 1023.0f/8 : 112.0f)*chroma),0.0f,1023.0f);
    uv.write(float4(codes*(64.0f/65535),0,0),id);
}
