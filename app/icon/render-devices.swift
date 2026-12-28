// Renders Fleet's device pictures with a small Metal path tracer: swift render-devices.swift <output-dir> [name] [samples]
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

let shader = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms { float4 eye; float4 target; float4 lens; uint4 frame; };
struct Hit { float d; int m; };
struct Material { float3 albedo; float metal; float rough; float3 emit; };

inline float2x2 rot(float a) { float c = cos(a), s = sin(a); return float2x2(float2(c, s), float2(-s, c)); }
inline uint pcg(thread uint &state) { state = state * 747796405u + 2891336453u; uint w = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u; return (w >> 22u) ^ w; }
inline float rnd(thread uint &s) { return float(pcg(s)) * 2.3283064365387e-10; }
inline float hash21(float2 p) { p = fract(p * float2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
inline float noise(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3 - 2 * f);
    return mix(mix(hash21(i), hash21(i + float2(1, 0)), f.x), mix(hash21(i + float2(0, 1)), hash21(i + 1), f.x), f.y);
}

inline float rect2(float2 p, float2 h, float r) { float2 q = abs(p) - h + r; return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r; }
inline float box3(float3 p, float3 h, float r) { float3 q = abs(p) - h + r; return min(max(q.x, max(q.y, q.z)), 0.0) + length(max(q, 0.0)) - r; }
inline float extrude(float d2, float z, float h, float r) { float2 w = float2(d2 + r, abs(z) - h + r); return min(max(w.x, w.y), 0.0) + length(max(w, 0.0)) - r; }
inline void add(thread Hit &hit, float d, int m) { if (d < hit.d) hit = {d, m}; }
inline void cut(thread Hit &hit, float d, int m) { if (-d > hit.d) hit = {-d, m}; }

#if DEVICE == 0
constant float3 bounds = float3(9.2, 1.95, 9.5);
constant float epsilon = 0.0006;

inline void port(thread Hit &hit, float3 p, float d2, int liner) {
    cut(hit, max(d2, abs(p.z - 9.15) - 0.7), 3);
    add(hit, max(abs(d2 - 0.025) - 0.018, abs(p.z - 8.72) - 0.3), liner);
}

Hit map(float3 p) {
    Hit hit = {extrude(rect2(p.xz, float2(8.95, 9.15), 0.45), p.y, 1.72, 0.14), 1};
    if (p.z > -9.4) {
        float seam = max(abs(p.y - 1.30) - 0.022, -(extrude(rect2(p.xz, float2(8.9, 9.1), 0.42), p.y, 3.0, 0.01)));
        cut(hit, seam, 3);
    }
    if (p.z < 7.8) return hit;

    float2 q = p.xy - float2(0, -0.17);
    float panel = rect2(q, float2(8.55, 1.22), 0.2);
    cut(hit, extrude(panel, p.z - 9.25, 0.28, 0.03), 2);

    float2 region = q - float2(4.05, 0);
    float2 s = float2(0.43, 0.43 * 1.7320508);
    float2 a = fract(region / s + 0.5) * s - s * 0.5;
    float2 b = fract(region / s) * s - s * 0.5;
    float2 cell = dot(a, a) < dot(b, b) ? a : b;
    float2 center = region - cell;
    float2 h = abs(cell);
    float hexagon = max(h.x * 0.8660254 + h.y * 0.5, h.y) - 0.158;
    if (rect2(center, float2(4.35, 1.02), 0.1) < 0) cut(hit, max(hexagon, abs(p.z - 8.9) - 0.6), 3);
    else if (rect2(region, float2(4.9, 1.6), 0.1) < 0) hit.d = min(hit.d, 0.2);

    add(hit, extrude(rect2(q - float2(-0.78, 0), float2(0.24, 1.2), 0.03), p.z - 8.95, 0.14, 0.03), 4);

    float2 k = q - float2(-7.35, 0);
    cut(hit, max(abs(length(k) - 0.5) - 0.035, abs(p.z - 8.97) - 0.12), 3);
    add(hit, max(abs(length(k) - 0.33) - 0.028, abs(p.z - 8.97) - 0.012), 6);
    port(hit, p, length(q - float2(-5.95, 0)) - 0.2, 5);
    port(hit, p, length(q - float2(-5.0, 0)) - 0.2, 5);
    float c = rect2(q - float2(-3.75, 0), float2(0.46, 0.15), 0.15);
    port(hit, p, c, 5);
    add(hit, extrude(rect2(q - float2(-3.75, 0), float2(0.32, 0.045), 0.02), p.z - 8.6, 0.25, 0.01), 3);
    port(hit, p, rect2(q - float2(-2.2, 0), float2(0.64, 0.27), 0.04), 5);
    add(hit, extrude(rect2(q - float2(-2.2, 0.08), float2(0.54, 0.085), 0.02), p.z - 8.6, 0.27, 0.01), 7);
    return hit;
}

Material material(int m, float3 p, thread float3 &n) {
    if (m == 1) {
        n = normalize(n + 0.05 * (float3(noise(p.xy * 71 + p.z * float2(51, -43)), noise(p.yz * 73 + p.x * float2(47, -53)), noise(p.zx * 69 + p.y * float2(-49, 57))) - 0.5));
        return {float3(0.020, 0.0205, 0.022), 0, 0.46, 0};
    }
    if (m == 2) return {float3(0.022, 0.022, 0.024), 0, 0.33, 0};
    if (m == 4) return {float3(0.62, 0.012, 0.02), 0, 0.28, 0};
    if (m == 5) return {float3(0.72, 0.72, 0.74), 1, 0.25, 0};
    if (m == 6) return {float3(0.8), 0, 0.4, float3(0.75, 0.85, 1.0) * 1.1};
    if (m == 7) return {float3(0.02, 0.05, 0.22), 0, 0.4, 0};
    return {float3(0.008), 0, 0.5, 0};
}
#endif

#if DEVICE == 1 || DEVICE == 5
#if DEVICE == 1
constant float lift = 0;
#else
constant float lift = 0.8;
#endif

inline bool occupied(float2 c);
inline bool printed(float2 p);

inline void shell(thread Hit &hit, float3 p, float2 half2, float depth, float r, int tongue) {
    float d2 = rect2(p.xy, half2, r);
    float body = extrude(d2, p.z + depth, depth, 0.012);
    float hollow = max(rect2(p.xy, half2 - 0.028, max(r - 0.02, 0.01)), -(p.z + depth * 1.3));
    add(hit, max(body, -hollow), 5);
    add(hit, extrude(rect2(p.xy - float2(0, 0.012), half2 * float2(0.7, 0.24), 0.01), p.z + depth * 0.95, depth * 0.72, 0.008), tongue);
}

inline void scatter(thread Hit &hit, float3 p, float y) {
    if (y > 0.25) return;
    float2 size = float2(0.2, 0.145);
    float2 id = floor(p.xz / size);
    float2 local = p.xz - (id + 0.5) * size;
    float seed = hash21(id + 3.7);
    float border = min(size.x * 0.5 - abs(local.x), size.y * 0.5 - abs(local.y)) + 0.022;
    float part = 1e3;
    if (seed > 0.36 && !occupied((id + 0.5) * size)) {
        bool turned = hash21(id + 9.1) > 0.62;
        float2 q = turned ? local.yx : local;
        float2 h = mix(float2(0.042, 0.022), float2(0.058, 0.032), hash21(id + 5.5));
        float height = h.y * 0.85;
        part = box3(float3(q.x, y - height, q.y), float3(h.x, height, h.y), 0.005);
        float tone = hash21(id + 1.3);
        add(hit, part, abs(q.x) > h.x * 0.58 ? 8 : (tone > 0.42 ? 9 : 10));
    }
    hit.d = min(hit.d, max(border, y - 0.06));
}

inline float traces(float2 p) {
    float2 q = p / 0.135;
    float2 id = floor(q), f = fract(q) - 0.5;
    float seed = hash21(id + 17.3);
    float w = 0.075;
    if (seed < 0.40) { float a = abs(f.x + f.y - 0.5) * 0.707, b = abs(f.x + f.y + 0.5) * 0.707; return 1 - smoothstep(w, w + 0.05, min(a, b)); }
    if (seed < 0.78) { float a = abs(f.x - f.y - 0.5) * 0.707, b = abs(f.x - f.y + 0.5) * 0.707; return 1 - smoothstep(w, w + 0.05, min(a, b)); }
    if (seed < 0.92) return 1 - smoothstep(w, w + 0.05, abs(f.y));
    return 1 - smoothstep(0.2, 0.26, length(f));
}

Material material(int m, float3 p, thread float3 &n) {
    p.y += lift;
    if (m == 1) {
        float t = p.y > 0.066 ? traces(p.xz) : 0;
        float copper = smoothstep(0.35, 0.65, noise(p.xz * 1.3 + 4)) * 0.35;
        float3 c = mix(float3(0.004, 0.105, 0.036), float3(0.012, 0.185, 0.062), max(t, copper));
        bool silk = abs(p.y) > 0.066 && printed(p.xz);
        if (silk) return {float3(0.72), 0, 0.6, 0};
        return {c, 0, 0.24, 0};
    }
    if (m == 2) return {float3(0.95, 0.66, 0.27), 1, 0.24, 0};
    if (m == 4) {
        n = normalize(n + 0.02 * (float3(noise(p.xz * 60), 0, noise(p.zx * 60 + 5)) - 0.5));
        return {float3(0.70, 0.70, 0.71), 1, 0.27, 0};
    }
    if (m == 5) return {float3(0.74, 0.74, 0.75), 1, 0.22, 0};
    if (m == 6) return {float3(0.62, 0.58, 0.50), 0, 0.45, 0};
    if (m == 7) return {float3(0.035, 0.028, 0.025), 0, 0.4, 0};
    if (m == 8) return {float3(0.78, 0.77, 0.75), 1, 0.3, 0};
    if (m == 9) return {float3(0.33, 0.20, 0.10), 0, 0.45, 0};
    if (m == 11) return {float3(0.012, 0.075, 0.42), 0, 0.35, 0};
    if (m == 12) return {float3(0.70, 0.69, 0.66), 0, 0.4, 0};
    if (m == 10) return {float3(0.02), 0, 0.4, 0};
    n = normalize(n + 0.03 * (float3(noise(p.xz * 90), 0, noise(p.zx * 90 + 5)) - 0.5));
    return {float3(0.018, 0.018, 0.02), 0, 0.42, 0};
}
#endif

#if DEVICE == 1
constant float3 bounds = float3(3.4, 0.45, 1.75);
constant float epsilon = 0.00025;

inline bool occupied(float2 c) {
    return rect2(c - float2(-2.45, 0.08), float2(0.9, 0.86), 0) < 0 || rect2(c - float2(-0.35, 0.02), float2(0.87, 0.87), 0) < 0
        || rect2(c - float2(1.37, -0.12), float2(0.72, 0.68), 0) < 0 || rect2(c - float2(3.0, 0), float2(0.32, 1.05), 0) < 0
        || rect2(c - float2(-2.01, 1.2), float2(0.72, 0.52), 0) < 0 || rect2(c - float2(0.89, 1.3), float2(0.52, 0.42), 0) < 0
        || rect2(c - float2(2.15, 1.3), float2(0.52, 0.42), 0) < 0 || c.y < -0.82 || c.y > 1.34 || abs(c.x) > 2.95
        || length(abs(c) - float2(2.9, 1.15)) < 0.42;
}

inline bool printed(float2 p) {
    return abs(rect2(p - float2(0, -1.15), float2(2.62, 0.29), 0.03)) < 0.011
            || abs(rect2(p - float2(-0.35, 0.02), float2(0.85, 0.85), 0.03)) < 0.011 || abs(rect2(p - float2(1.37, -0.12), float2(0.7, 0.66), 0.03)) < 0.009;
}

Hit map(float3 p) {
    float outline = rect2(p.xz, float2(3.25, 1.5), 0.3);
    Hit hit = {extrude(outline, p.y, 0.07, 0.008), 1};

    float2 corner = abs(p.xz) - float2(2.9, 1.15);
    add(hit, max(length(corner) - 0.29, abs(p.y) - 0.0745), 2);
    cut(hit, max(length(corner) - 0.1375, abs(p.y) - 0.3), 2);

    float2 grid = p.xz - float2(0, -1.15);
    float2 index = clamp(round(grid / 0.254 - 0.5), float2(-10, -1), float2(9, 0));
    float2 pin = grid - (index + 0.5) * 0.254;
    float2 square = abs(pin);
    float pad = index.x == -10 && index.y == 0 ? max(square.x, square.y) - 0.083 : length(pin) - 0.09;
    add(hit, max(pad, abs(p.y) - 0.0755), 2);
    cut(hit, max(length(pin) - 0.051, abs(p.y) - 0.3), 2);

    if (p.y < 0.05) return hit;
    float y = p.y - 0.07;

    float chip = extrude(rect2(p.xz - float2(-0.35, 0.02), float2(0.75, 0.75), 0.03), y - 0.055, 0.055, 0.012);
    add(hit, chip, 3);
    cut(hit, max(length(p.xz - float2(-0.96, 0.63)) - 0.045, abs(y - 0.115) - 0.012), 3);

    add(hit, extrude(rect2(p.xz - float2(1.37, -0.12), float2(0.61, 0.57), 0.05), y - 0.07, 0.07, 0.02), 4);
    float2 vent = abs(p.xz - float2(1.37, -0.12)) - float2(0.47, 0.43);
    cut(hit, max(length(vent) - 0.032, abs(y - 0.14) - 0.02), 3);

    float3 card = float3(p.x + 2.5, y - 0.075, p.z - 0.08);
    add(hit, extrude(rect2(card.xz, float2(0.75, 0.74), 0.05), card.y, 0.072, 0.014), 4);
    cut(hit, extrude(rect2(card.xz - float2(0.42, 0), float2(0.09, 0.34), 0.04), card.y - 0.07, 0.03, 0.004), 3);
    cut(hit, extrude(rect2(card.xz - float2(-0.3, 0.45), float2(0.2, 0.05), 0.02), card.y - 0.07, 0.03, 0.004), 3);
    cut(hit, max(rect2(card.yz, float2(0.03, 0.55), 0.01), card.x + 0.6), 3);

    add(hit, extrude(rect2(p.xz - float2(3.02, 0), float2(0.13, 0.86), 0.02), y - 0.055, 0.055, 0.01), 6);
    add(hit, extrude(rect2(p.xz - float2(3.16, 0), float2(0.075, 0.93), 0.03), y - 0.05, 0.045, 0.01), 7);

    shell(hit, float3(p.x + 2.01, y - 0.16, p.z - 1.56), float2(0.56, 0.16), 0.38, 0.05, 3);
    shell(hit, float3(p.x - 0.89, y - 0.135, p.z - 1.57), float2(0.375, 0.13), 0.28, 0.06, 3);
    shell(hit, float3(p.x - 2.15, y - 0.135, p.z - 1.57), float2(0.375, 0.13), 0.28, 0.06, 3);

    scatter(hit, p, y);
    return hit;
}

#endif

#if DEVICE == 2 || DEVICE == 3
constant float3 bounds = float3(15.9, 11.8, 19.5);
constant float epsilon = 0.0008;
constant float lean = 0.33;

inline float3 lidSpace(float3 p) {
    float3 q = p - float3(0, 0.78, -10.55);
    q.yz = rot(lean) * q.yz;
    return q - float3(0, 10.75, 0);
}

Hit map(float3 p) {
    p.y += 10.6;
    float body2 = rect2(p.xz, float2(15.62, 11.05), 1.15);
    Hit hit = {extrude(body2, p.y, 0.56, 0.2), 1};
    cut(hit, extrude(rect2(p.xy - float2(0, 0.62), float2(2.9, 0.2), 0.18), p.z - 11.1, 0.42, 0.1), 1);

    if (p.y > 0.2 && p.y < 2) {
        float2 k = p.xz - float2(0, -3.7);
        float well = rect2(k, float2(13.75, 5.35), 0.35);
        cut(hit, extrude(well, p.y - 0.56, 0.1, 0.02), 3);
        if (well < 0) {
            float2 pitch = float2(1.94, 1.76);
            float2 id = float2(clamp(round(k.x / pitch.x - 0.5), -7.0, 6.0), clamp(floor(k.y / pitch.y) + 0.5, -2.5, 2.5));
            float2 local = k - float2(id.x + 0.5, id.y) * pitch;
            float2 h = float2(0.86, 0.77);
            if (id.y > 2 && id.x > -4 && id.x < 2) { local = k - float2(-0.97, id.y * pitch.y); h = float2(4.75, 0.77); }
            add(hit, extrude(rect2(local, h, 0.17), p.y - 0.505, 0.045, 0.03), 4);
        }
        float pad = rect2(p.xz - float2(0, 6.35), float2(6.5, 4.05), 0.45);
        cut(hit, max(abs(pad) - 0.025, abs(p.y - 0.56) - 0.03), 3);
        float2 dots = fract(p.xz / 0.26) * 0.26 - 0.13;
        if (abs(p.x) > 14.12 && abs(p.x) < 15.08 && abs(p.z + 3.7) < 5.2) cut(hit, max(length(dots) - 0.062, abs(p.y - 0.56) - 0.05), 3);
    }

    float hinge = extrude(length(p.yz - float2(0.62, -10.55)) - 0.42, p.x, 12.4, 0.05);
    add(hit, hinge, 3);

    float3 q = lidSpace(p);
    float lid2 = rect2(q.xy, float2(15.62, 10.75), 1.0);
    Hit lid = {extrude(lid2, q.z, 0.24, 0.1), 1};
    cut(lid, extrude(rect2(q.xy, float2(15.46, 10.59), 0.86), q.z - 0.26, 0.06, 0.005), 3);
    add(lid, extrude(rect2(q.xy, float2(15.42, 10.55), 0.84), q.z - 0.16, 0.06, 0.01), rect2(q.xy - float2(0, 0.16), float2(14.98, 9.96), 0.5) < 0 ? 6 : 5);
    add(hit, lid.d, lid.m);
    return hit;
}

inline float3 wallpaper(float2 uv) {
    float2 p = float2(uv.x * 1.5, uv.y);
    p += 0.09 * float2(sin(p.y * 4.2 + 0.6), sin(p.x * 3.4 + 1.9));
    float3 c = mix(float3(0.006, 0.014, 0.050), float3(0.012, 0.050, 0.115), uv.y);
    c += float3(0.02, 0.30, 0.42) * exp(-dot(p - float2(0.10, 0.92), p - float2(0.10, 0.92)) * 4.0);
    c += float3(0.42, 0.035, 0.13) * exp(-dot(p - float2(0.95, 0.30), p - float2(0.95, 0.30)) * 5.5);
    c += float3(0.80, 0.26, 0.10) * exp(-dot(p - float2(1.42, 0.08), p - float2(1.42, 0.08)) * 6.5);
    c += float3(0.07, 0.05, 0.34) * exp(-dot(p - float2(0.55, 0.45), p - float2(0.55, 0.45)) * 5.0);
    return c;
}

Material material(int m, float3 p, thread float3 &n) {
    if (m == 1) {
        n = normalize(n + 0.02 * (float3(noise(p.xy * 71 + p.z * float2(51, -43)), noise(p.yz * 73 + p.x * float2(47, -53)), noise(p.zx * 69 + p.y * float2(-49, 57))) - 0.5));
        return {float3(0.80, 0.80, 0.81), 1, 0.36, 0};
    }
    if (m == 4) return {float3(0.018), 0, 0.5, 0};
    if (m == 5) return {float3(0.004), 0, 0.08, 0};
    if (m == 6) {
        p.y += 10.6;
        float3 q = lidSpace(p);
        float2 uv = (q.xy - float2(0, 0.16)) / float2(29.96, 19.92) + 0.5;
        #if DEVICE == 2
        return {float3(0.004), 0, 0.09, wallpaper(uv) * 0.82};
        #else
        float sheen = smoothstep(0.30, 1.25, uv.x * 0.55 + uv.y * 0.75);
        return {float3(0.004), 0, 0.09, float3(0.034, 0.036, 0.042) * sheen};
        #endif
    }
    return {float3(0.010), 0, 0.5, 0};
}
#endif

#if DEVICE == 4
constant float3 bounds = float3(6.5, 2.7, 6.5);
constant float epsilon = 0.0005;

inline void port(thread Hit &hit, float3 p, float d2) {
    cut(hit, max(d2, abs(p.z - 6.35) - 0.7), 3);
    add(hit, max(abs(d2 - 0.012) - 0.012, abs(p.z - 5.95) - 0.33), 2);
}

Hit map(float3 p) {
    float outline = rect2(p.xz, float2(6.35, 6.35), 2.35);
    Hit hit = {extrude(outline, p.y - 0.12, 2.38, 0.16), 1};
    add(hit, extrude(rect2(p.xz, float2(5.7, 5.7), 2.0), p.y + 2.35, 0.2, 0.04), 3);
    if (p.z < 5) return hit;

    float2 q = p.xy - float2(0, -0.35);
    port(hit, p, rect2(q - float2(-2.75, 0), float2(0.165, 0.46), 0.165));
    add(hit, extrude(rect2(q - float2(-2.75, 0), float2(0.045, 0.32), 0.02), p.z - 5.85, 0.3, 0.01), 3);
    port(hit, p, rect2(q - float2(-1.45, 0), float2(0.165, 0.46), 0.165));
    add(hit, extrude(rect2(q - float2(-1.45, 0), float2(0.045, 0.32), 0.02), p.z - 5.85, 0.3, 0.01), 3);
    port(hit, p, length(q - float2(3.0, 0)) - 0.21);
    float led = length(q - float2(1.95, 0));
    cut(hit, max(led - 0.075, abs(p.z - 6.35) - 0.03), 4);
    return hit;
}

Material material(int m, float3 p, thread float3 &n) {
    if (m == 1) {
        n = normalize(n + 0.025 * (float3(noise(p.xy * 71 + p.z * float2(51, -43)), noise(p.yz * 73 + p.x * float2(47, -53)), noise(p.zx * 69 + p.y * float2(-49, 57))) - 0.5));
        return {float3(0.82, 0.82, 0.83), 1, 0.36, 0};
    }
    if (m == 2) return {float3(0.6, 0.6, 0.62), 1, 0.3, 0};
    if (m == 4) return {float3(0.9), 0, 0.4, float3(1.6)};
    return {float3(0.008), 0, 0.5, 0};
}
#endif

#if DEVICE == 5
constant float3 bounds = float3(4.6, 0.92, 3.1);
constant float epsilon = 0.0004;

constant float2 header = float2(-1.0, -2.45), soc = float2(-1.32, -0.42), memory = float2(0.32, -0.42), radio = float2(-2.95, -1.12), hub = float2(1.98, 0.42), phy = float2(1.6, -1.42);

inline bool occupied(float2 c) {
    return rect2(c - header, float2(2.7, 0.42), 0) < 0 || rect2(c - soc, float2(0.86, 0.86), 0) < 0 || rect2(c - memory, float2(0.62, 0.86), 0) < 0
        || rect2(c - radio, float2(0.72, 0.62), 0) < 0 || rect2(c - hub, float2(0.46, 0.46), 0) < 0 || rect2(c - phy, float2(0.42, 0.42), 0) < 0
        || rect2(c - float2(-3.86, 0), float2(0.3, 1.25), 0) < 0 || rect2(c - float2(0.42, 1.62), float2(0.3, 1.25), 0) < 0
        || rect2(c - float2(-3.13, 2.4), float2(0.6, 0.55), 0) < 0 || rect2(c - float2(-1.65, 2.4), float2(0.5, 0.6), 0) < 0 || rect2(c - float2(-0.3, 2.4), float2(0.5, 0.6), 0) < 0
        || rect2(c - float2(1.15, 2.1), float2(0.5, 0.85), 0) < 0 || rect2(c - float2(-2.95, 1.3), float2(0.75, 0.38), 0) < 0
        || c.x > 2.2 || c.x < -4.1 || abs(c.y) > 2.65 || length(float2(abs(c.x + 1.0), abs(c.y)) - float2(2.9, 2.45)) < 0.45;
}

inline bool printed(float2 p) {
    return abs(rect2(p - header, float2(2.64, 0.35), 0.03)) < 0.012 || abs(rect2(p - soc, float2(0.86, 0.86), 0.03)) < 0.012
        || abs(rect2(p - memory, float2(0.6, 0.86), 0.03)) < 0.01 || abs(rect2(p - radio, float2(0.7, 0.6), 0.03)) < 0.01;
}

inline void chip(thread Hit &hit, float3 p, float y, float2 at, float2 half2, float h, int m) {
    add(hit, extrude(rect2(p.xz - at, half2, 0.03), y - h, h, 0.012), m);
}

inline void usb(thread Hit &hit, float3 p, int tongue) {
    float2 q = p.xy - float2(0, 0.79);
    add(hit, extrude(rect2(q, float2(0.66, 0.77), 0.03), p.z + 0.88, 0.86, 0.015), 5);
    add(hit, extrude(rect2(q, float2(0.71, 0.82), 0.05), p.z + 0.03, 0.025, 0.01), 5);
    q.y = abs(q.y) - 0.385;
    cut(hit, extrude(rect2(q, float2(0.6, 0.285), 0.02), p.z + 0.3, 0.8, 0.004), 5);
    add(hit, extrude(rect2(float2(p.x, p.y - (p.y > 0.79 ? 1.255 : 0.485)), float2(0.53, 0.085), 0.01), p.z + 0.65, 0.55, 0.01), tongue);
}

Hit map(float3 p) {
    p.y += lift;
    Hit hit = {extrude(rect2(p.xz, float2(4.25, 2.8), 0.3), p.y, 0.07, 0.008), 1};

    float2 corner = float2(abs(p.x + 1.0), abs(p.z)) - float2(2.9, 2.45);
    add(hit, max(length(corner) - 0.3, abs(p.y) - 0.0745), 2);
    cut(hit, max(length(corner) - 0.1375, abs(p.y) - 0.3), 2);

    float y = p.y - 0.07;
    if (y < -0.3) return hit;

    chip(hit, p, y, header, float2(2.54, 0.25), 0.125, 3);
    float2 grid = p.xz - header;
    float2 pin = grid - (clamp(round(grid / 0.254 - 0.5), float2(-10, -1), float2(9, 0)) + 0.5) * 0.254;
    add(hit, box3(float3(pin.x, y - 0.42, pin.y), float3(0.032, 0.42, 0.032), 0.012), 2);

    chip(hit, p, y, soc, float2(0.75, 0.75), 0.03, 7);
    add(hit, extrude(rect2(p.xz - soc, float2(0.66, 0.66), 0.14), y - 0.11, 0.08, 0.03), 4);
    chip(hit, p, y, memory, float2(0.5, 0.75), 0.05, 3);
    add(hit, extrude(rect2(p.xz - radio, float2(0.6, 0.5), 0.08), y - 0.075, 0.075, 0.025), 4);
    chip(hit, p, y, hub, float2(0.35, 0.35), 0.045, 3);
    chip(hit, p, y, phy, float2(0.3, 0.3), 0.045, 3);
    chip(hit, p, y, float2(-3.3, 1.3), float2(0.22, 0.22), 0.1, 10);
    chip(hit, p, y, float2(-2.62, 1.3), float2(0.2, 0.2), 0.05, 3);

    for (int i = 0; i < 2; i++) {
        float2 slot = p.xz - (i == 0 ? float2(-3.86, 0) : float2(0.42, 1.62));
        add(hit, extrude(rect2(slot, float2(0.125, 1.1), 0.02), y - 0.2, 0.2, 0.012), 12);
        add(hit, extrude(rect2(slot, float2(0.15, 1.13), 0.03), y - 0.46, 0.07, 0.012), 7);
        cut(hit, extrude(rect2(slot - float2(0.02, 0), float2(0.03, 0.95), 0.01), y - 0.5, 0.06, 0.004), 3);
    }

    shell(hit, float3(p.x + 3.13, y - 0.165, p.z - 2.92), float2(0.45, 0.16), 0.37, 0.15, 3);
    shell(hit, float3(p.x + 1.65, y - 0.165, p.z - 2.92), float2(0.35, 0.16), 0.4, 0.06, 3);
    shell(hit, float3(p.x + 0.3, y - 0.165, p.z - 2.92), float2(0.35, 0.16), 0.4, 0.06, 3);

    float3 jack = float3(p.x - 1.15, y - 0.3, p.z);
    add(hit, extrude(rect2(jack.xy, float2(0.34, 0.3), 0.03), jack.z - 2.2, 0.6, 0.015), 3);
    add(hit, extrude(length(jack.xy) - 0.29, jack.z - 2.85, 0.2, 0.015), 3);
    cut(hit, extrude(length(jack.xy) - 0.175, jack.z - 2.9, 0.6, 0.004), 7);

    usb(hit, float3(p.z - 0.1, y, p.x - 4.53), 11);
    usb(hit, float3(p.z - 1.9, y, p.x - 4.53), 3);

    float3 lan = float3(p.z + 1.775, y, p.x - 4.45);
    add(hit, extrude(rect2(lan.xy - float2(0, 0.675), float2(0.8, 0.675), 0.04), lan.z + 1.06, 1.06, 0.015), 5);
    cut(hit, extrude(min(rect2(lan.xy - float2(0, 0.66), float2(0.59, 0.38), 0.02), rect2(lan.xy - float2(0, 0.24), float2(0.3, 0.14), 0.02)), lan.z + 0.2, 0.9, 0.004), 3);
    add(hit, extrude(rect2(float2(abs(lan.x) - 0.6, lan.y - 1.18), float2(0.11, 0.07), 0.02), lan.z + 0.05, 0.055, 0.005), 12);

    scatter(hit, p, y);
    return hit;
}
#endif

inline float soft(float2 q, float2 h, float edge) { return 1 - smoothstep(-edge, edge, rect2(q, h, 0.08)); }

inline float3 studio(float3 p, float3 d, float azimuth) {
    d.xz = rot(-azimuth) * d.xz;
    p.xz = rot(-azimuth) * p.xz;
    p /= length(bounds) * 1.5;
    float3 c = mix(float3(0.06, 0.06, 0.065), float3(0.36, 0.37, 0.39), smoothstep(-0.4, 1.0, d.y));
    if (d.y > 0) {
        float2 q = p.xz + d.xz * (1 - p.y) / d.y;
        c += float3(1.0, 0.985, 0.96) * TOP * soft(q - float2(-0.35, -0.75), float2(1.25, 0.8), 0.55);
    }
    if (d.x < 0) c += float3(0.95, 0.97, 1.0) * LEFT * soft(p.zy + d.zy * (1 + p.x) / -d.x - float2(0.35, 0.45), float2(0.55, 0.75), 0.2);
    if (d.x > 0) c += float3(1.0, 0.97, 0.94) * RIGHT * soft(p.zy + d.zy * (1 - p.x) / d.x - float2(0.05, 0.55), float2(0.28, 0.8), 0.15);
    if (d.z > 0) c += FRONT * soft(p.xy + d.xy * (1 - p.z) / d.z - float2(-0.25, 0.7), float2(0.9, 0.42), 0.45);
    return c;
}

inline float3 normalAt(float3 p) {
    float2 e = float2(epsilon * 1.5, -epsilon * 1.5);
    return normalize(e.xyy * map(p + e.xyy).d + e.yyx * map(p + e.yyx).d + e.yxy * map(p + e.yxy).d + e.xxx * map(p + e.xxx).d);
}

inline bool march(float3 ro, float3 rd, thread float &t, thread int &m) {
    float3 inv = 1 / rd, a = (-bounds - ro) * inv, b = (bounds - ro) * inv;
    float3 lo = min(a, b), hi = max(a, b);
    float near = max(max(lo.x, max(lo.y, lo.z)), 0.0), far = min(hi.x, min(hi.y, hi.z));
    if (near > far) return false;
    t = near;
    for (int i = 0; i < 260 && t < far; i++) {
        Hit hit = map(ro + rd * t);
        if (hit.d < epsilon) { m = hit.m; return true; }
        t += hit.d * 0.92;
    }
    return false;
}

inline void basis(float3 n, thread float3 &t, thread float3 &b) {
    float s = n.z >= 0 ? 1.0 : -1.0, a = -1 / (s + n.z), c = n.x * n.y * a;
    t = float3(1 + s * n.x * n.x * a, s * c, -s * n.x);
    b = float3(c, s + n.y * n.y * a, -n.y);
}

inline float smith(float c, float a2) { return 2 * c / (c + sqrt(a2 + (1 - a2) * c * c)); }

kernel void render(texture2d<float, access::read_write> image [[texture(0)]], constant Uniforms &u [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
    uint seed = (id.x * 1973u + id.y * 9277u + u.frame.x * 26699u) | 1u;
    pcg(seed);
    float3 forward = normalize(u.target.xyz - u.eye.xyz), right = normalize(cross(forward, float3(0, 1, 0))), up = cross(right, forward);
    float2 size = float2(image.get_width(), image.get_height());
    float4 sum = 0;

    for (uint s = 0; s < u.frame.y; s++) {
        float2 jitter = float2(rnd(seed) + rnd(seed), rnd(seed) + rnd(seed)) * 0.75 - 0.25;
        float2 ndc = ((float2(id) + jitter) / size * 2 - 1) * float2(size.x / size.y, -1) * u.lens.x;
        float3 ro = u.eye.xyz, rd = normalize(forward + right * ndc.x + up * ndc.y);
        float3 light = 0, through = 1;
        bool seen = false;

        for (int bounce = 0; bounce < 7; bounce++) {
            float t; int m;
            if (!march(ro, rd, t, m)) { if (bounce > 0) light += through * studio(ro, rd, u.lens.y); break; }
            seen = true;

            float3 p = ro + rd * t, geometric = normalAt(p), n = geometric;
            Material mat = material(m, p, n);
            float3 v = -rd;
            if (dot(n, v) < 0.01) n = geometric;
            light += through * mat.emit * (bounce == 0 ? 1.0 : 0.3);

            float3 f0 = mix(float3(0.04), mat.albedo, mat.metal);
            float cosine = saturate(dot(n, v));
            float fresnel = 0.04 + 0.96 * pow(1 - cosine, 5.0);
            float chance = mat.metal > 0.5 ? 1.0 : clamp(fresnel * 2.0, 0.2, 0.85);
            float3 tangent, bitangent, next;
            basis(n, tangent, bitangent);

            if (rnd(seed) < chance) {
                float alpha = max(mat.rough * mat.rough, 0.002);
                float3 local = normalize(float3(dot(v, tangent) * alpha, dot(v, bitangent) * alpha, max(dot(v, n), 0.001)));
                float phi = 6.2831853 * rnd(seed), z = (1 - rnd(seed)) * (1 + local.z) - local.z, r = sqrt(saturate(1 - z * z));
                float3 h = float3(r * cos(phi), r * sin(phi), z) + local;
                h = normalize(float3(h.xy * alpha, max(h.z, 0.0)));
                float3 half3 = tangent * h.x + bitangent * h.y + n * h.z;
                next = reflect(rd, half3);
                float nl = dot(n, next);
                if (nl <= 0 || dot(geometric, next) <= 0) break;
                float3 f = f0 + (1 - f0) * pow(1 - saturate(dot(v, half3)), 5.0);
                through *= f * smith(nl, alpha * alpha) / chance;
            } else {
                float phi = 6.2831853 * rnd(seed), r2 = rnd(seed), r = sqrt(r2);
                next = normalize(tangent * (r * cos(phi)) + bitangent * (r * sin(phi)) + n * sqrt(1 - r2));
                if (dot(geometric, next) <= 0) break;
                through *= mat.albedo * (1 - fresnel) / (1 - chance);
            }

            ro = p + geometric * epsilon * 4;
            rd = next;
            if (max(through.x, max(through.y, through.z)) < 0.003) break;
        }
        if (seen) sum += float4(min(light, 12.0), 1);
    }
    image.write(image.read(id) + float4(sum.rgb, sum.a), id);
}
"""

struct Shot {
    let name: String, device: Int, azimuth: Float, elevation: Float, distance: Float, tangent: Float, target: SIMD3<Float>, size: (Int, Int), exposure: Float
    let top: Float, left: Float, right: Float, front: Float
}

let shots = [
    Shot(name: "thinkcentre-m720q", device: 0, azimuth: 0.50, elevation: 0.36, distance: 62, tangent: 0.115, target: [0, -0.1, 0], size: (1800, 900), exposure: 1.35, top: 0.9, left: 3.4, right: 6.0, front: 3.6),
    Shot(name: "pi-zero-2-w", device: 1, azimuth: -0.42, elevation: 0.80, distance: 24, tangent: 0.116, target: [0, 0, 0.05], size: (1800, 1300), exposure: 0.74, top: 1.2, left: 2.6, right: 2.4, front: 0.9),
    Shot(name: "pi-4", device: 5, azimuth: 0.52, elevation: 0.62, distance: 34, tangent: 0.135, target: [0, 0, 0], size: (1800, 1300), exposure: 0.8, top: 1.2, left: 2.6, right: 3.0, front: 2.6),
    Shot(name: "macbook-pro-14", device: 2, azimuth: 0, elevation: 0.16, distance: 105, tangent: 0.132, target: [0, -1.6, -2], size: (1800, 1300), exposure: 1.0, top: 3.0, left: 1.6, right: 2.0, front: 0.0),
    Shot(name: "macbook-pro-14-asleep", device: 3, azimuth: 0, elevation: 0.16, distance: 105, tangent: 0.132, target: [0, -1.6, -2], size: (1800, 1300), exposure: 1.0, top: 3.0, left: 1.6, right: 2.0, front: 0.0),
    Shot(name: "mac-mini", device: 4, azimuth: 0, elevation: 0.30, distance: 48, tangent: 0.098, target: [0, 0, 0], size: (1800, 1000), exposure: 1.02, top: 1.8, left: 1.35, right: 1.7, front: 1.75),
]

func tone(_ x: Float) -> Float {
    let y = x < 0.6 ? x : 0.6 + 0.4 * (1 - exp(-(x - 0.6) / 0.4))
    return y <= 0.0031308 ? y * 12.92 : 1.055 * pow(y, 1 / 2.4) - 0.055
}

let arguments = CommandLine.arguments
let output = URL(filePath: arguments.count > 1 ? arguments[1] : ".")
let only = arguments.count > 2 && arguments[2] != "all" ? arguments[2] : nil
let samples = arguments.count > 3 ? Int(arguments[3])! : 1536
let gpu = MTLCreateSystemDefaultDevice()!
let queue = gpu.makeCommandQueue()!

for shot in shots where only == nil || only == shot.name {
    let defines = "#define DEVICE \(shot.device)\n#define TOP \(shot.top)f\n#define LEFT \(shot.left)f\n#define RIGHT \(shot.right)f\n#define FRONT \(shot.front)f\n"
    let library = try gpu.makeLibrary(source: defines + shader, options: nil)
    let pipeline = try gpu.makeComputePipelineState(function: library.makeFunction(name: "render")!)

    let (width, height) = shot.size
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
    descriptor.usage = [.shaderRead, .shaderWrite]
    descriptor.storageMode = .shared
    let texture = gpu.makeTexture(descriptor: descriptor)!
    texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: [Float](repeating: 0, count: width * height * 4), bytesPerRow: width * 16)

    let direction = SIMD3(sin(shot.azimuth) * cos(shot.elevation), sin(shot.elevation), cos(shot.azimuth) * cos(shot.elevation))
    let eye = shot.target + direction * shot.distance
    let perPass = 4
    for pass in 0..<(samples / perPass) {
        var uniforms = (SIMD4(eye, 0), SIMD4(shot.target, 0), SIMD4(shot.tangent, shot.azimuth, 0, 0), SIMD4<UInt32>(UInt32(pass + 1), UInt32(perPass), 0, 0))
        let commands = queue.makeCommandBuffer()!
        let encoder = commands.makeComputeCommandEncoder()!
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setBytes(&uniforms, length: MemoryLayout.size(ofValue: uniforms), index: 0)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { fatalError("\(shot.name): \(error)") }
    }

    var pixels = [Float](repeating: 0, count: width * height * 4)
    texture.getBytes(&pixels, bytesPerRow: width * 16, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for index in 0..<(width * height) {
        let hits = pixels[index * 4 + 3]
        guard hits > 0 else { continue }
        let alpha = min(hits / Float(samples), 1)
        for channel in 0..<3 {
            bytes[index * 4 + channel] = UInt8(min(max(tone(pixels[index * 4 + channel] / hits * shot.exposure) * alpha, 0), 1) * 255 + 0.5)
        }
        bytes[index * 4 + 3] = UInt8(alpha * 255 + 0.5)
    }

    let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let covered = (0..<(width * height)).filter { bytes[$0 * 4 + 3] > 2 }
    let columns = covered.map { $0 % width }
    let left = columns.min()!, top = covered.first! / width
    let cropped = context.makeImage()!.cropping(to: CGRect(x: left, y: top, width: columns.max()! - left + 1, height: covered.last! / width - top + 1))!

    let scale = 1200 / Double(max(cropped.width, cropped.height))
    let scaled = CGContext(data: nil, width: Int(Double(cropped.width) * scale), height: Int(Double(cropped.height) * scale), bitsPerComponent: 8, bytesPerRow: 0, space: context.colorSpace!, bitmapInfo: context.bitmapInfo.rawValue)!
    scaled.interpolationQuality = .high
    scaled.draw(cropped, in: CGRect(x: 0, y: 0, width: scaled.width, height: scaled.height))

    let file = CGImageDestinationCreateWithURL(output.appending(path: "\(shot.name).png") as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(file, scaled.makeImage()!, nil)
    CGImageDestinationFinalize(file)
    print("rendered \(shot.name)")
}
