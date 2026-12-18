#include <metal_stdlib>
using namespace metal;

struct Frame {
    float2 clip;
    float density;
    float time;
    float2 look;
    uint count;
    float padding;
};

struct Shape {
    float4 centerAxis;
    float4 normalStyle;
    float4 tint;
    float4 flight;
};

float random01(uint x) {
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return float(x >> 8) * 0x1.0p-24f;
}

float2 rotate2(float2 p, float a) {
    float c = cos(a), s = sin(a);
    return float2(c * p.x - s * p.y, s * p.x + c * p.y);
}

// Each word, stroke and marker has a persistent key, even as the live sample count changes
float3 descend(float2 point, float4 motion, float time) {
    if (time >= 4.4f || motion.z < 0) return float3(point, 1);
    uint key = uint(motion.w);
    float speed = 0.26f + 0.37f * random01(key + 1);
    float begin = motion.z + random01(key) * min(1.91f, 4.4f - speed - motion.z);
    float t = saturate((time - begin) / speed);
    if (t >= 1) return float3(point, 1);
    float near = (1-t) * (1-t);
    float angle = 6.283185f * random01(key + 2);
    float2 ray = float2(cos(angle), sin(angle));
    float2 v = rotate2(point - motion.xy, near * (random01(key + 3) - 0.5f));
    float z = 1 - near * (0.73f + 0.12f * random01(key + 4));
    float tilt = dot(v, ray) * near;
    float2 projected = (v - ray * tilt * 0.32f + ray * near * 44) / max(0.12f, z + 0.0011f * tilt);
    return float3(motion.xy + projected, smoothstep(0.0f, 0.29f, t));
}

struct Surface {
    float4 position [[position]];
    float2 uv;
    float4 tint;
    float2 style [[flat]];
};

vertex Surface shapeVertex(uint id [[vertex_id]], uint index [[instance_id]],
                           constant Frame &f [[buffer(0)]], device const Shape *items [[buffer(1)]]) {
    constexpr float2 corners[] = { {-1,-1}, {1,-1}, {-1,1}, {1,1} };
    Shape item = items[index];
    float2 coord = corners[id];
    float2 axis = item.centerAxis.zw, normal = item.normalStyle.xy;
    float kind = item.normalStyle.z;
    if (kind == 0) {
        float thickness = max(length(normal), 0.0001f);
        coord.y *= 1 + 0.75f / (f.density * thickness);
    }
    float2 point = item.centerAxis.xy + coord.x * axis + coord.y * normal;
    float3 moved = descend(point, item.flight, f.time);
    Surface out;
    out.position = float4(moved.xy * f.clip, 0, 1);
    out.uv = coord;
    out.tint = item.tint;
    out.tint.a *= moved.z;
    out.style = item.normalStyle.zw;
    return out;
}

fragment half4 shapeFragment(Surface in [[stage_in]], texture2d<half> atlas [[texture(0)]]) {
    float mask = 1;
    float2 uv = in.uv;
    switch (int(in.style.x)) {
        case 0: {
            float edge = max(fwidth(uv.y), 0.0001f);
            mask = min(2 / edge, saturate((1 - abs(uv.y)) / edge + 0.5f));
            break;
        }
        case 1: {
            float r = length(uv);
            mask = saturate((1 - r) / max(0.001f, fwidth(r)) + 0.5f);
            break;
        }
        case 2: mask = saturate(1 - length(uv)); break;
        case 3: mask = uv.x + uv.y <= 0 ? 1 : 0; break;
        case 4: {
            constexpr sampler s(coord::normalized, filter::linear, mip_filter::linear);
            uint i = uint(in.style.y);
            float2 cell = float2(i % 16, i / 16);
            mask = float(atlas.sample(s, (cell + 0.5f * (1 + float2(uv.x,-uv.y))) / 16).a);
            break;
        }
    }
    half a = half(mask * in.tint.a);
    return half4(half3(in.tint.rgb) * a, a);
}

struct Node {
    float2 xy;
    float depth;
    float signal;
    float energy;
    float visibility;
};

