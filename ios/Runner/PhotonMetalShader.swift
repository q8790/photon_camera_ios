import Foundation

/// Metal shader 源码（运行时编译为 MTLLibrary，AOT 安全、不依赖 .metal 构建规则）
///
/// 注意：全部使用 MSL 标准函数（fmod / floor / pow / smoothstep / mix），
/// 不使用 GLSL 的 mod()，向量与标量运算显式转换，避免运行时编译失败。
let kPhotonShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float exposure;
    float contrast;
    float highlights;
    float shadows;
    float saturation;
    float temperature;
    float tint;
    float vignette;
    float grain;
    float fade;
    float bleachBypass;
    float bloom;
    float sharpen;
    float lutStrength;
    float lutSize;
    float lutEnabled;
    float mirror;
    float time;
    float width;
    float height;
};

struct VSOut {
    float4 pos [[position]];
    float2 uv [[user(locn0)]];
};

vertex VSOut photonVertex(uint vid [[vertex_id]]) {
    VSOut o;
    float2 p;
    float2 q;
    if (vid == 0) {
        p = float2(-1.0, -1.0);
        q = float2(0.0, 1.0);
    } else if (vid == 1) {
        p = float2(1.0, -1.0);
        q = float2(1.0, 1.0);
    } else if (vid == 2) {
        p = float2(-1.0, 1.0);
        q = float2(0.0, 0.0);
    } else {
        p = float2(1.0, 1.0);
        q = float2(1.0, 0.0);
    }
    o.pos = float4(p, 0.0, 1.0);
    o.uv = q;
    return o;
}

float3 toLinear(float3 c) {
    return pow(max(c, float3(0.0)), float3(2.2));
}

float3 toSRGB(float3 c) {
    return pow(max(c, float3(0.0)), float3(1.0 / 2.2));
}

/// 2D atlas 3D LUT 三线性采样（8x8 切片，片内 x=R, y=G, 切片=B）
float3 sampleLutAtlas(texture2d<float, access::sample> lut, sampler s, float3 c, float n) {
    float3 v = clamp(c, float3(0.0), float3(1.0)) * (n - 1.0);
    float b0 = floor(v.z);
    float b1 = min(b0 + 1.0, n - 1.0);
    float fb = v.z - b0;
    float tile = 8.0 * n;
    float tx0 = fmod(b0, 8.0) * n;
    float ty0 = floor(b0 / 8.0) * n;
    float tx1 = fmod(b1, 8.0) * n;
    float ty1 = floor(b1 / 8.0) * n;
    float2 p0 = float2((v.x + tx0 + 0.5) / tile, (v.y + ty0 + 0.5) / tile);
    float2 p1 = float2((v.x + tx1 + 0.5) / tile, (v.y + ty1 + 0.5) / tile);
    float3 c0 = lut.sample(s, p0).rgb;
    float3 c1 = lut.sample(s, p1).rgb;
    return mix(c0, c1, float3(fb));
}

fragment float4 photonFragment(VSOut in [[stage_in]],
                               texture2d<float, access::sample> src [[texture(0)]],
                               texture2d<float, access::sample> lut [[texture(1)]],
                               constant Uniforms& u [[buffer(0)]]) {
    constexpr sampler linearSampler(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 uv = in.uv;
    if (u.mirror > 0.5) {
        uv.x = 1.0 - uv.x;
    }

    float3 srgb = src.sample(linearSampler, uv).rgb;
    float3 lin = toLinear(srgb);

    // 曝光（EV，线性光）
    lin = lin * exp2(u.exposure);

    // 高光 / 阴影分区
    float lum = dot(lin, float3(0.2126, 0.7152, 0.0722));
    float hiMask = smoothstep(0.28, 1.0, lum);
    float shMask = 1.0 - smoothstep(0.0, 0.35, lum);
    lin = lin + float3(u.highlights * hiMask * 0.55 + u.shadows * shMask * 0.45);
    lin = max(lin, float3(0.0));

    // 对比度（围绕 0.18 中灰）
    lin = (lin - float3(0.18)) * (1.0 + u.contrast) + float3(0.18);
    float3 rgb = toSRGB(lin);

    // 色温 / 色调
    rgb.r = rgb.r + u.temperature * 0.13;
    rgb.b = rgb.b - u.temperature * 0.13;
    rgb.r = rgb.r + u.tint * 0.04;
    rgb.g = rgb.g - u.tint * 0.06;
    rgb.b = rgb.b + u.tint * 0.04;

    // 饱和度
    float y = dot(rgb, float3(0.2126, 0.7152, 0.0722));
    rgb = mix(float3(y), rgb, float3(1.0 + u.saturation));

    // 3D LUT（GPU 三线性插值）
    if (u.lutEnabled > 0.5) {
        float3 lutColor = sampleLutAtlas(lut, linearSampler, rgb, u.lutSize);
        rgb = mix(rgb, lutColor, float3(u.lutStrength));
    }

    // 褪色（抬黑 + 压缩对比）
    rgb = mix(rgb, float3(0.045) + rgb * 0.86, float3(u.fade));

    // 留银冲洗（Bleach Bypass）
    if (u.bleachBypass > 0.001) {
        float3 bb = clamp(rgb * 1.35 - float3(0.14), float3(0.0), float3(1.0));
        float bbl = dot(bb, float3(0.2126, 0.7152, 0.0722));
        bb = mix(bb, float3(bbl), float3(0.55));
        rgb = mix(rgb, bb, float3(u.bleachBypass));
    }

    // HDF 高光扩散 + 锐化（邻域采样）
    if (u.bloom > 0.001 || u.sharpen > 0.001) {
        float2 px = float2(1.0 / max(u.width, 1.0), 1.0 / max(u.height, 1.0)) * 2.0;
        float3 n1 = src.sample(linearSampler, uv + float2(px.x, 0.0)).rgb;
        float3 n2 = src.sample(linearSampler, uv - float2(px.x, 0.0)).rgb;
        float3 n3 = src.sample(linearSampler, uv + float2(0.0, px.y)).rgb;
        float3 n4 = src.sample(linearSampler, uv - float2(0.0, px.y)).rgb;
        float3 avg = (n1 + n2 + n3 + n4) * 0.25;
        if (u.bloom > 0.001) {
            float3 hi = max(avg - float3(0.60), float3(0.0));
            rgb = rgb + hi * u.bloom * 1.4;
        }
        if (u.sharpen > 0.001) {
            rgb = rgb + (rgb - avg) * u.sharpen * 1.2;
        }
    }

    // 暗角
    float2 d = (uv - float2(0.5)) * 2.0;
    float r = length(d) * 0.70710678;
    rgb = rgb * (1.0 - u.vignette * smoothstep(0.32, 1.0, r) * 0.85);

    // 胶片颗粒
    if (u.grain > 0.001) {
        float2 seed = uv * float2(u.width, u.height) + float2(u.time * 37.0, u.time * 17.0);
        float noiseVal = fract(sin(dot(seed, float2(12.9898, 78.233))) * 43758.5453);
        rgb = rgb + float3((noiseVal - 0.5) * u.grain * 0.18);
    }

    return float4(clamp(rgb, float3(0.0), float3(1.0)), 1.0);
}
"""
