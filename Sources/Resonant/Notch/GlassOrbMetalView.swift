import AppKit
import Metal
import Observation
import os
import QuartzCore
import simd
import SwiftUI

/// Physical optical absorption and subsurface emission coefficients for the
/// 3D raymarched Liquid Glass sphere.
struct GlassOrbOptics: Equatable, Sendable {
    let isClear: Bool
    let absorb: SIMD3<Float>
    let coreA: SIMD3<Float>
    let coreB: SIMD3<Float>
    let caustic: SIMD3<Float>

    static func forTint(_ tint: GlassOrbTint) -> GlassOrbOptics {
        switch tint {
        case .clear:
            return GlassOrbOptics(
                isClear: true,
                absorb: SIMD3<Float>(0.08, 0.05, 0.03),
                coreA: SIMD3<Float>(0.46, 0.90, 1.00),
                coreB: SIMD3<Float>(0.84, 0.72, 1.00),
                caustic: SIMD3<Float>(0.82, 0.96, 1.00)
            )
        case .blue:
            return GlassOrbOptics(
                isClear: false,
                absorb: SIMD3<Float>(1.85, 0.72, 0.08),
                coreA: SIMD3<Float>(0.22, 0.76, 1.00),
                coreB: SIMD3<Float>(0.30, 0.46, 1.00),
                caustic: SIMD3<Float>(0.58, 0.88, 1.00)
            )
        case .violet:
            return GlassOrbOptics(
                isClear: false,
                absorb: SIMD3<Float>(0.76, 1.72, 0.14),
                coreA: SIMD3<Float>(0.68, 0.54, 1.00),
                coreB: SIMD3<Float>(0.94, 0.46, 1.00),
                caustic: SIMD3<Float>(0.90, 0.76, 1.00)
            )
        case .pink:
            return GlassOrbOptics(
                isClear: false,
                absorb: SIMD3<Float>(0.12, 1.65, 0.68),
                coreA: SIMD3<Float>(1.00, 0.42, 0.64),
                coreB: SIMD3<Float>(0.90, 0.32, 0.98),
                caustic: SIMD3<Float>(1.00, 0.74, 0.90)
            )
        case .amber:
            return GlassOrbOptics(
                isClear: false,
                absorb: SIMD3<Float>(0.10, 0.82, 2.05),
                coreA: SIMD3<Float>(1.00, 0.86, 0.28),
                coreB: SIMD3<Float>(1.00, 0.44, 0.12),
                caustic: SIMD3<Float>(1.00, 0.92, 0.64)
            )
        case .mint:
            return GlassOrbOptics(
                isClear: false,
                absorb: SIMD3<Float>(1.62, 0.10, 0.62),
                coreA: SIMD3<Float>(0.34, 0.96, 0.82),
                coreB: SIMD3<Float>(0.24, 0.76, 1.00),
                caustic: SIMD3<Float>(0.72, 1.00, 0.92)
            )
        case .graphite:
            return GlassOrbOptics(
                isClear: false,
                absorb: SIMD3<Float>(1.35, 1.28, 1.15),
                coreA: SIMD3<Float>(0.68, 0.75, 0.86),
                coreB: SIMD3<Float>(0.42, 0.48, 0.60),
                caustic: SIMD3<Float>(0.84, 0.88, 0.95)
            )
        }
    }