// Three Fibonacci lattices rotate independently. A travelling wave lights local connections
kernel void simulate(uint id [[thread_position_in_grid]], constant Frame &f [[buffer(0)]],
                     device Node *nodes [[buffer(1)]]) {
    uint shell = id < 8192 ? 0 : (id < 11264 ? 1 : 2);
    uint offset = shell == 0 ? 0 : (shell == 1 ? 8192 : 11264);
    uint count = shell == 0 ? 8192 : (shell == 1 ? 3072 : 1024);
    float seed = random01(id);
    float age = saturate((f.time - 0.52f - 1.32f * seed) / (0.37f + 0.41f * random01(id + 10)));
    float near = (1-age) * (1-age);
    float y = 1 - 2 * (float(id - offset) + 0.5f) / float(count);
    float lat = asin(y);
    float a = fmod(float(id - offset) * 2.39996323f, 6.2831853f) + 0.012f * (random01(id + 64) - 0.5f);
    float spin = f.time * (shell == 0 ? 0.36f : (shell == 1 ? -0.23f : 0.49f));
    float theta = a + spin + f.look.x * 0.42f + 0.13f * sin(3*lat + f.time*0.85f) + near * 2.3f;
    float d = sqrt(1-y*y);
    float3 n = float3(d*cos(theta), y, d*sin(theta));
    n.yz = rotate2(n.yz, 0.54f * sin(f.time * 0.47f) + 0.32f * f.look.y + 0.43f * shell);
    float wave = 6*sin(5*theta + 3*lat - 2*f.time)*d + 4*sin(8*lat + f.time);
    float radius = (shell == 0 ? 121 : (shell == 1 ? 94 : 65)) + wave + 2.6f * (seed-0.5f);
    float2 xy = radius * n.xy / (1 - n.z * 0.2f);
    float phase = theta * 3 + lat * 6 - 2.7f*f.time + sin(4*lat - f.time);
    float signal = pow(saturate(0.5f + 0.5f*cos(phase)), 23.0f);
    float energy = (shell == 0 ? 1.0f : 0.59f) * (0.35f + 0.65f * smoothstep(-0.6f, 0.9f, n.z));
    nodes[id] = { xy / (1 - 0.74f * near) + f.look * float2(8,6), n.z, signal, energy, smoothstep(0.07f,0.79f,age) };
}

// A bridge carries a pulse only while its endpoints are close in three dimensions
uint bridgeTarget(uint i) {
    if (i < 8192) return 8192 + i * 3072 / 8192;
    if (i < 11264) return 11264 + (i - 8192) / 3;
    return (i - 11264) * 8;
}

float coupling(Node a, Node b) {
    float d = length(float3(a.xy - b.xy, 100 * (a.depth - b.depth)));
    return min(a.visibility, b.visibility) * (1 - smoothstep(42.0f, 83.0f, d));
}

struct Neuron {
    float4 position [[position]];
    float size [[point_size]];
    float4 color;
};

vertex Neuron nodeVertex(uint i [[vertex_id]], constant Frame &f [[buffer(0)]],
                         device const Node *nodes [[buffer(1)]]) {
    if (i >= f.count) {
        uint start = (i - f.count) * 16;
        Node a = nodes[start], b = nodes[bridgeTarget(start)];
        float travel = fract(f.time * (0.44f + random01(start)) + random01(start + 2));
        float intensity = coupling(a, b) * sin(3.141593f * travel);
        float2 xy = mix(a.xy, b.xy, travel);
        return {float4(xy * f.clip,0,1), 6.3f * f.density, float4(0.65f,1,1,intensity)};
    }
    Node n = nodes[i];
    float intensity = n.signal;
    float radius = (1.65f + 0.59f * n.depth + 1.36f * intensity) * (0.6f + 0.4f * random01(i));
    float3 tint = mix(float3(0.12f,0.54f,1), float3(0.77f,1,1), n.energy * 0.7f + intensity * 0.3f);
    float a = n.visibility * n.energy * (0.8f + intensity * 0.36f);
    return {float4(n.xy * f.clip, 0, 1), max(2.0f, 2.25f * radius * f.density), float4(tint, a)};
}

fragment half4 nodeFragment(Neuron in [[stage_in]], float2 coord [[point_coord]]) {
    float r = length(2*coord - 1);
    half a = half(in.color.a * (0.83f * (1 - smoothstep(0.19f,0.5f,r)) + 0.17f * saturate(1-r)));
    return half4(half3(in.color.rgb) * a, a);
}

struct Link {
    float4 position [[position]];
    float4 color;
};

vertex Link linkVertex(uint id [[vertex_id]], constant Frame &f [[buffer(0)]],
                       device const Node *nodes [[buffer(1)]]) {
    uint edge = id / 2;
    bool bridge = edge >= 2 * f.count;
    uint i = bridge ? (edge - 2*f.count)*16 : edge / 2;
    uint offset = i < 8192 ? 0 : (i < 11264 ? 8192 : 11264);
    uint count = offset == 0 ? 8192 : (offset == 8192 ? 3072 : 1024);
    uint stride = offset == 0 ? ((edge & 1) ? 89 : 144) :
                  (offset == 8192 ? ((edge & 1) ? 55 : 89) : ((edge & 1) ? 34 : 55));
    uint j = bridge ? bridgeTarget(i) : offset + (i - offset + stride) % count;
    Node a = nodes[i], b = nodes[j];
    Node n = (id & 1) ? b : a;
    float opacity = bridge ? coupling(a, b) : min(a.visibility, b.visibility) * (1 - smoothstep(12.0f,21.0f,distance(a.xy,b.xy)));
    opacity *= n.energy * (0.14f + 0.41f*n.signal) * min(2.0f, f.density * 0.7f);
    float3 hue = mix(float3(0.04f,0.53f,0.98f), float3(0.42f,1,1), n.signal);
    return {float4(n.xy * f.clip, 0, 1), float4(hue, opacity)};
}

fragment half4 linkFragment(Link in [[stage_in]]) {
    return half4(half3(in.color.rgb) * half(in.color.a), half(in.color.a));
}
