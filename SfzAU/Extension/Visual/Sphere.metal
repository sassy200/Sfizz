#include <metal_stdlib>
using namespace metal;

// Must match SphereUniforms in SphereView.swift
struct Uniforms {
    float4 frame;   // time, rotation, aspect, one point in clip units
    float4 band;    // low, mid, high, energy
    float4 hue;     // three chord hues (0...1), lobe crossfade
    float4 lobe;    // previous lobes, next lobes
};

struct Line {
    float4 position [[position]];
    float4 color;
    float side;
};

static float3 rgb(float h) {
    return clamp(abs(fract(h + float3(0, 2.0 / 3, 1.0 / 3)) * 6 - 3) - 1, 0.0, 1.0);
}
static float hash(float n) { return fract(sin(n * 91.7) * 4375.5453); }

static float3 turn(float3 p, constant Uniforms &u) {
    float a = u.frame.y, b = 0.5 + 0.25 * sin(u.frame.x * 0.4);
    float x = p.x * cos(a) + p.z * sin(a), z = p.z * cos(a) - p.x * sin(a);
    return float3(x, p.y * cos(b) - z * sin(b), p.y * sin(b) + z * cos(b));
}
static float perspective(float3 p) { return 3.4 / (3.4 - min(p.z, 2.2)); }
static float2 project(float3 p, constant Uniforms &u) {
    return p.xy * perspective(p) * float2(0.62 / u.frame.z, 0.62);
}

// Expands the segment a-b into a soft-edged quad `width` points wide.
static Line quad(uint v, float2 a, float2 b, float width, float4 color, constant Uniforms &u) {
    const float2 corner[6] = {{0,-1},{1,-1},{0,1},{0,1},{1,-1},{1,1}};
    float2 c = corner[v], stretch = float2(u.frame.z, 1);
    float2 d = (b - a) * stretch;
    float2 n = length(d) > 1e-6 ? normalize(float2(-d.y, d.x)) : float2(0, 1);
    Line out;
    out.position = float4(mix(a, b, c.x) + n / stretch * c.y * width * u.frame.w, 0, 1);
    out.color = color;
    out.side = c.y;
    return out;
}

static float3 ringPoint(float la, float lo, constant Uniforms &u) {
    float t = u.frame.x;
    float3 p = float3(sin(la) * cos(lo), cos(la), sin(la) * sin(lo));
    float big = mix(sin(u.lobe.x * lo + t * 1.7), sin(u.lobe.y * lo + t * 1.7), u.hue.w);
    float r = 1 + (0.05 + 0.24 * u.band.x) * big * sin(la * 3 - t)
                + (0.03 + 0.13 * u.band.y) * sin(la * 7 + t * 2.3 + cos(lo * 2))
                + 0.08 * u.band.z * sin(lo * 15) * sin(la * 13 + t * 6);
    return turn(p * r, u);
}

constant uint kRings = 33;
constant uint kSegments = 96;

vertex Line ringVertex(uint v [[vertex_id]], uint i [[instance_id]],
                       constant Uniforms &u [[buffer(0)]]) {
    uint ring = i / kSegments, seg = i % kSegments;
    float la = float(ring + 1) / float(kRings + 1) * M_PI_F;
    float lo = float(seg) / kSegments * 2 * M_PI_F;
    float next = float(seg + 1) / kSegments * 2 * M_PI_F;
    float3 p = ringPoint(la, lo, u), q = ringPoint(la, next, u);
    float front = saturate((p.z + 1.2) / 2.4);
    float h = u.hue[ring % 3] + ring * 0.008 + 0.08 * sin(lo + u.frame.x * 0.3);
    float alpha = (0.08 + 0.7 * front * front) * (0.7 + 0.5 * u.band.w);
    float width = (0.5 + 1.5 * front) * perspective(p) * (1 + 0.4 * u.band.w);
    return quad(v, project(p, u), project(q, u), width, float4(rgb(h), alpha), u);
}

constant uint kSparks = 180;

// Sparks are computed from the burst's age, so there is nothing to update on the CPU.
vertex Line sparkVertex(uint v [[vertex_id]], uint i [[instance_id]],
                        constant Uniforms &u [[buffer(0)]],
                        constant float4 *bursts [[buffer(1)]]) {
    float4 burst = bursts[i / kSparks];   // age, three hues
    float age = burst.x, n = float(i) + 1;
    float z = hash(n) * 2 - 1, a = hash(n + 7.1) * 2 * M_PI_F, s = sqrt(1 - z * z);
    float3 dir = float3(s * cos(a), z * 0.7, abs(s * sin(a)));
    float speed = 0.6 + 1.9 * hash(n + 3.3), life = 1.1 + hash(n + 5.7);
    float fade = saturate(1 - age / life);
    float now = 1 + speed * (1 - exp(-age * 1.4)), before = 1 + speed * (1 - exp(-max(age - 0.07, 0.0) * 1.4));
    float3 p = turn(dir * now, u), q = turn(dir * before, u);
    float h = burst[1 + i % 3] + hash(n + 9.9) * 0.18 - 0.09;
    return quad(v, project(q, u), project(p, u), 1.3 * perspective(p) * fade,
                float4(rgb(h), fade), u);
}

fragment float4 lineFragment(Line in [[stage_in]]) {
    float edge = 1 - smoothstep(0.35, 1.0, abs(in.side));
    return float4(in.color.rgb, in.color.a * edge);
}
