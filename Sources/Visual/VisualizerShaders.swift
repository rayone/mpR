import Foundation

/// Metal shaders powering all 7 visualizer modes (`WaterfallRenderer`).
enum VisualizerShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct U {
        float4x4 mvp;
        float4 ramp[8];
        float4 canvas;
        float4 grid;    // x: bins, y: rows, z: newest, w: heightScale
        float4 params;  // x: flatSplit, y: peakOn, z: seeThrough, w: time
        float4 audio;   // x: bassPulse, y: energy, z: centroid, w: stereoWidth
        float4 eyePos;  // xyz: camera eye, w: passFlag (0=main, 1=cap/reflection, 2=tower-reflection)
    };

    float3 rampAt(constant U& u, float t) {
        t = clamp(t, 0.0, 1.0) * 7.0;
        int i = min(int(t), 6);
        return mix(u.ramp[i].rgb, u.ramp[i + 1].rgb, t - float(i));
    }

    // MARK: 1. Upgraded 3D Waterfall & Mirrored Horizon

    struct WFOut {
        float4 pos [[position]];
        float3 worldPos;
        float3 normal;
        float level;
        float depth;
        float rowc;
        float colNorm;
    };

    vertex WFOut wf_vertex(uint vid [[vertex_id]], constant U& u [[buffer(0)]], const device float* hist [[buffer(1)]]) {
        uint bins = uint(u.grid.x), rows = uint(u.grid.y);
        uint bi = vid % bins, ri = vid / bins;
        uint phys = (uint(u.grid.z) + rows - ri) % rows;
        uint physF = (uint(u.grid.z) + rows - (ri > 0 ? ri - 1 : 0)) % rows;
        uint physB = (uint(u.grid.z) + rows - min(ri + 1, rows - 1)) % rows;
        uint bL = bi > 0 ? bi - 1 : 0;
        uint bR = min(bi + 1, bins - 1);

        float level = hist[phys * bins + bi];
        float hL = hist[phys * bins + bL], hR = hist[phys * bins + bR];
        float hF = hist[physF * bins + bi], hB = hist[physB * bins + bi];

        float xNorm = float(bi) / float(bins - 1);
        float zNorm = -float(ri) / float(rows - 1);
        float dx = 3.2 / float(max(bins - 1, 1u));
        float dz = 3.2 / float(max(rows - 1, 1u));
        float3 nrm = normalize(float3((hL - hR) * u.grid.w / (2.0 * dx), 1.0, (hF - hB) * u.grid.w / (2.0 * dz)));

        float mirror = u.eyePos.w > 0.5 ? 1.0 : 0.0;
        float yWorld = mirror > 0.5 ? (-level * u.grid.w - 0.035) : (level * u.grid.w);
        if (mirror > 0.5) nrm.y = -nrm.y;

        float3 wp = float3((xNorm * 2.0 - 1.0) * 1.6, yWorld, zNorm * 3.2);
        WFOut o;
        o.pos = u.mvp * float4(wp, 1.0);
        o.worldPos = wp;
        o.normal = nrm;
        o.level = level;
        o.depth = float(ri) / float(rows - 1);
        o.rowc = float(ri);
        o.colNorm = xNorm;
        return o;
    }

    fragment float4 wf_fragment(WFOut in [[stage_in]], constant U& u [[buffer(0)]]) {
        float L = clamp(in.level, 0.0, 1.0);
        float3 hot = rampAt(u, L);
        float peak = smoothstep(0.70, 0.90, L);
        hot = mix(hot, u.ramp[7].rgb, peak);

        float3 N = normalize(in.normal);
        float3 V = normalize(u.eyePos.xyz - in.worldPos);
        float3 lightDir = normalize(float3(0.32, 0.84, 0.44));
        float ndl = max(dot(N, lightDir), 0.0);
        float3 H = normalize(lightDir + V);
        float spec = pow(max(dot(N, H), 0.0), 28.0) * (0.20 + 0.30 * L);
        float fresnel = pow(1.0 - max(dot(N, V), 0.0), 3.0) * (0.22 + 0.32 * u.audio.x);

        float night = 1.0 - smoothstep(0.25, 0.55, dot(u.canvas.rgb, float3(0.299, 0.587, 0.114)));
        float3 litHot = hot * (0.76 + 0.32 * ndl + 0.38 * night * u.audio.x * smoothstep(0.5, 1.0, L));
        litHot += hot * (spec + fresnel * 0.55);
        litHot = min(litHot, float3(1.0));
        // Keep hot peaks rich in the top ramp stop hue (preserving Day/Night peak saturation).
        litHot = mix(litHot, max(litHot, u.ramp[7].rgb), peak * 0.65);

        // Subtle studio frequency grid etched into low floor regions.
        float gridX = 1.0 - smoothstep(0.0, 0.012, min(min(abs(in.colNorm - 0.11), abs(in.colNorm - 0.34)),
                                                       min(abs(in.colNorm - 0.56), min(abs(in.colNorm - 0.78), abs(in.colNorm - 0.95)))));
        float floorMask = (1.0 - smoothstep(0.0, 0.12, L)) * gridX * 0.22;

        float3 crest = min(litHot * (1.0 + 0.42 * night * smoothstep(0.42, 1.0, L)), float3(1.0));
        float along = smoothstep(0.0, mix(0.22, 0.42, peak), fract(in.rowc));
        float fade = 1.0 - pow(in.depth, 0.8) * 0.88;

        if (u.eyePos.w > 0.5) {
            float scan = 0.72 + 0.28 * sin(in.worldPos.z * 70.0);
            float reflAlpha = (0.14 + 0.32 * L) * (1.0 - pow(in.depth, 0.65)) * scan;
            float3 reflCol = mix(litHot, u.ramp[2].rgb, 0.25) * reflAlpha;
            return u.params.z > 0.5 ? float4(reflCol, reflAlpha) : float4(mix(u.canvas.rgb, litHot, reflAlpha), 1.0);
        }

        if (u.params.z > 0.5) {
            float k = 0.24 + 0.54 * L + floorMask;
            float3 rgb = mix(crest, litHot * clamp(k, 0.0, 1.0), along);
            float a = clamp(mix(1.0, clamp(k, 0.0, 1.0), along) * fade, 0.0, 1.0);
            return float4(rgb * fade, a);
        }
        float3 body = mix(u.canvas.rgb, litHot, clamp(0.26 + 0.54 * L + floorMask, 0.0, 1.0));
        float3 c = mix(crest, body, along);
        return float4(mix(u.canvas.rgb, c, fade), 1.0);
    }

    // MARK: 2. 3D Peak-Hold Neon Ribbon

    struct RibbonOut { float4 pos [[position]]; float v; float level; };

    vertex RibbonOut peak_vertex(uint vid [[vertex_id]], constant U& u [[buffer(0)]], const device float* peakBuf [[buffer(1)]]) {
        uint bins = uint(u.grid.x);
        uint bi = min(vid / 2, bins - 1);
        float top = float(vid & 1);
        float L = clamp(peakBuf[bi], 0.0, 1.0);
        float x = (float(bi) / float(bins - 1) * 2.0 - 1.0) * 1.6;
        float y = L * u.grid.w + mix(0.012, 0.040, top);
        RibbonOut o;
        o.pos = u.mvp * float4(x, y, 0.02, 1.0);
        o.v = top; o.level = L;
        return o;
    }

    fragment float4 peak_fragment(RibbonOut in [[stage_in]], constant U& u [[buffer(0)]]) {
        float active = smoothstep(0.04, 0.14, in.level);
        float core = exp(-pow((in.v - 0.5) * 2.6, 2.0));
        float3 col = mix(rampAt(u, in.level), u.ramp[7].rgb, 0.65) * (0.95 + 0.45 * u.audio.x);
        float a = core * active * (0.65 + 0.35 * in.level);
        return float4(col * a, a);
    }

    // MARK: 3. Orbital Tunnel

    struct OrbOut { float4 pos [[position]]; float level; float depth; float rowc; float angle; };

    vertex OrbOut orbital_vertex(uint vid [[vertex_id]], constant U& u [[buffer(0)]], const device float* hist [[buffer(1)]]) {
        uint bins = uint(u.grid.x), rows = uint(u.grid.y);
        uint bi = vid % bins, ri = vid / bins;
        uint phys = (uint(u.grid.z) + rows - ri) % rows;
        float depth = float(ri) / float(rows - 1);
        float t = float(bi) / float(bins - 1);
        float sym = 1.0 - abs(t * 2.0 - 1.0);
        uint mirrorBin = min(uint(sym * float(bins - 1)), bins - 1);
        float level = hist[phys * bins + mirrorBin];

        float twist = depth * 0.65 + sin(u.params.w * 0.42) * 0.18;
        float ang = t * 6.2831853 - 1.5707963 + twist;
        float rad = (0.44 + 0.72 * (1.0 - level * 0.72)) * (1.0 + 0.08 * u.audio.x * (1.0 - depth));
        float z = 0.85 - depth * 5.4;
        float3 wp = float3(cos(ang) * rad, sin(ang) * rad * 0.80 + 0.12, z);

        OrbOut o;
        o.pos = u.mvp * float4(wp, 1.0);
        o.level = level; o.depth = depth; o.rowc = float(ri); o.angle = t;
        return o;
    }

    fragment float4 orbital_fragment(OrbOut in [[stage_in]], constant U& u [[buffer(0)]]) {
        float L = clamp(in.level, 0.0, 1.0);
        float3 hot = rampAt(u, L);
        float peak = smoothstep(0.68, 0.90, L);
        hot = mix(hot, u.ramp[7].rgb, peak);
        float ring = 1.0 - smoothstep(0.0, mix(0.24, 0.44, peak), fract(in.rowc));
        float pulse = ring * (0.45 + 0.55 * smoothstep(0.25, 1.0, L) + 0.25 * u.audio.x);
        float fade = (1.0 - pow(in.depth, 0.85) * 0.92) * (1.0 - exp(-in.depth * 24.0) * 0.25);
        float3 col = hot * (0.38 + 0.85 * pulse);
        float a = clamp((0.20 + 0.62 * L + 0.30 * pulse) * fade, 0.0, 1.0);
        if (u.params.z > 0.5) return float4(col * fade, a);
        return float4(mix(u.canvas.rgb, col, a), 1.0);
    }

    // MARK: 4. 3D EQ Towers

    struct CubeIn { float3 pos [[attribute(0)]]; float3 nrm [[attribute(1)]]; };
    struct TowerOut { float4 pos [[position]]; float3 nrm; float3 local; float level; float pass; float dist; };

    vertex TowerOut tower_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                 const device float* cube [[buffer(0)]], constant U& u [[buffer(1)]],
                                 const device float* hist [[buffer(2)]], const device float* peakBuf [[buffer(3)]]) {
        uint bins = uint(u.grid.x), rows = uint(u.grid.y);
        uint towers = 48;
        float tNorm = float(iid) / float(towers - 1);
        uint bi = min(uint(round(tNorm * float(bins - 1))), bins - 1);
        uint newest = uint(u.grid.z);
        float L = 0.65 * hist[newest * bins + bi] + 0.35 * hist[((newest + rows - 1) % rows) * bins + bi];
        float P = peakBuf[bi];

        float3 vPos = float3(cube[vid * 6], cube[vid * 6 + 1], cube[vid * 6 + 2]);
        float3 vNrm = float3(cube[vid * 6 + 3], cube[vid * 6 + 4], cube[vid * 6 + 5]);

        float passFlag = u.eyePos.w;
        float barH = max(0.025, L * u.grid.w * 1.12);
        float3 scale = float3(0.026, barH, 0.052);
        float x = (tNorm * 2.0 - 1.0) * 1.52;
        float z = -0.35;
        float yBase = 0.0;
        if (passFlag > 1.5) {
            vPos.y = -vPos.y; vNrm.y = -vNrm.y; yBase = -0.02;
        } else if (passFlag > 0.5) {
            scale = float3(0.028, 0.022, 0.056);
            yBase = max(barH, P * u.grid.w * 1.12) + 0.024;
        }
        float3 wp = float3(x + vPos.x * scale.x, yBase + (vPos.y + 0.5) * scale.y, z + vPos.z * scale.z);
        if (passFlag > 1.5) wp.y = yBase + vPos.y * scale.y;

        TowerOut o;
        o.pos = u.mvp * float4(wp, 1.0);
        o.nrm = vNrm;
        o.local = float3(vPos.x, (vPos.y + 0.5), vPos.z);
        o.level = passFlag > 0.5 && passFlag < 1.5 ? P : L;
        o.pass = passFlag;
        o.dist = abs(wp.y);
        return o;
    }

    fragment float4 tower_fragment(TowerOut in [[stage_in]], constant U& u [[buffer(0)]]) {
        float L = clamp(in.level, 0.0, 1.0);
        if (in.pass > 1.5) {
            float fade = exp(-in.dist * 3.8) * 0.34;
            float3 c = rampAt(u, L * max(1.0 - in.dist, 0.0));
            return u.params.z > 0.5 ? float4(c * fade, fade) : float4(mix(u.canvas.rgb, c, fade), 1.0);
        }
        if (in.pass > 0.5) {
            float active = smoothstep(0.04, 0.14, L);
            float3 c = mix(rampAt(u, L), u.ramp[7].rgb, 0.72) * (1.0 + 0.35 * u.audio.x);
            return float4(c * active, active);
        }
        float3 N = normalize(in.nrm);
        float light = 0.55 + 0.45 * max(dot(N, normalize(float3(0.35, 0.85, 0.55))), 0.0);
        float grad = clamp(in.local.y * L, 0.0, 1.0);
        float edge = smoothstep(0.36, 0.50, max(abs(in.local.x), abs(in.local.z)));
        float3 col = rampAt(u, grad) * light + rampAt(u, L) * edge * (0.35 + 0.25 * u.audio.x);
        float a = clamp(0.75 + 0.25 * edge, 0.0, 1.0);
        return u.params.z > 0.5 ? float4(col * a, a) : float4(col, 1.0);
    }

    // MARK: 5. 3D Stereo Phase Scope (Goniometer Floor + Smoothed Crown + Resonance Orb + Gimbal Rings)

    struct QuadOut { float4 pos [[position]]; float2 uv; };

    vertex QuadOut flat_vertex(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        QuadOut o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); o.uv = float2(p.x, 1.0 - p.y); return o;
    }

    float sampleBins(const device float* hist, uint phys, float x, uint bins) {
        float fx = clamp(x, 0.0, 1.0) * float(bins - 1);
        uint i = uint(fx); uint j = min(i + 1, bins - 1);
        return mix(hist[phys * bins + i], hist[phys * bins + j], fx - float(i));
    }

    float sampleBinsSmooth(const device float* hist, uint phys, float x, uint bins) {
        return 0.25 * sampleBins(hist, phys, x - 0.014, bins)
             + 0.50 * sampleBins(hist, phys, x, bins)
             + 0.25 * sampleBins(hist, phys, x + 0.014, bins);
    }

    struct PhaseBgOut {
        float4 pos [[position]];
        float2 floorXZ;
        float ringV;
        float ringSpec;
        float isRing;
    };

    vertex PhaseBgOut phase_bg_vertex(uint vid [[vertex_id]], constant U& u [[buffer(0)]], const device float* hist [[buffer(1)]]) {
        PhaseBgOut o;
        if (vid < 6) {
            const float2 q[6] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0),
                                  float2(1.0, -1.0), float2(1.0, 1.0), float2(-1.0, 1.0) };
            float2 c = q[vid] * 1.42;
            o.pos = u.mvp * float4(c.x, -0.38, c.y, 1.0);
            o.floorXZ = c;
            o.ringV = 0.0; o.ringSpec = 0.0; o.isRing = 0.0;
            return o;
        }
        uint rv = vid - 6;
        uint seg = rv / 6;
        uint corner = rv % 6;
        const float endMap[6]  = { 0.0, 1.0, 0.0, 1.0, 1.0, 0.0 };
        const float sideMap[6] = { 0.0, 0.0, 1.0, 0.0, 1.0, 1.0 };
        float endT = endMap[corner], vH = sideMap[corner];
        uint bins = uint(u.grid.x), newest = uint(u.grid.z);
        float a0 = float(seg) / 128.0 * 6.2831853;
        float a1 = float(seg + 1) / 128.0 * 6.2831853;
        float ang = mix(a0, a1, endT);
        float sym0 = 1.0 - abs(fract((a0 + 1.5707963) / 6.2831853) * 2.0 - 1.0);
        float sym1 = 1.0 - abs(fract((a1 + 1.5707963) / 6.2831853) * 2.0 - 1.0);
        float sp = mix(sampleBinsSmooth(hist, newest, sym0, bins), sampleBinsSmooth(hist, newest, sym1, bins), endT);
        float rad = 0.92 + sp * (0.22 + 0.07 * u.audio.x) * vH;
        float hgt = -0.38 + (0.04 + sp * (0.38 + 0.12 * u.audio.x)) * vH;
        float3 wp = float3(cos(ang) * rad, hgt, sin(ang) * rad);
        o.pos = u.mvp * float4(wp, 1.0);
        o.floorXZ = wp.xz;
        o.ringV = vH;
        o.ringSpec = sp;
        o.isRing = 1.0;
        return o;
    }

    fragment float4 phase_bg_fragment(PhaseBgOut in [[stage_in]], constant U& u [[buffer(0)]], const device float* hist [[buffer(1)]]) {
        if (in.isRing > 0.5) {
            float3 col = rampAt(u, clamp(0.18 + in.ringSpec * 0.82, 0.0, 1.0));
            float ridge = exp(-pow(1.0 - in.ringV, 2.0) * 18.0);
            float body = smoothstep(0.0, 0.22, in.ringV) * (0.22 + 0.65 * in.ringSpec);
            float a = clamp(body * 0.42 + ridge * (0.32 + 0.48 * in.ringSpec), 0.0, 1.0);
            float3 glowCol = mix(col, float3(1.0), 0.18 * ridge * in.ringSpec);
            return float4(glowCol * a, a);
        }
        uint bins = uint(u.grid.x), newest = uint(u.grid.z);
        float2 p = in.floorXZ;
        float r = length(p);
        float ang = atan2(p.y, p.x);
        float sym = 1.0 - abs(fract((ang + 1.5707963) / 6.2831853) * 2.0 - 1.0);
        float haloSpec = sampleBinsSmooth(hist, newest, sym, bins);

        float rings = (1.0 - smoothstep(0.0, 0.012, abs(r - 0.30)))
                    + (1.0 - smoothstep(0.0, 0.012, abs(r - 0.61)))
                    + (1.0 - smoothstep(0.0, 0.014, abs(r - 0.92)));
        float cross = (1.0 - smoothstep(0.0, 0.010, abs(p.x))) + (1.0 - smoothstep(0.0, 0.010, abs(p.y)));
        float diag = (1.0 - smoothstep(0.0, 0.011, abs(p.x - p.y))) + (1.0 - smoothstep(0.0, 0.011, abs(p.x + p.y)));
        float fade = smoothstep(1.38, 0.96, r);
        float reticle = min(rings + cross * 0.45 + diag * 0.30, 1.0) * fade;

        float haloDist = abs(r - (0.90 + haloSpec * 0.20));
        float haloGlow = exp(-haloDist * haloDist * 420.0) * (0.28 + 0.72 * haloSpec) * fade;
        float aura = exp(-r * r * (2.6 - 0.9 * u.audio.x)) * (0.12 + 0.20 * u.audio.y);

        float3 gridCol = mix(u.ramp[1].rgb, u.ramp[3].rgb, 0.45);
        float3 haloCol = rampAt(u, clamp(haloSpec * 1.1, 0.0, 1.0));
        float a = clamp(reticle * 0.26 + aura + haloGlow * 0.78, 0.0, 1.0);
        float3 rgb = gridCol * (reticle * 0.26 + aura) + haloCol * haloGlow;
        return float4(min(rgb, float3(1.0)), a);
    }

    struct PhaseOrbOut { float4 pos [[position]]; float3 worldPos; float3 worldNrm; float push; float spec; };

    vertex PhaseOrbOut phase_orb_vertex(uint vid [[vertex_id]], constant U& u [[buffer(0)]], const device float* hist [[buffer(1)]]) {
        uint col = vid % 193;
        uint row = vid / 193;
        float lon = float(col) / 192.0 * 6.2831853;
        float lat = float(row) / 128.0 * 3.1415926;
        float3 dir = float3(sin(lat) * cos(lon), cos(lat), sin(lat) * sin(lon));

        float3 upRef = abs(dir.y) < 0.95 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
        float3 T = normalize(cross(upRef, dir));
        float3 B = cross(dir, T);
        float eps = 0.006;
        float3 dirT = normalize(dir + T * eps);
        float3 dirB = normalize(dir + B * eps);

        uint bins = uint(u.grid.x), newest = uint(u.grid.z);
        float t = u.params.w;
        float pushC = 0.0, pushT = 0.0, pushB = 0.0, specAccum = 0.0;
        for (uint k = 0; k < 32; k++) {
            float fk = (float(k) + 0.5) / 32.0;
            float ey = 1.0 - 2.0 * fk;
            float er = sqrt(max(1.0 - ey * ey, 0.0));
            float eth = float(k) * 2.39996323 + t * (0.24 + 0.06 * sin(float(k) * 1.7));
            float3 eDir = float3(cos(eth) * er, ey, sin(eth) * er);

            float freqU = clamp(abs(ey) * 0.78 + 0.08 * fract(float(k) * 0.618034), 0.0, 1.0);
            float sp = sampleBinsSmooth(hist, newest, freqU, bins);
            float active = max(sp - 0.14, 0.0) / 0.86;
            float amp = pow(active, 1.35) * (0.36 + 0.14 * u.audio.x);

            float angC = sqrt(max(2.0 * (1.0 - dot(dir, eDir)), 0.0) + 0.0003);
            float angT = sqrt(max(2.0 * (1.0 - dot(dirT, eDir)), 0.0) + 0.0003);
            float angB = sqrt(max(2.0 * (1.0 - dot(dirB, eDir)), 0.0) + 0.0003);
            pushC += amp * exp(-angC * 10.5);
            pushT += amp * exp(-angT * 10.5);
            pushB += amp * exp(-angB * 10.5);
            specAccum += sp * exp(-angC * 8.0);
        }

        float dispC = min(pushC, 0.44);
        float dispT = min(pushT, 0.44);
        float dispB = min(pushB, 0.44);

        float baseR = 0.37 + 0.03 * u.audio.x;
        float3 center = float3(0.0, 0.22, 0.0);
        float3 pC = center + dir * (baseR + dispC);
        float3 pT = center + dirT * (baseR + dispT);
        float3 pB = center + dirB * (baseR + dispB);
        float3 N = normalize(cross(pT - pC, pB - pC));
        if (dot(N, dir) < 0.0) N = -N;

        PhaseOrbOut o;
        o.pos = u.mvp * float4(pC, 1.0);
        o.worldPos = pC;
        o.worldNrm = N;
        o.push = clamp(dispC / 0.28, 0.0, 1.0);
        o.spec = clamp(specAccum, 0.0, 1.0);
        return o;
    }

    fragment float4 phase_orb_fragment(PhaseOrbOut in [[stage_in]], constant U& u [[buffer(0)]]) {
        bool isFrontPass = u.eyePos.w > 0.5;
        float3 N = normalize(in.worldNrm);
        float3 V = normalize(u.eyePos.xyz - in.worldPos);
        float rawDot = dot(N, V);
        float ndotv = rawDot;
        if (isFrontPass) {
            if (rawDot < 0.0) discard_fragment();
        } else {
            if (rawDot >= 0.0) discard_fragment();
            N = -N;
            ndotv = -rawDot;
        }
        float fresnel = pow(1.0 - clamp(ndotv, 0.0, 1.0), 2.45);
        float stretch = clamp(in.push, 0.0, 1.0);

        float3 L1 = normalize(float3(0.50, 0.82, 0.68));
        float3 L2 = normalize(float3(-0.65, -0.30, 0.55));
        float spec1 = pow(max(dot(N, normalize(L1 + V)), 0.0), 96.0);
        float spec2 = pow(max(dot(N, normalize(L2 + V)), 0.0), 42.0);

        float ripple = 0.5 + 0.5 * sin(stretch * 16.0 - u.params.w * 4.5);
        float tipHot = pow(stretch, 1.6);
        float3 pushCol = rampAt(u, clamp(0.28 + 0.68 * stretch + 0.14 * u.audio.z, 0.0, 1.0));
        float3 rimCol = rampAt(u, clamp(0.58 + 0.36 * fresnel + 0.15 * u.audio.x, 0.0, 1.0));
        float3 col = pushCol * (0.32 + 0.72 * stretch + 0.18 * ripple * stretch)
                   + rimCol * (fresnel * 0.92)
                   + mix(pushCol, float3(1.0), 0.72) * (spec1 * 0.95 + spec2 * 0.35 + tipHot * 0.45);
        float a = clamp(0.04 + 0.56 * fresnel + stretch * (0.46 + 0.24 * fresnel) + spec1 * 0.80 + spec2 * 0.25, 0.0, 0.88);
        if (!isFrontPass) {
            col *= 0.72;
            a *= 0.38;
        }
        return float4(min(col, float3(1.0)) * a, a);
    }

    struct PhaseGimbalOut { float4 pos [[position]]; float cross; float ang; float ringIdx; float spec; };

    float3 rotXZ(float3 v, float ax, float az) {
        float sx = sin(ax), cx = cos(ax);
        float3 vx = float3(v.x, v.y * cx - v.z * sx, v.y * sx + v.z * cx);
        float sz = sin(az), cz = cos(az);
        return float3(vx.x * cz - vx.y * sz, vx.x * sz + vx.y * cz, vx.z);
    }

    vertex PhaseGimbalOut phase_gimbal_vertex(uint vid [[vertex_id]], uint inst [[instance_id]], constant U& u [[buffer(0)]], const device float* hist [[buffer(1)]]) {
        uint seg = vid / 6;
        uint corner = vid % 6;
        const float endMap[6]  = { 0.0, 1.0, 0.0, 1.0, 1.0, 0.0 };
        const float sideMap[6] = { -1.0, -1.0, 1.0, -1.0, 1.0, 1.0 };
        float endT = endMap[corner], side = sideMap[corner];

        const float radii[3] = { 0.66, 0.76, 0.86 };
        float fi = float(inst);
        float t = u.params.w;
        float ax = 0.58 * sin(t * (0.42 + fi * 0.17) + fi * 2.094) + u.audio.w * (0.35 + fi * 0.12);
        float az = 0.52 * cos(t * (0.36 + fi * 0.19) + fi * 1.047) - u.audio.x * 0.24 * (fi - 1.0);

        uint bins = uint(u.grid.x), newest = uint(u.grid.z);
        float a0 = float(seg) / 128.0 * 6.2831853;
        float a1 = float(seg + 1) / 128.0 * 6.2831853;
        float ang = mix(a0, a1, endT);
        float sym = 1.0 - abs(fract((ang + 1.5707963) / 6.2831853) * 2.0 - 1.0);
        float sp = sampleBinsSmooth(hist, newest, sym, bins);

        float r = radii[inst] + 0.032 * sp;
        float3 rLocal = float3(cos(ang), 0.0, sin(ang));
        float3 pLocal = rLocal * r;
        float3 widthDir = normalize(rLocal * 0.72 + float3(0.0, 0.68, 0.0));
        float halfW = 0.014 + 0.005 * u.audio.x;
        float3 wp = float3(0.0, 0.22, 0.0) + rotXZ(pLocal + widthDir * (side * halfW), ax, az);

        PhaseGimbalOut o;
        o.pos = u.mvp * float4(wp, 1.0);
        o.cross = side;
        o.ang = ang;
        o.ringIdx = fi / 2.0;
        o.spec = sp;
        return o;
    }

    fragment float4 phase_gimbal_fragment(PhaseGimbalOut in [[stage_in]], constant U& u [[buffer(0)]]) {
        float radial = exp(-in.cross * in.cross * 4.5);
        float pulse = 0.70 + 0.30 * cos(in.ang * 3.0 - u.params.w * 2.4 + in.ringIdx * 3.14);
        float3 baseCol = rampAt(u, clamp(0.30 + in.ringIdx * 0.25 + in.spec * 0.40, 0.0, 1.0));
        float3 col = mix(baseCol, float3(1.0), 0.16 * radial * in.spec);
        float a = clamp(radial * pulse * (0.48 + 0.38 * in.spec), 0.0, 0.92);
        return float4(col * a, a);
    }

    // MARK: 6. 3D Harmonic Aurora (Instanced Music-Locked Frequency Band Curtains)

    struct AuroraOut { float4 pos [[position]]; float2 uv; float band; float spec; float avg; };

    vertex AuroraOut aurora_vertex(uint vid [[vertex_id]], uint inst [[instance_id]], constant U& u [[buffer(0)]], const device float* hist [[buffer(1)]]) {
        const float bandStarts[5] = { 0.00, 0.13, 0.33, 0.59, 0.81 };
        const float bandEnds[5]   = { 0.13, 0.33, 0.59, 0.81, 1.00 };
        uint b = (u.eyePos.w > 0.5) ? inst : (4u - inst);
        float bf = float(b) / 4.0;
        uint col = vid % 128;
        uint row = vid / 128;
        float uX = float(col) / 127.0;
        float vY = float(row) / 15.0;

        uint bins = uint(u.grid.x), rows = uint(u.grid.y), newest = uint(u.grid.z);
        uint rowIdx = (newest + rows - b * 3) % rows;
        float b0 = bandStarts[b], b1 = bandEnds[b];
        float bandAvg = (sampleBins(hist, rowIdx, mix(b0, b1, 0.25), bins)
                       + sampleBins(hist, rowIdx, mix(b0, b1, 0.50), bins)
                       + sampleBins(hist, rowIdx, mix(b0, b1, 0.75), bins)) / 3.0;
        float mirrorX = 1.0 - abs(uX * 2.0 - 1.0);
        float localSpec = sampleBins(hist, rowIdx, mix(b0, b1, mirrorX), bins);

        float xPos = (uX * 2.0 - 1.0) * 1.55;
        float arc = -0.34 * cos((uX - 0.5) * 3.1415926) + 0.16 * sin(uX * 4.5 + float(b) * 1.15);
        float wave = 0.10 * vY * sin(uX * 6.28318 + u.params.w * 0.45 + float(b));
        float zPos = mix(0.65, -1.55, bf) + arc + wave;
        float baseFloor = mix(-0.22, 0.14, bf) + 0.08 * localSpec;
        float height = 0.52 + localSpec * (0.78 + 0.24 * u.audio.x) + bandAvg * 0.26;
        float yPos = baseFloor + vY * height + 0.06 * sin(uX * 9.0 + float(b) * 1.7) * (1.0 - vY) * bandAvg;

        AuroraOut o;
        o.pos = u.mvp * float4(xPos, yPos, zPos, 1.0);
        o.uv = float2(uX, vY);
        o.band = bf;
        o.spec = localSpec;
        o.avg = bandAvg;
        return o;
    }

    fragment float4 aurora_fragment(AuroraOut in [[stage_in]], constant U& u [[buffer(0)]]) {
        float y = in.uv.y;
        float envelope = smoothstep(0.0, 0.16, y) * exp(-y * y * (1.75 - 0.60 * in.avg));
        float ridge = exp(-pow(y - 0.18, 2.0) * 32.0) * (0.45 + 0.55 * in.spec);
        float rays = 0.78 + 0.22 * sin(in.uv.x * 42.0 + in.band * 5.0 + u.params.w * 0.8);
        float edgeFade = smoothstep(0.0, 0.08, in.uv.x) * smoothstep(1.0, 0.92, in.uv.x);
        float active = smoothstep(0.02, 0.45, in.avg * 0.6 + in.spec * 0.4);
        float a = clamp((envelope * 0.48 + ridge * 0.42) * rays * edgeFade * active, 0.0, 1.0);
        float3 col = rampAt(u, clamp(0.18 + in.band * 0.62 + in.spec * 0.35, 0.0, 1.0));
        col = mix(col, float3(1.0), 0.18 * ridge * in.spec);
        return float4(col * a, a);
    }

    // MARK: 7. Spectrum + History (Smoothed Live Spectrum + Lava-Lamp Spectrogram)

    float sampleRowCont(const device float* hist, uint bins, uint rows, uint newest, float x, float rowPos) {
        float rc = clamp(rowPos, 0.0, float(rows - 1));
        uint r0 = uint(rc);
        uint r1 = min(r0 + 1, rows - 1);
        uint phys0 = (newest + rows - r0) % rows;
        uint phys1 = (newest + rows - r1) % rows;
        return mix(sampleBins(hist, phys0, x, bins), sampleBins(hist, phys1, x, bins), rc - float(r0));
    }

    float lavaHeight(constant U& u, const device float* hist, float x, float v) {
        uint bins = uint(u.grid.x), rows = uint(u.grid.y), newest = uint(u.grid.z);
        float rc = clamp(v, 0.0, 1.0) * float(rows - 1);
        const float w[5] = { 0.061, 0.245, 0.388, 0.245, 0.061 };
        float sum = 0.0;
        for (int dr = -2; dr <= 2; dr++) {
            float rr = rc + float(dr) * 1.35;
            float rowSum = 0.0;
            for (int dx = -2; dx <= 2; dx++) {
                rowSum += sampleRowCont(hist, bins, rows, newest, x + float(dx) * 0.016, rr) * w[dx + 2];
            }
            sum += rowSum * w[dr + 2];
        }
        return sum;
    }

    fragment float4 flat_fragment(QuadOut in [[stage_in]], constant U& u [[buffer(0)]], const device float* hist [[buffer(1)]], const device float* peakBuf [[buffer(2)]]) {
        uint bins = uint(u.grid.x);
        float split = u.params.x;
        float3 bg = u.canvas.rgb;
        bool see = u.params.z > 0.5;
        if (in.uv.y < split) {
            float h = 1.0 - in.uv.y / split;
            uint newest = uint(u.grid.z);
            float L = 0.25 * sampleBins(hist, newest, in.uv.x - 0.006, bins)
                    + 0.50 * sampleBins(hist, newest, in.uv.x, bins)
                    + 0.25 * sampleBins(hist, newest, in.uv.x + 0.006, bins);
            float grid = step(0.995, fract(in.uv.x * 8.0)) * 0.06 + step(0.985, fract(h * 4.0)) * 0.05;
            float pk = 0.0;
            if (u.params.y > 0.5) {
                float fx = clamp(in.uv.x, 0.0, 1.0) * float(bins - 1);
                float peakLevel = mix(peakBuf[uint(fx)], peakBuf[min(uint(fx) + 1, bins - 1)], fract(fx));
                pk = (1.0 - smoothstep(0.0, 0.008, abs(h - peakLevel))) * 0.95;
            }
            float edge = 1.0 - smoothstep(0.0, 0.012, abs(h - L));
            if (see) {
                float4 px = float4(float3(grid), grid);
                if (h <= L) { float a = 0.34 + 0.55 * (h / max(L, 0.001)); px = float4(rampAt(u, h) * a, a); }
                px = mix(px, float4(rampAt(u, L), 1.0), edge);
                return mix(px, float4(u.ramp[7].rgb, 1.0), pk);
            }
            float3 col = bg + grid;
            if (h <= L) col = mix(bg, rampAt(u, h), 0.34 + 0.55 * (h / max(L, 0.001)));
            col = mix(col, rampAt(u, L), edge);
            if (u.params.y > 0.5) col = mix(col, u.ramp[7].rgb, pk);
            return float4(col, 1.0);
        }
        if (abs(in.uv.y - split) < 0.0015) return float4(u.ramp[2].rgb, 1.0);

        float v = (in.uv.y - split) / (1.0 - split);
        float hC = lavaHeight(u, hist, in.uv.x, v);
        float hL = lavaHeight(u, hist, in.uv.x - 0.009, v);
        float hR = lavaHeight(u, hist, in.uv.x + 0.009, v);
        float hU = lavaHeight(u, hist, in.uv.x, v - 0.014);
        float hD = lavaHeight(u, hist, in.uv.x, v + 0.014);

        float3 nrm = normalize(float3((hL - hR) * 8.0, (hU - hD) * 5.2, 0.42));
        float3 lightDir = normalize(float3(-0.42, -0.58, 0.70));
        float3 halfV = normalize(lightDir + float3(0.0, 0.0, 1.0));
        float ndotl = clamp(dot(nrm, lightDir), 0.0, 1.0);
        float rim = pow(1.0 - max(nrm.z, 0.0), 2.2);
        float blob = smoothstep(0.14, 0.62, hC);
        float aura = smoothstep(0.03, 0.32, hC) * 0.28;
        float spec = pow(max(dot(nrm, halfV), 0.0), 20.0) * smoothstep(0.18, 0.55, hC);

        float3 baseCol = rampAt(u, clamp(hC * 1.08, 0.0, 1.0));
        float3 molten = rampAt(u, clamp(hC + 0.24, 0.0, 1.0));
        float3 lavaCol = baseCol * (0.48 + 0.68 * ndotl);
        lavaCol = mix(lavaCol, molten, smoothstep(0.45, 0.88, hC) * 0.42);
        lavaCol += u.ramp[3].rgb * rim * 0.34 * blob;
        lavaCol += mix(molten, float3(1.0), 0.50) * spec * 0.62;
        lavaCol = min(lavaCol, float3(1.0));

        float a = clamp(aura + blob * 0.92 + spec * 0.42, 0.0, 1.0);
        return see ? float4(lavaCol * a, a) : float4(mix(bg, lavaCol, a), 1.0);
    }
    """
}