    /// Resolves optical properties for the active phase; semantic states
    /// (memo, command, done, error) override the user tint consistently with
    /// the shared indicator palette.
    static func resolve(tint: GlassOrbTint, phase: MicroIndicatorPhase) -> GlassOrbOptics {
        switch phase {
        case .error:
            return GlassOrbOptics(
                isClear: false,
                absorb: SIMD3<Float>(0.12, 1.05, 1.90),
                coreA: SIMD3<Float>(1.00, 0.72, 0.22),
                coreB: SIMD3<Float>(0.98, 0.36, 0.36),
                caustic: SIMD3<Float>(1.00, 0.84, 0.62)
            )
        case .done:
            return GlassOrbOptics(
                isClear: false,
                absorb: SIMD3<Float>(1.72, 0.12, 0.74),
                coreA: SIMD3<Float>(0.24, 0.92, 0.66),
                coreB: SIMD3<Float>(0.18, 0.84, 0.56),
                caustic: SIMD3<Float>(0.68, 1.00, 0.86)
            )
        case .command:
            return GlassOrbOptics(
                isClear: false,
                absorb: SIMD3<Float>(0.10, 0.82, 2.05),
                coreA: SIMD3<Float>(1.00, 0.86, 0.28),
                coreB: SIMD3<Float>(1.00, 0.54, 0.10),
                caustic: SIMD3<Float>(1.00, 0.92, 0.64)
            )
        case .listening(let mode) where mode == .memo:
            return GlassOrbOptics(
                isClear: false,
                absorb: SIMD3<Float>(0.12, 1.72, 0.92),
                coreA: SIMD3<Float>(1.00, 0.56, 0.46),
                coreB: SIMD3<Float>(0.95, 0.28, 0.62),
                caustic: SIMD3<Float>(1.00, 0.78, 0.84)
            )
        case .listening, .processing, .idle:
            return forTint(tint)
        }
    }
}

/// 16-byte-aligned constant buffer mirrored 1:1 inside the MSL fragment shader.
struct GlassOrbUniforms: Sendable {
    var metrics: SIMD4<Float>           // (resW, resH, diameterPt, backingScale)
    var state: SIMD4<Float>             // (time, energy, mode, isClear)
    var absorbAndLock: SIMD4<Float>     // (absorb.rgb, ringMode: 0 none, 1 hold, 2 hands-free)
    var coreAAndLift: SIMD4<Float>      // (coreA.rgb, liftScale)
    var coreBAndDark: SIMD4<Float>      // (coreB.rgb, isDark)
    var causticAndOpacity: SIMD4<Float> // (caustic.rgb, opacity)
}

@MainActor
@Observable
private final class GlassOrbMetalPipelineStore {
    var pipeline: GlassOrbMetalPipeline?
    @ObservationIgnored var didAttemptPrewarm = false
}

/// Runtime-compiled Metal pipeline for the 3D Raymarched Apple Liquid Glass orb.
@MainActor
final class GlassOrbMetalPipeline {
    private static let store = GlassOrbMetalPipelineStore()

    static var shared: GlassOrbMetalPipeline? {
        prewarmIfNeeded()
        return store.pipeline
    }

    static func prewarmIfNeeded() {
        guard !store.didAttemptPrewarm else { return }
        store.didAttemptPrewarm = true

        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            return
        }

