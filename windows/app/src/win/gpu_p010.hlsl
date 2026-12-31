// HDR input is linear scRGB in an FP16 desktop-duplication texture.
// P010 carries the same full-range PQ/P3 values as pixel::hdr::scrgb_to_p010.
Texture2D<float4> desktop : register(t0);
Texture2D<uint2> savedChroma : register(t1);
RWTexture2D<uint> luma : register(u0);
RWTexture2D<uint2> chroma : register(u1);

float3 color(uint2 p) {
    float3 rgb = desktop.Load(int3(p, 0)).rgb;
    return float3(isfinite(rgb.x) ? rgb.x : 0, isfinite(rgb.y) ? rgb.y : 0, isfinite(rgb.z) ? rgb.z : 0);
}

float3 scaled(uint2 p, uint2 source, uint2 target) {
    float3 sampleRGB = 0;
    [branch] if (all(source == target)) {
        sampleRGB = color(p);
    } else {
        float2 pos = clamp((float2(p) + 0.5) * float2(source) / float2(target) - 0.5, 0.0, float2(source - 1));
        uint2 lo = uint2(pos);
        uint2 hi = min(lo + 1, source - 1);
        float2 f = frac(pos);
        sampleRGB = lerp(lerp(color(lo), color(uint2(hi.x, lo.y)), f.x),
                         lerp(color(uint2(lo.x, hi.y)), color(hi), f.x), f.y);
    }
    return sampleRGB;
}

float3 pq(float3 rgb) {
    float3 p3 = float3(0.822462 * rgb.r + 0.177538 * rgb.g,
                       0.033194 * rgb.r + 0.966806 * rgb.g,
                       0.017083 * rgb.r + 0.072397 * rgb.g + 0.910520 * rgb.b);
    float3 v = pow(saturate(p3 / 125.0), 2610.0 / 16384.0);
    return pow((3424.0 / 4096.0 + (2413.0 / 128.0) * v) / (1 + (2392.0 / 128.0) * v), 2523.0 / 32.0);
}

[numthreads(8, 8, 1)]
void Split(uint3 tid : SV_DispatchThreadID) {
    uint2 source = 0, target = 0;
    desktop.GetDimensions(source.x, source.y);
    luma.GetDimensions(target.x, target.y);
    if (any(tid.xy >= target / 2)) return;
    float2 sum = 0.0;
    [unroll] for (uint i = 0; i < 4; ++i) {
        uint2 p = tid.xy * 2 + uint2(i & 1, i >> 1);
        float3 rgb = pq(scaled(p, source, target));
        float y = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        luma[p] = uint(0.5 + 1023.0 * saturate(y)) << 6;
        sum += (rgb.br - y) / float2(1.8556, 1.5748);
    }
    chroma[tid.xy] = uint2(clamp(512.5 + sum * (1023.0 / 4.0), 0, 1023)) << 6;
}

// D3D11 treats planes of the same resource as overlapping. Bind the P010
// chroma view only after the luma view has been unbound.
[numthreads(8, 8, 1)]
void CopyChroma(uint3 tid : SV_DispatchThreadID) {
    uint2 size = 0;
    savedChroma.GetDimensions(size.x, size.y);
    if (all(tid.xy < size)) chroma[tid.xy] = savedChroma.Load(int3(tid.xy, 0));
}
