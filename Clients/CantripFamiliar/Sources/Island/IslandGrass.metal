#include <metal_stdlib>
using namespace metal;

// Island grass: one thread per blade vertex writes the bent position into the mesh's position
// buffer (a RealityKit LowLevelMesh). Port of the approved grass.js vertex shader: two travelling
// wind waves plus a per-blade flutter, and up to 24 push points (walkers and their fading trail)
// that bend blades away and down so the grass parts and springs back.

struct IslandGrassBlade {
    float4 base;    // x, y, z, yaw
    float4 shape;   // half width, height, lean x, lean z
    float4 extra;   // visible scale (0 = cleared), 0, 0, 0
};

struct IslandGrassUniforms {
    float time;
    float wind;
    uint pushCount;      // entries in the push buffer: x, z, strength 0…1, unused
    uint vertexCount;
};

constant uint kVertsPerBlade = 6;   // two segments: root, middle, tip pairs

static float3 grassDisplacement(float2 base, float t, float h, constant IslandGrassUniforms &u, constant float4 *push) {
    float w = sin(u.time * 1.6 + base.x * 0.55 + base.y * 0.35) * 0.6
            + sin(u.time * 2.7 + base.x * 1.3 - base.y * 0.9) * 0.25;
    float fl = sin(u.time * 7.0 + base.x * 13.0 + base.y * 17.0) * 0.08;
    float3 d = float3(0.7, 0.0, 0.35) * (w + fl) * 0.3 * u.wind * t * t * h;
    for (uint i = 0; i < u.pushCount; i++) {
        float4 p = push[i];
        if (p.z <= 0.0) { continue; }
        float2 v = base - p.xy;
        float dist = length(v);
        float f = (1.0 - smoothstep(0.15, 0.72, dist)) * p.z;
        if (f <= 0.0) { continue; }
        float2 dir = dist > 0.001 ? v / dist : float2(1.0, 0.0);
        d.xz += dir * f * 0.75 * pow(t, 1.2) * h;
        d.y -= f * 0.7 * t * t * h;
    }
    return d;
}

kernel void islandGrassBend(device const IslandGrassBlade *blades [[buffer(0)]],
                            device packed_float3 *positions [[buffer(1)]],
                            constant IslandGrassUniforms &u [[buffer(2)]],
                            constant float4 *push [[buffer(3)]],
                            uint vid [[thread_position_in_grid]]) {
    if (vid >= u.vertexCount) { return; }
    IslandGrassBlade b = blades[vid / kVertsPerBlade];
    uint k = vid % kVertsPerBlade;
    float t = float(k / 2) * 0.5;
    float side = (k % 2 == 0) ? -1.0 : 1.0;
    float vis = b.extra.x;
    float h = b.shape.y * vis;
    float halfWidth = b.shape.x * (1.0 - t * 0.9) * vis;
    float c = cos(b.base.w), s = sin(b.base.w);
    float3 p = float3(b.base.x, b.base.y, b.base.z);
    p += float3(c, 0.0, -s) * side * halfWidth;
    p += float3(b.shape.z * t * h, t * h, b.shape.w * t * h);
    if (vis > 0.0) {
        p += grassDisplacement(b.base.xz, t, h, u, push);
    } else {
        p.y -= 0.05;   // cleared: tucked under the ground
    }
    positions[vid] = packed_float3(p);
}