        device.makeLibrary(source: shaderSource, options: nil) { library, _ in
            guard let library,
                  let vertexFn = library.makeFunction(name: "glassOrbVertex"),
                  let fragmentFn = library.makeFunction(name: "glassOrbFragment") else {
                return
            }

            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "Resonant.GlassOrb.Pipeline"
            descriptor.vertexFunction = vertexFn
            descriptor.fragmentFunction = fragmentFn
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.colorAttachments[0].isBlendingEnabled = false

            device.makeRenderPipelineState(descriptor: descriptor) { pipelineState, _ in
                guard let pipelineState else { return }
                Task { @MainActor in
                    Self.store.pipeline = GlassOrbMetalPipeline(
                        device: device,
                        commandQueue: queue,
                        pipelineState: pipelineState
                    )
                }
            }
        }
    }

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipelineState: MTLRenderPipelineState

    private init(device: MTLDevice, commandQueue: MTLCommandQueue, pipelineState: MTLRenderPipelineState) {
        self.device = device
        self.commandQueue = commandQueue
        self.pipelineState = pipelineState
    }

    static func compileLibrary(device: MTLDevice) throws -> MTLLibrary {
        try device.makeLibrary(source: shaderSource, options: nil)
    }

    /// Embedded Metal Shading Language source so SwiftPM builds cleanly without
    /// touching `Bundle.module` or external `.metal` resource pipelines.
    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct GlassOrbUniforms {
        float4 metrics;
        float4 state;
        float4 absorbAndLock;
        float4 coreAAndLift;
        float4 coreBAndDark;
        float4 causticAndOpacity;
    };

    struct VertexOut {
        float4 position [[position]];
    };

    inline float sstep(float edge0, float edge1, float x) {
        float denom = edge1 - edge0;
        if (fabs(denom) < 1e-6f) {
            return x >= edge1 ? 1.0f : 0.0f;
        }
        float t = clamp((x - edge0) / denom, 0.0f, 1.0f);
        return t * t * (3.0f - 2.0f * t);
    }

    inline float glslMod(float x, float y) {
        return x - y * floor(x / y);
    }

    inline float smin(float a, float b, float k) {
        float h = clamp(0.5f + 0.5f * (b - a) / k, 0.0f, 1.0f);
        return mix(b, a, h) - k * h * (1.0f - h);
    }

    inline float mapOrb(float3 p, float t, float en, float mode) {
        float isProc = step(1.5f, mode) * step(mode, 2.5f);
        float isErr = step(3.5f, mode);
        // Silence keeps the glass nearly still: the satellite lobes sit inside
        // the main sphere and only the voice (en) pushes them out to deform it.
        float swell = 1.0f + 0.07f * en + 0.012f * isProc * sin(t * 2.4f) + 0.012f * isErr * sin(t * 4.2f);
        float orbitR = (0.025f + 0.18f * en + 0.035f * isProc) * swell;

        float3 c0 = float3(sin(t * 0.72f) * 0.010f, cos(t * 0.88f) * 0.008f, 0.0f) * swell;
        float3 c1 = float3(cos(t * 1.15f + 0.4f), sin(t * 1.42f + 1.2f) * 0.88f, sin(t * 0.94f + 2.1f) * 0.65f) * orbitR;
        float3 c2 = float3(sin(t * 1.38f + 2.3f), cos(t * 1.06f + 0.7f) * 0.92f, cos(t * 1.22f + 0.9f) * 0.65f) * orbitR * 1.06f;
        float3 c3 = float3(-cos(t * 0.95f + 4.1f) * 0.85f, sin(t * 1.54f + 3.4f), sin(t * 1.12f + 1.6f) * 0.7f) * orbitR * 0.92f;

        float d0 = length(p - c0) - 0.62f * swell;
        float d1 = length(p - c1) - (0.37f + 0.04f * en) * swell;
        float d2 = length(p - c2) - (0.35f + 0.03f * en) * swell;
        float d3 = length(p - c3) - 0.31f * swell;

        float d = smin(d0, d1, 0.44f * swell);
        d = smin(d, d2, 0.44f * swell);
        d = smin(d, d3, 0.42f * swell);

        float cap = (sin(p.x * 5.2f + t * 2.4f) * cos(p.y * 4.8f - t * 1.9f) + sin(p.z * 5.6f + t * 2.1f) * 0.65f)
            * (0.0015f + 0.016f * en + 0.003f * isProc);
        return d + cap;
    }

    inline float3 calcNormal(float3 p, float t, float en, float mode) {
        float2 e = float2(0.0022f, -0.0022f);
        return normalize(
            e.xyy * mapOrb(p + e.xyy, t, en, mode) +
            e.yyx * mapOrb(p + e.yyx, t, en, mode) +
            e.yxy * mapOrb(p + e.yxy, t, en, mode) +
            e.xxx * mapOrb(p + e.xxx, t, en, mode)
        );
    }

    inline float3 sampleStudioEnv(float3 dir, float t, float isClear, float isDark, float3 coreA, float3 coreB, float3 caustic) {
        float3 d = normalize(dir);
        float3 baseCol = mix(float3(0.038f, 0.048f, 0.072f), float3(0.015f, 0.022f, 0.036f), isDark);
        float3 col = baseCol;

        float topBox = sstep(0.56f, 0.67f, d.y) * sstep(0.92f, 0.78f, d.y)
            * sstep(0.58f, 0.18f, fabs(d.x + 0.14f - 0.04f * sin(t * 0.7f)))
            * sstep(-0.65f, 0.35f, d.z);
        col += float3(3.8f, 4.0f, 4.4f) * topBox;

        float3 keyR = normalize(float3(0.64f, 0.56f, 0.46f));
        col += float3(1.8f, 2.2f, 2.8f) * sstep(0.86f, 0.97f, dot(d, keyR));

        float leftStrip = sstep(0.70f, 0.94f, -d.x) * sstep(0.45f, 0.0f, fabs(d.y - 0.08f));
        col += float3(0.55f, 1.15f, 1.75f) * leftStrip * 0.85f;

        float floorArc = sstep(-0.32f, -0.48f, d.y) * sstep(-0.78f, -0.60f, d.y) * sstep(0.02f, 0.55f, d.x);
        col += mix(caustic, float3(0.82f, 0.92f, 1.0f), isClear * 0.5f) * floorArc * 1.65f;

        float jewelFloor = sstep(-0.14f, -0.82f, d.y);
        float3 floorTint = mix(mix(coreA, coreB, 0.45f) * 0.95f, mix(float3(0.42f, 0.52f, 0.68f), float3(0.26f, 0.36f, 0.52f), isDark), isClear * 0.72f);
        col += floorTint * jewelFloor;
        return col;
    }

    inline float3 aces(float3 x) {
        return clamp((x * (2.51f * x + 0.03f)) / (x * (2.43f * x + 0.59f) + 0.14f), 0.0f, 1.0f);
    }

    vertex VertexOut glassOrbVertex(uint vid [[vertex_id]]) {
        float2 positions[3] = {
            float2(-1.0f, -1.0f),
            float2( 3.0f, -1.0f),
            float2(-1.0f,  3.0f)
        };
        VertexOut out;
        out.position = float4(positions[vid], 0.0f, 1.0f);
        return out;
    }

    fragment float4 glassOrbFragment(VertexOut in [[stage_in]], constant GlassOrbUniforms& u [[buffer(0)]]) {
        float2 res = u.metrics.xy;
        float diamPt = max(u.metrics.z, 1.0f);
        float scale = max(u.metrics.w, 1.0f);
        float denom = diamPt * scale;
        float2 uv = float2(in.position.x - 0.5f * res.x, 0.5f * res.y - in.position.y) / denom;

        float t = u.state.x;
        float en = u.state.y;
        float mode = u.state.z;
        float isClear = u.state.w;
        float3 absorb = u.absorbAndLock.xyz;
        float ringMode = u.absorbAndLock.w;
        float3 coreA = u.coreAAndLift.xyz;
        float liftScale = max(u.coreAAndLift.w, 0.5f);
        float3 coreB = u.coreBAndDark.xyz;
        float isDark = u.coreBAndDark.w;
        float3 caustic = u.causticAndOpacity.xyz;
        float opacity = u.causticAndOpacity.w;

        float3 ro = float3(0.0f, 0.0f, 3.0f);
        float3 rd = normalize(float3(uv * (0.48f / liftScale), -1.0f));
        float px = 1.6f / denom;
        float isProc = step(1.5f, mode) * step(mode, 2.5f);
        float isDone = step(2.5f, mode) * step(mode, 3.5f);

        float halfPanelUv = min(res.x, res.y) * 0.5f / denom;
        float panelFade = sstep(halfPanelUv - 0.01f, max(0.55f, halfPanelUv * 0.68f), length(uv));

        float shadowD = length((uv - float2(0.04f, -0.20f)) * float2(0.86f, 1.48f));
        float ambShadow = exp(-shadowD * shadowD * 5.2f) * mix(0.24f, 0.44f, isDark);
        float causticD = length((uv - float2(0.08f, -0.26f)) * float2(1.02f, 1.68f));
        float causticPool = exp(-causticD * causticD * 8.6f) * (mix(0.32f, 0.20f, isClear) + 0.26f * en + 0.16f * isDone);
        float haloD = length(uv);
        float voiceHalo = exp(-haloD * haloD * 3.8f) * (0.10f * isProc + 0.24f * en + 0.22f * isDone);

        float3 bgRgb = caustic * causticPool + mix(coreA, coreB, 0.45f) * voiceHalo;
        float bgAlpha = clamp(ambShadow + causticPool * 0.60f + voiceHalo * 0.48f, 0.0f, 0.72f) * panelFade;

        float boundR = 1.18f;
        float b = dot(ro, rd);
        float h = b * b - (dot(ro, ro) - boundR * boundR);
        if (h < 0.0f) {
            float3 outBg = pow(aces(bgRgb), float3(1.0f / 2.2f));
            float a = bgAlpha * opacity;
            return float4(outBg * a, a);
        }

        float tStart = max(0.0f, -b - sqrt(h));
        float tEnd = -b + sqrt(h);
        float tRay = tStart;
        float minDist = 10.0f;
        float tMinDist = tStart;
        bool hit = false;
        for (int i = 0; i < 48; i++) {
            float d = mapOrb(ro + rd * tRay, t, en, mode);
            if (d < minDist) {
                minDist = d;
                tMinDist = tRay;
            }
            if (d < 0.0012f) {
                hit = true;
                break;
            }
            tRay += d * 0.92f;
            if (tRay > tEnd) {
                break;
            }
        }

        if (!hit && minDist > px * 1.25f) {
            float3 outBg = pow(aces(bgRgb), float3(1.0f / 2.2f));
            float a = bgAlpha * opacity;
            return float4(outBg * a, a);
        }

        float cov = hit ? 1.0f : sstep(px * 1.25f, 0.0f, minDist);
        float3 p1 = ro + rd * (hit ? tRay : tMinDist);
        float3 n1 = calcNormal(p1, t, en, mode);
        float cosI = max(dot(-rd, n1), 0.0f);
        float bezel = pow(1.0f - cosI, 1.65f);
        float fresnel = 0.03f + 0.97f * pow(1.0f - cosI, 4.6f);

        float3 reflDir = reflect(rd, n1);
        float3 reflCol = sampleStudioEnv(reflDir, t, isClear, isDark, coreA, coreB, caustic);

        float3 rIn = refract(rd, n1, 1.0f / 1.515f);
        float3 pOut = p1 + rIn * 1.35f;
        float sPrev = 0.02f;
        float sCurr = 0.085f;
        for (int j = 0; j < 24; j++) {
            float dIn = mapOrb(p1 + rIn * sCurr, t, en, mode);
            if (dIn > 0.0f) {
                float lo = sPrev;
                float hi = sCurr;
                for (int k = 0; k < 4; k++) {
                    float mid = 0.5f * (lo + hi);
                    if (mapOrb(p1 + rIn * mid, t, en, mode) > 0.0f) {
                        hi = mid;
                    } else {
                        lo = mid;
                    }
                }
                pOut = p1 + rIn * 0.5f * (lo + hi);
                break;
            }
            sPrev = sCurr;
            sCurr += 0.072f;
        }

        float thick = clamp(length(pOut - p1), 0.05f, 1.75f);
        float3 n2 = -calcNormal(pOut, t, en, mode);

        float3 refrCol = float3(0.0f);
        float3 normSum = float3(0.0f);
        for (int s = 0; s < 6; s++) {
            float f = float(s) / 5.0f;
            float iorS = mix(1.460f, 1.585f, f);
            float3 rOut = refract(rIn, n2, iorS);
            float tir = step(dot(rOut, rOut), 0.0001f);
            float3 exitDir = mix(rOut, reflect(rIn, n2), tir);
            float3 envS = sampleStudioEnv(exitDir, t, isClear, isDark, coreA, coreB, caustic) * mix(1.0f, 1.20f, tir);

            float3 w = clamp(float3(
                1.35f - f * 2.2f,
                1.45f - fabs(f - 0.5f) * 2.7f,
                (f - 0.12f) * 1.9f
            ), 0.0f, 1.0f);
            refrCol += envS * w;
            normSum += w;
        }
        refrCol /= max(normSum, float3(0.001f));

        float3 transmit = exp(-thick * absorb * mix(0.32f, 0.92f, bezel));
        float3 glassBody = refrCol * transmit;

        // Voice: a rim glow that brightens with loudness. No inner blob, no
        // moving caustic: the shape itself carries the motion.
        float3 emit = mix(coreA, coreB, 0.5f) * pow(1.0f - cosI, 2.2f) * en * 0.55f;

        if (isProc > 0.5f) {
            float ang = atan2(p1.y, p1.x);
            float arc = glslMod(ang - t * 3.6f + 6.2831853f, 6.2831853f);
            float comet = sstep(1.9f, 0.0f, arc) * sstep(0.24f, 0.50f, length(p1.xy)) * sstep(0.74f, 0.54f, length(p1.xy));
            emit += mix(caustic, float3(1.0f), 0.65f) * comet * 1.25f;
        }

        // Hold: one crisp ring while the key is held. Hands-free: two rings.
        float isVoicePhase = step(0.5f, mode) * step(mode, 1.5f);
        float ring = 0.0f;
        if (ringMode > 0.5f && isVoicePhase > 0.5f) {
            float r = length(uv / liftScale);
            if (ringMode < 1.5f) {
                float rr = 0.33f + 0.02f * en;
                ring = (1.0f - sstep(px * 0.45f, px * 1.30f, fabs(r - rr))) * 0.78f;
            } else {
                float outer = 1.0f - sstep(px * 0.40f, px * 1.10f, fabs(r - 0.37f));
                float inner = 1.0f - sstep(px * 0.40f, px * 1.10f, fabs(r - 0.295f));
                ring = max(outer, inner) * 0.66f;
            }
            emit += mix(caustic, float3(1.0f), 0.75f) * ring;
        }

        float3 keyDir = normalize(float3(-0.48f, 0.72f, 0.64f));
        float3 H = normalize(keyDir - rd);
        float specPin = pow(max(dot(n1, H), 0.0f), 320.0f) * 3.8f;

        float3 col = mix(glassBody, reflCol, fresnel * 0.92f);
        col += emit;
        col += float3(specPin);

        col = pow(aces(col), float3(1.0f / 2.2f));
        float3 bgTone = pow(aces(bgRgb), float3(1.0f / 2.2f));

        float lumSpec = clamp(specPin * 0.30f + reflCol.r * fresnel * 0.45f, 0.0f, 0.72f);
        float bellyAlpha = mix(0.34f, 0.18f, isClear);
        float glassAlpha = clamp(bellyAlpha + fresnel * 0.68f + lumSpec + ring * 0.45f + length(emit) * 0.2f, 0.0f, 0.99f);

        float3 finalRgb = mix(bgTone, col, cov);
        float finalA = mix(bgAlpha, glassAlpha, cov) * opacity;
        return float4(finalRgb * finalA, finalA);
    }
    """
}

/// SwiftUI bridge hosting a transparent Metal `CAMetalLayer` for the Glass Orb.
struct GlassOrbMetalView: NSViewRepresentable {
    let phase: MicroIndicatorPhase
    /// Target voice energy 0–1 (see `GlassOrbVoiceEnvelope.target(forLevel:)`).
    let energy: Double
    let ring: GlassOrbRing
    let isDragging: Bool
    let diameter: CGFloat
    let tint: GlassOrbTint
    let isDark: Bool
    let time: TimeInterval
    let reduceMotion: Bool

    func makeNSView(context: Context) -> GlassOrbMetalNSView {
        GlassOrbMetalNSView(pipeline: GlassOrbMetalPipeline.shared)
    }

    func updateNSView(_ nsView: GlassOrbMetalNSView, context: Context) {
        nsView.updatePipelineIfNeeded(GlassOrbMetalPipeline.shared)
        nsView.render(
            phase: phase,
            energy: energy,
            ring: ring,
            isDragging: isDragging,
            diameter: diameter,
            tint: tint,
            isDark: isDark,
            time: time,
            reduceMotion: reduceMotion
        )
    }
}

/// Transparent hardware-accelerated `NSView` rendering the Liquid Glass orb at
/// panel frame cadence without extra intermediate render targets.
@MainActor
final class GlassOrbMetalNSView: NSView {
    private nonisolated static let maxInFlightPresentations = 2
    private nonisolated static let inFlightResetTimeout: CFTimeInterval = 1.5

    private var pipeline: GlassOrbMetalPipeline?
    private let metalLayer = CAMetalLayer()
    private let inFlightPresentations = OSAllocatedUnfairLock<(count: Int, oldestTime: CFTimeInterval)>(initialState: (0, 0))
    nonisolated(unsafe) private var occlusionObserver: NSObjectProtocol?

    private var animPhase: Double = 1.65
    private var voiceEnvelope = GlassOrbVoiceEnvelope()
    private var lastTickTime: TimeInterval?
    private var lastUniforms: GlassOrbUniforms?

    init(pipeline: GlassOrbMetalPipeline?) {
        self.pipeline = pipeline
        super.init(frame: .zero)
        configureMetalLayer()
    }

    required init?(coder: NSCoder) {
        self.pipeline = GlassOrbMetalPipeline.shared
        super.init(coder: coder)
        configureMetalLayer()
    }

    deinit {
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
    }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        guard let window else { return }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.window else { return }
                if window.occlusionState.contains(.visible) {
                    self.inFlightPresentations.withLock { state in
                        if state.count >= Self.maxInFlightPresentations,
                           CACurrentMediaTime() - state.oldestTime >= 0.25 {
                            state = (0, 0)
                        }
                    }
                    self.redrawForGeometryChange()
                }
            }
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        redrawForGeometryChange()
    }

    override func layout() {
        super.layout()
        redrawForGeometryChange()
    }

    func updatePipelineIfNeeded(_ next: GlassOrbMetalPipeline?) {
        guard let next, pipeline !== next else { return }
        pipeline = next
        if metalLayer.device !== next.device {
            metalLayer.device = next.device
        }
        if let uniforms = lastUniforms {
            drawFrame(uniforms: uniforms)
        }
    }

    private func configureMetalLayer() {
        metalLayer.device = pipeline?.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.isOpaque = false
        metalLayer.framebufferOnly = true
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.displaySyncEnabled = false
        layerContentsRedrawPolicy = .duringViewResize
        wantsLayer = true
    }

    private func redrawForGeometryChange() {
        syncDrawableGeometry()
        if var uniforms = lastUniforms {
            let scale = Float(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
            uniforms.metrics.x = Float(metalLayer.drawableSize.width)
            uniforms.metrics.y = Float(metalLayer.drawableSize.height)
            uniforms.metrics.w = scale
            drawFrame(uniforms: uniforms)
        }
    }

    func render(
        phase: MicroIndicatorPhase,
        energy: Double,
        ring: GlassOrbRing,
        isDragging: Bool,
        diameter: CGFloat,
        tint: GlassOrbTint,
        isDark: Bool,
        time: TimeInterval,
        reduceMotion: Bool
    ) {
        syncDrawableGeometry()

        // Wall clock, not the timeline date: under Reduce Motion the timeline
        // is paused and only level changes redraw, but the envelope must still advance.
        let now = CACurrentMediaTime()
        let dt: Double
        if let lastTickTime {
            dt = min(max(now - lastTickTime, 0), 0.064)
        } else {
            dt = 1.0 / 60.0
        }
        lastTickTime = now

        let targetEnergy = phase.isVoiceReactive ? min(max(energy, 0), 1) : 0
        // Fast attack, slower release: follows the voice without jitter.
        let smoothed = voiceEnvelope.step(toward: targetEnergy, dt: dt)
        let shapeEnergy: Double
        if reduceMotion {
            // Still: no drift, and the voice only brightens the rim a little.
            animPhase = 1.65
            shapeEnergy = smoothed * GlassOrbVoiceEnvelope.reducedMotionScale
        } else {
            animPhase += dt * GlassOrbVoiceEnvelope.motionRate(for: phase, energy: smoothed)
            shapeEnergy = smoothed
        }

        let modeValue: Float = switch phase {
        case .idle: 0
        case .listening, .command: 1
        case .processing: 2
        case .done: 3
        case .error: 4
        }

        let optics = GlassOrbOptics.resolve(tint: tint, phase: phase)
        let scale = Float(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let liftScale: Float = (isDragging && !reduceMotion) ? 1.06 : 1.0

        let uniforms = GlassOrbUniforms(
            metrics: SIMD4<Float>(
                Float(metalLayer.drawableSize.width),
                Float(metalLayer.drawableSize.height),
                Float(diameter),
                scale
            ),
            state: SIMD4<Float>(
                Float(animPhase),
                Float(shapeEnergy),
                modeValue,
                optics.isClear ? 1.0 : 0.0
            ),
            absorbAndLock: SIMD4<Float>(optics.absorb.x, optics.absorb.y, optics.absorb.z, ring.shaderValue),
            coreAAndLift: SIMD4<Float>(optics.coreA.x, optics.coreA.y, optics.coreA.z, liftScale),
            coreBAndDark: SIMD4<Float>(optics.coreB.x, optics.coreB.y, optics.coreB.z, isDark ? 1.0 : 0.0),
            causticAndOpacity: SIMD4<Float>(optics.caustic.x, optics.caustic.y, optics.caustic.z, 1.0)
        )
        lastUniforms = uniforms
        drawFrame(uniforms: uniforms)
    }

    private func syncDrawableGeometry() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let width = max(1, Int((bounds.width * scale).rounded()))
        let height = max(1, Int((bounds.height * scale).rounded()))
        if Int(metalLayer.drawableSize.width) != width || Int(metalLayer.drawableSize.height) != height {
            metalLayer.drawableSize = CGSize(width: width, height: height)
        }
    }

    private func drawFrame(uniforms: GlassOrbUniforms) {
        guard let pipeline,
              metalLayer.drawableSize.width >= 1,
              metalLayer.drawableSize.height >= 1 else {
            return
        }
        if let window, !window.occlusionState.contains(.visible) {
            return
        }
        let now = CACurrentMediaTime()
        let canDraw = inFlightPresentations.withLock { state -> Bool in
            if state.count >= Self.maxInFlightPresentations {
                if now - state.oldestTime < Self.inFlightResetTimeout {
                    return false
                }
                state = (0, 0)
            }
            return true
        }
        guard canDraw,
              let drawable = metalLayer.nextDrawable(),
              let commandBuffer = pipeline.commandQueue.makeCommandBuffer() else {
            return
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            return
        }
        encoder.setRenderPipelineState(pipeline.pipelineState)
        var copy = uniforms
        encoder.setFragmentBytes(&copy, length: MemoryLayout<GlassOrbUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        let lock = inFlightPresentations
        lock.withLock { state in
            if state.count == 0 {
                state.oldestTime = now
            }
            state.count += 1
        }
        let released = OSAllocatedUnfairLock(initialState: false)
        drawable.addPresentedHandler { _ in
            let shouldDecrement = released.withLock { alreadyReleased -> Bool in
                guard !alreadyReleased else { return false }
                alreadyReleased = true
                return true
            }
            guard shouldDecrement else { return }
            lock.withLock { state in
                state.count = max(0, state.count - 1)
                if state.count == 0 {
                    state.oldestTime = 0
                }
            }
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
