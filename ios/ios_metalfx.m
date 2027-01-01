#import <Metal/Metal.h>
#if __has_include(<IOSurface/IOSurfaceRef.h>)
#import <IOSurface/IOSurfaceRef.h>
#elif __has_include(<IOSurface/IOSurface.h>)
#import <IOSurface/IOSurface.h>
#endif
#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define S2_HAS_METALFX_SDK 1
#else
#define S2_HAS_METALFX_SDK 0
#endif
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl32.h>
#include <stdatomic.h>
#include <stdint.h>

/* ANGLE Metal / IOSurface interop constants (EGL_ANGLE_iosurface_client_buffer, EGL_ANGLE_device_metal). */
#ifndef EGL_IOSURFACE_ANGLE
#define EGL_IOSURFACE_ANGLE 0x3454
#endif
#ifndef EGL_IOSURFACE_PLANE_ANGLE
#define EGL_IOSURFACE_PLANE_ANGLE 0x345A
#endif
#ifndef EGL_TEXTURE_TYPE_ANGLE
#define EGL_TEXTURE_TYPE_ANGLE 0x345C
#endif
#ifndef EGL_TEXTURE_INTERNAL_FORMAT_ANGLE
#define EGL_TEXTURE_INTERNAL_FORMAT_ANGLE 0x345D
#endif
#ifndef EGL_IOSURFACE_USAGE_HINT_ANGLE
#define EGL_IOSURFACE_USAGE_HINT_ANGLE 0x348A
#endif
#ifndef EGL_IOSURFACE_READ_HINT_ANGLE
#define EGL_IOSURFACE_READ_HINT_ANGLE 0x0001
#endif
#ifndef EGL_IOSURFACE_WRITE_HINT_ANGLE
#define EGL_IOSURFACE_WRITE_HINT_ANGLE 0x0002
#endif
#ifndef EGL_METAL_DEVICE_ANGLE
#define EGL_METAL_DEVICE_ANGLE 0x34A6
#endif
#ifndef GL_BGRA_EXT
#define GL_BGRA_EXT 0x80E1
#endif

#define S2_MFX_RING 3

typedef struct {
    int probed;
    int available;
    int disabled_runtime;
    uint32_t in_w, in_h, out_w, out_h;
    uint32_t frame_idx;
    EGLDisplay dpy;
    EGLConfig pbuf_cfg;
    IOSurfaceRef in_surf[S2_MFX_RING];
    IOSurfaceRef out_surf[S2_MFX_RING];
    EGLSurface in_pbuf[S2_MFX_RING];
    EGLSurface out_pbuf[S2_MFX_RING];
    GLuint in_tex[S2_MFX_RING];
    GLuint out_tex[S2_MFX_RING];
    GLuint in_fbo[S2_MFX_RING];
    GLuint src_fbo;
} s2_metalfx_gl_state;

typedef struct {
    int probed;
    int available;
    int disabled_runtime;
    int has_prev;
    uint32_t w, h;
    EGLDisplay dpy;
    IOSurfaceRef curr_surf;
    IOSurfaceRef mid_surf;
    EGLSurface curr_pbuf;
    EGLSurface mid_pbuf;
    GLuint curr_tex;
    GLuint mid_tex;
    GLuint curr_fbo;
    GLuint src_fbo;
} s2_fg_gl_state;

static s2_metalfx_gl_state g_mfx = {0};
static s2_fg_gl_state g_fg = {0};
static _Atomic int g_fg_active = 0;
static id<MTLDevice> g_mfx_device = nil;
static id<MTLCommandQueue> g_mfx_queue = nil;
static id<MTLTexture> g_mfx_in_mtl[S2_MFX_RING];
static id<MTLTexture> g_mfx_out_mtl[S2_MFX_RING];
static dispatch_semaphore_t g_mfx_inflight = nil;
static id<MTLComputePipelineState> g_fg_pso = nil;
static id<MTLTexture> g_fg_prev_mtl = nil;
static id<MTLTexture> g_fg_curr_mtl = nil;
static id<MTLTexture> g_fg_mid_mtl = nil;
#if S2_HAS_METALFX_SDK
static id g_mfx_scaler = nil; /* id<MTLFXSpatialScaler> on iOS 16+ */
#endif

static NSString * const kS2FrameGenMSL = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"constexpr sampler kFgLinSampler(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"/* 4 bilinear taps at (+-1, +-1) px cover a full 4x4 (16-pixel) block via hardware 2x2 filtering,\n"
" * preventing 1x1 grass/brick/wall pixel mismatching and confetti artifacts. */\n"
"static inline half fg_block_sad(\n"
"    texture2d<half, access::sample> prevTex,\n"
"    texture2d<half, access::sample> currTex,\n"
"    float2 uv,\n"
"    float2 offPx,\n"
"    float2 inv)\n"
"{\n"
"    float2 dOff = offPx * inv;\n"
"    float2 uP = uv - dOff;\n"
"    float2 uC = uv + dOff;\n"
"    float2 d0 = float2(-inv.x, -inv.y);\n"
"    float2 d1 = float2( inv.x, -inv.y);\n"
"    float2 d2 = float2(-inv.x,  inv.y);\n"
"    float2 d3 = float2( inv.x,  inv.y);\n"
"    half3 e0 = abs(currTex.sample(kFgLinSampler, uC + d0).rgb - prevTex.sample(kFgLinSampler, uP + d0).rgb);\n"
"    half3 e1 = abs(currTex.sample(kFgLinSampler, uC + d1).rgb - prevTex.sample(kFgLinSampler, uP + d1).rgb);\n"
"    half3 e2 = abs(currTex.sample(kFgLinSampler, uC + d2).rgb - prevTex.sample(kFgLinSampler, uP + d2).rgb);\n"
"    half3 e3 = abs(currTex.sample(kFgLinSampler, uC + d3).rgb - prevTex.sample(kFgLinSampler, uP + d3).rgb);\n"
"    half3 avg = (e0 + e1 + e2 + e3) * half(0.25);\n"
"    return avg.r + avg.g + avg.b;\n"
"}\n"
"kernel void s2_fg_interp(\n"
"    texture2d<half, access::sample> prevTex [[texture(0)]],\n"
"    texture2d<half, access::sample> currTex [[texture(1)]],\n"
"    texture2d<half, access::write> outTex [[texture(2)]],\n"
"    uint2 gid [[thread_position_in_grid]])\n"
"{\n"
"    uint w = outTex.get_width();\n"
"    uint h = outTex.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    float2 inv = float2(1.0 / float(w), 1.0 / float(h));\n"
"    float2 uv = (float2(gid) + 0.5) * inv;\n"
"    half4 c = currTex.sample(kFgLinSampler, uv);\n"
"    half4 pr = prevTex.sample(kFgLinSampler, uv);\n"
"    /* Backbuffer is stored top-down (gid.y == 0 is top of screen, gid.y == h-1 is bottom).\n"
"     * Protect top bar (0..10%) and bottom Sims 2 HUD / catalog / town bin (72..100%) from warping. */\n"
"    if (gid.y < (h * 10u) / 100u || gid.y > (h * 72u) / 100u) {\n"
"        outTex.write(c, gid);\n"
"        return;\n"
"    }\n"
"    half3 diff0 = abs(c.rgb - pr.rgb);\n"
"    half sadCenter = diff0.r + diff0.g + diff0.b;\n"
"    /* Static pixels pass current frame directly without wasting bandwidth. */\n"
"    if (sadCenter < half(0.012)) {\n"
"        outTex.write(c, gid);\n"
"        return;\n"
"    }\n"
"    half sad0 = fg_block_sad(prevTex, currTex, uv, float2(0.0), inv);\n"
"    if (sad0 < half(0.018)) {\n"
"        outTex.write(c, gid);\n"
"        return;\n"
"    }\n"
"    /* Coarse symmetric midpoint search with small distance regularization so uniform regions stay anchored. */\n"
"    float2 bestOff = float2(0.0);\n"
"    half bestRaw = sad0;\n"
"    half bestScore = sad0;\n"
"    const float2 coarse[12] = {\n"
"        float2( 5.0,  0.0), float2(-5.0,  0.0), float2( 0.0,  5.0), float2( 0.0, -5.0),\n"
"        float2( 4.0,  4.0), float2(-4.0,  4.0), float2( 4.0, -4.0), float2(-4.0, -4.0),\n"
"        float2(12.0,  0.0), float2(-12.0, 0.0), float2( 0.0, 12.0), float2( 0.0, -12.0)\n"
"    };\n"
"    for (int i = 0; i < 12; ++i) {\n"
"        float2 off = coarse[i];\n"
"        half raw = fg_block_sad(prevTex, currTex, uv, off, inv);\n"
"        half score = raw + half(0.0025) * half(abs(off.x) + abs(off.y));\n"
"        if (score < bestScore) { bestScore = score; bestRaw = raw; bestOff = off; }\n"
"    }\n"
"    /* Medium +-2.5px refinement around best coarse motion vector. */\n"
"    const float2 med[4] = {\n"
"        float2( 2.5, 0.0), float2(-2.5, 0.0), float2(0.0,  2.5), float2(0.0, -2.5)\n"
"    };\n"
"    float2 base1 = bestOff;\n"
"    for (int i = 0; i < 4; ++i) {\n"
"        float2 off = base1 + med[i];\n"
"        half raw = fg_block_sad(prevTex, currTex, uv, off, inv);\n"
"        half score = raw + half(0.0025) * half(abs(off.x) + abs(off.y));\n"
"        if (score < bestScore) { bestScore = score; bestRaw = raw; bestOff = off; }\n"
"    }\n"
"    /* Subpixel +-1.0px refinement only when match is promising. */\n"
"    if (bestRaw < half(0.45)) {\n"
"        const float2 fine[4] = {\n"
"            float2( 1.0, 0.0), float2(-1.0, 0.0), float2(0.0,  1.0), float2(0.0, -1.0)\n"
"        };\n"
"        float2 base2 = bestOff;\n"
"        for (int i = 0; i < 4; ++i) {\n"
"            float2 off = base2 + fine[i];\n"
"            half raw = fg_block_sad(prevTex, currTex, uv, off, inv);\n"
"            half score = raw + half(0.0025) * half(abs(off.x) + abs(off.y));\n"
"            if (score < bestScore) { bestScore = score; bestRaw = raw; bestOff = off; }\n"
"        }\n"
"    }\n"
"    /* If zero motion won, avoid ghosting popups/cutaways/scene cuts. */\n"
"    if (abs(bestOff.x) < 0.25 && abs(bestOff.y) < 0.25) {\n"
"        if (sad0 < half(0.18) && sadCenter < half(0.24)) {\n"
"            outTex.write(half4(mix(c.rgb, pr.rgb, half(0.35)), c.a), gid);\n"
"        } else {\n"
"            outTex.write(c, gid);\n"
"        }\n"
"        return;\n"
"    }\n"
"    float2 dBest = bestOff * inv;\n"
"    half4 sp = prevTex.sample(kFgLinSampler, uv - dBest);\n"
"    half4 sc = currTex.sample(kFgLinSampler, uv + dBest);\n"
"    half3 cDiff = abs(sc.rgb - sp.rgb);\n"
"    half centerErr = cDiff.r + cDiff.g + cDiff.b;\n"
"    half matchErr = max(bestRaw, centerErr * half(0.75));\n"
"    /* Strict validation: reject disocclusions, scene cuts, and false matches that do not\n"
"     * beat zero-motion by at least 25%, falling back cleanly to unshifted current pixel c. */\n"
"    if (matchErr >= half(0.24) || bestRaw >= sad0 * half(0.75)) {\n"
"        outTex.write(c, gid);\n"
"        return;\n"
"    }\n"
"    half conf = clamp((half(0.24) - matchErr) / half(0.16), half(0.0), half(1.0));\n"
"    half3 midRgb = half(0.5) * (sc.rgb + sp.rgb);\n"
"    half3 outRgb = mix(c.rgb, midRgb, conf);\n"
"    outTex.write(half4(outRgb, c.a), gid);\n"
"}\n";

static IOSurfaceRef s2_mfx_create_iosurface(uint32_t w, uint32_t h) {
    uint32_t bpp = 4u;
    uint32_t bpr = (w * bpp + 15u) & ~15u;
    size_t alloc_size = (size_t)bpr * (size_t)h;
    NSDictionary *props = @{
        (__bridge id)kIOSurfaceWidth: @(w),
        (__bridge id)kIOSurfaceHeight: @(h),
        (__bridge id)kIOSurfaceBytesPerElement: @(bpp),
        (__bridge id)kIOSurfaceBytesPerRow: @(bpr),
        (__bridge id)kIOSurfaceAllocSize: @(alloc_size),
        (__bridge id)kIOSurfacePixelFormat: @((uint32_t)0x42475241u), /* 'BGRA' / kCVPixelFormatType_32BGRA */
    };
    return IOSurfaceCreate((__bridge CFDictionaryRef)props);
}

static void s2_fg_release_targets(void) {
    if (g_fg.src_fbo) { glDeleteFramebuffers(1, &g_fg.src_fbo); g_fg.src_fbo = 0; }
    if (g_fg.curr_fbo) { glDeleteFramebuffers(1, &g_fg.curr_fbo); g_fg.curr_fbo = 0; }
    if (g_fg.dpy != EGL_NO_DISPLAY) {
        if (g_fg.curr_pbuf != EGL_NO_SURFACE) {
            eglReleaseTexImage(g_fg.dpy, g_fg.curr_pbuf, EGL_BACK_BUFFER);
            eglDestroySurface(g_fg.dpy, g_fg.curr_pbuf);
            g_fg.curr_pbuf = EGL_NO_SURFACE;
        }
        if (g_fg.mid_pbuf != EGL_NO_SURFACE) {
            eglReleaseTexImage(g_fg.dpy, g_fg.mid_pbuf, EGL_BACK_BUFFER);
            eglDestroySurface(g_fg.dpy, g_fg.mid_pbuf);
            g_fg.mid_pbuf = EGL_NO_SURFACE;
        }
    }
    if (g_fg.curr_tex) { glDeleteTextures(1, &g_fg.curr_tex); g_fg.curr_tex = 0; }
    if (g_fg.mid_tex) { glDeleteTextures(1, &g_fg.mid_tex); g_fg.mid_tex = 0; }
    if (g_fg.curr_surf) { CFRelease(g_fg.curr_surf); g_fg.curr_surf = NULL; }
    if (g_fg.mid_surf) { CFRelease(g_fg.mid_surf); g_fg.mid_surf = NULL; }
    g_fg_prev_mtl = nil;
    g_fg_curr_mtl = nil;
    g_fg_mid_mtl = nil;
    g_fg.w = g_fg.h = 0;
    g_fg.has_prev = 0;
}

static void s2_mfx_release_targets(void) {
    if (g_mfx.src_fbo) { glDeleteFramebuffers(1, &g_mfx.src_fbo); g_mfx.src_fbo = 0; }
    for (int i = 0; i < S2_MFX_RING; ++i) {
        if (g_mfx.in_fbo[i]) { glDeleteFramebuffers(1, &g_mfx.in_fbo[i]); g_mfx.in_fbo[i] = 0; }
        if (g_mfx.dpy != EGL_NO_DISPLAY) {
            if (g_mfx.in_pbuf[i] != EGL_NO_SURFACE) {
                eglReleaseTexImage(g_mfx.dpy, g_mfx.in_pbuf[i], EGL_BACK_BUFFER);
                eglDestroySurface(g_mfx.dpy, g_mfx.in_pbuf[i]);
                g_mfx.in_pbuf[i] = EGL_NO_SURFACE;
            }
            if (g_mfx.out_pbuf[i] != EGL_NO_SURFACE) {
                eglReleaseTexImage(g_mfx.dpy, g_mfx.out_pbuf[i], EGL_BACK_BUFFER);
                eglDestroySurface(g_mfx.dpy, g_mfx.out_pbuf[i]);
                g_mfx.out_pbuf[i] = EGL_NO_SURFACE;
            }
        }
        if (g_mfx.in_tex[i]) { glDeleteTextures(1, &g_mfx.in_tex[i]); g_mfx.in_tex[i] = 0; }
        if (g_mfx.out_tex[i]) { glDeleteTextures(1, &g_mfx.out_tex[i]); g_mfx.out_tex[i] = 0; }
        if (g_mfx.in_surf[i]) { CFRelease(g_mfx.in_surf[i]); g_mfx.in_surf[i] = NULL; }
        if (g_mfx.out_surf[i]) { CFRelease(g_mfx.out_surf[i]); g_mfx.out_surf[i] = NULL; }
        g_mfx_in_mtl[i] = nil;
        g_mfx_out_mtl[i] = nil;
    }
#if S2_HAS_METALFX_SDK
    g_mfx_scaler = nil;
#endif
    g_mfx.in_w = g_mfx.in_h = g_mfx.out_w = g_mfx.out_h = 0;
    g_mfx.frame_idx = 0;
}

void s2_ios_metalfx_reset(void) {
    @autoreleasepool {
        s2_mfx_release_targets();
        s2_fg_release_targets();
        g_mfx.dpy = EGL_NO_DISPLAY;
        g_mfx.pbuf_cfg = NULL;
        g_mfx.disabled_runtime = 0;
        g_fg.dpy = EGL_NO_DISPLAY;
        g_fg.disabled_runtime = 0;
        if (!g_mfx_device || !g_mfx_queue) {
            g_mfx.probed = 0;
            g_mfx.available = 0;
            g_fg.probed = 0;
            g_fg.available = 0;
        }
    }
}

static _Atomic int g_fg_display_hz = 60;

void s2_ios_framegen_set_display_hz(int hz) {
    atomic_store_explicit(&g_fg_display_hz, hz >= 100 ? 120 : 60, memory_order_release);
}

void s2_ios_framegen_set_active(int active) {
    int want = active ? 1 : 0;
    int prev = atomic_exchange_explicit(&g_fg_active, want, memory_order_acq_rel);
    if (!want || prev != want) {
        g_fg.has_prev = 0;
    }
}

int s2_ios_framegen_active(void) {
    return atomic_load_explicit(&g_fg_active, memory_order_acquire) ? 1 : 0;
}

int s2_ios_framegen_should_emit(uint64_t frame_dt_ns) {
    if (!s2_ios_framegen_active()) return 0;
    int hz = atomic_load_explicit(&g_fg_display_hz, memory_order_acquire);
    /* Automatic half-rate FG:
     * - 120Hz ProMotion (60->120): emit on every real frame (~16.6ms cadence).
     * - 60Hz display (30->60):     emit on every real frame (~33.3ms cadence).
     * Upper cap (250ms) skips stale frames after loading screens or app switches. */
    uint64_t min_dt = (hz >= 100) ? 7000000ULL : 12000000ULL;
    return (frame_dt_ns >= min_dt && frame_dt_ns <= 250000000ULL) ? 1 : 0;
}

int s2_ios_framegen_supported(void) {
    @autoreleasepool {
        id<MTLDevice> dev = g_mfx_device ? g_mfx_device : MTLCreateSystemDefaultDevice();
        return dev ? 1 : 0;
    }
}

static id<MTLDevice> s2_mfx_query_device(EGLDisplay dpy) {
    if (dpy != EGL_NO_DISPLAY) {
        PFNEGLQUERYDISPLAYATTRIBEXTPROC qDpy =
            (PFNEGLQUERYDISPLAYATTRIBEXTPROC)eglGetProcAddress("eglQueryDisplayAttribEXT");
        PFNEGLQUERYDEVICEATTRIBEXTPROC qDev =
            (PFNEGLQUERYDEVICEATTRIBEXTPROC)eglGetProcAddress("eglQueryDeviceAttribEXT");
        if (qDpy && qDev) {
            EGLAttrib eglDev = 0;
            if (qDpy(dpy, EGL_DEVICE_EXT, &eglDev) && eglDev) {
                EGLAttrib mtlPtr = 0;
                if (qDev((EGLDeviceEXT)eglDev, EGL_METAL_DEVICE_ANGLE, &mtlPtr) && mtlPtr) {
                    return (__bridge id<MTLDevice>)(void *)mtlPtr;
                }
            }
        }
    }
    return MTLCreateSystemDefaultDevice();
}

static int s2_mfx_ensure_metal_queue(EGLDisplay dpy) {
    if (g_mfx_device && g_mfx_queue) return 1;
    const char *exts = (dpy != EGL_NO_DISPLAY) ? eglQueryString(dpy, EGL_EXTENSIONS) : NULL;
    if (!exts || !strstr(exts, "EGL_ANGLE_iosurface_client_buffer")) return 0;
    id<MTLDevice> dev = s2_mfx_query_device(dpy);
    if (!dev) return 0;
    id<MTLCommandQueue> q = [dev newCommandQueue];
    if (!q) return 0;
    g_mfx_device = dev;
    g_mfx_queue = q;
    if (!g_mfx_inflight) {
        g_mfx_inflight = dispatch_semaphore_create(S2_MFX_RING);
    }
    return 1;
}

static int s2_mfx_probe(EGLDisplay dpy) {
    if (g_mfx.probed) return g_mfx.available;
    g_mfx.probed = 1;
    g_mfx.available = 0;
#if S2_HAS_METALFX_SDK
    if (@available(iOS 16.0, *)) {
        if (![MTLFXSpatialScalerDescriptor class]) {
            void_log("[metalfx] framework unavailable -> EASU/RCAS sharpening fallback");
            return 0;
        }
        if (!s2_mfx_ensure_metal_queue(dpy)) {
            void_log("[metalfx] Metal/IOSurface interop unavailable -> EASU/RCAS fallback");
            return 0;
        }
        if (![MTLFXSpatialScalerDescriptor supportsDevice:g_mfx_device]) {
            void_log("[metalfx] GPU does not support MTLFXSpatialScaler -> EASU/RCAS fallback");
            return 0;
        }
        g_mfx.available = 1;
        void_log("[metalfx] Apple MetalFX Spatial Scaler ready on %s (triple-buffered)", g_mfx_device.name.UTF8String);
        return 1;
    }
#endif
    void_log("[metalfx] requires iOS 16+ -> EASU/RCAS sharpening fallback");
    return 0;
}

int s2_ios_metalfx_available(void) {
    if (g_mfx.disabled_runtime) return 0;
    if (g_mfx.probed) return g_mfx.available;
#if S2_HAS_METALFX_SDK
    if (@available(iOS 16.0, *)) {
        @autoreleasepool {
            id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
            return ([MTLFXSpatialScalerDescriptor class] && dev && [MTLFXSpatialScalerDescriptor supportsDevice:dev]) ? 1 : 0;
        }
    }
#endif
    return 0;
}

static EGLSurface s2_mfx_wrap_iosurface(EGLDisplay dpy, EGLConfig cfg, IOSurfaceRef surf,
                                        uint32_t w, uint32_t h, EGLint usageHint) {
    const EGLint attrs[] = {
        EGL_WIDTH, (EGLint)w,
        EGL_HEIGHT, (EGLint)h,
        EGL_IOSURFACE_PLANE_ANGLE, 0,
        EGL_TEXTURE_TARGET, EGL_TEXTURE_2D,
        EGL_TEXTURE_INTERNAL_FORMAT_ANGLE, GL_BGRA_EXT,
        EGL_TEXTURE_FORMAT, EGL_TEXTURE_RGBA,
        EGL_TEXTURE_TYPE_ANGLE, GL_UNSIGNED_BYTE,
        EGL_IOSURFACE_USAGE_HINT_ANGLE, usageHint,
        EGL_NONE,
    };
    EGLSurface s = eglCreatePbufferFromClientBuffer(dpy, EGL_IOSURFACE_ANGLE, (EGLClientBuffer)surf, cfg, attrs);
    if (s != EGL_NO_SURFACE) return s;
    const EGLint attrs_simple[] = {
        EGL_WIDTH, (EGLint)w,
        EGL_HEIGHT, (EGLint)h,
        EGL_IOSURFACE_PLANE_ANGLE, 0,
        EGL_TEXTURE_TARGET, EGL_TEXTURE_2D,
        EGL_TEXTURE_INTERNAL_FORMAT_ANGLE, GL_BGRA_EXT,
        EGL_TEXTURE_FORMAT, EGL_TEXTURE_RGBA,
        EGL_TEXTURE_TYPE_ANGLE, GL_UNSIGNED_BYTE,
        EGL_NONE,
    };
    return eglCreatePbufferFromClientBuffer(dpy, EGL_IOSURFACE_ANGLE, (EGLClientBuffer)surf, cfg, attrs_simple);
}

static EGLConfig s2_mfx_pick_pbuf_cfg(EGLDisplay dpy, EGLConfig fallback) {
    const EGLint cfg_attrs[] = {
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT_KHR,
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_BIND_TO_TEXTURE_RGBA, EGL_TRUE,
        EGL_NONE,
    };
    EGLConfig picked = NULL;
    EGLint n = 0;
    if (eglChooseConfig(dpy, cfg_attrs, &picked, 1, &n) && n >= 1 && picked) return picked;
    return fallback;
}

static int s2_mfx_setup(EGLDisplay dpy, EGLConfig cfg, uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h) {
#if S2_HAS_METALFX_SDK
    if (@available(iOS 16.0, *)) {
        @autoreleasepool {
            s2_mfx_release_targets();
            g_mfx.dpy = dpy;

            MTLFXSpatialScalerDescriptor *sd = [[MTLFXSpatialScalerDescriptor alloc] init];
            sd.inputWidth = in_w;
            sd.inputHeight = in_h;
            sd.outputWidth = out_w;
            sd.outputHeight = out_h;
            sd.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
            sd.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
            sd.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
            id<MTLFXSpatialScaler> scaler = [sd newSpatialScalerWithDevice:g_mfx_device];
            if (!scaler) {
                void_log("[metalfx] scaler unsupported for %ux%u -> %ux%u -> EASU/RCAS fallback", in_w, in_h, out_w, out_h);
                goto fail_soft;
            }

            EGLConfig use_cfg = s2_mfx_pick_pbuf_cfg(dpy, cfg);
            g_mfx.pbuf_cfg = use_cfg;

            glGenFramebuffers(1, &g_mfx.src_fbo);
            MTLTextureDescriptor *inDesc =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                   width:in_w
                                                                  height:in_h
                                                               mipmapped:NO];
            inDesc.usage = scaler.colorTextureUsage | MTLTextureUsageShaderRead;
            inDesc.storageMode = MTLStorageModeShared;

            MTLTextureDescriptor *outDesc =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                   width:out_w
                                                                  height:out_h
                                                               mipmapped:NO];
            outDesc.usage = scaler.outputTextureUsage | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            outDesc.storageMode = MTLStorageModeShared;

            glActiveTexture(GL_TEXTURE31);
            for (int i = 0; i < S2_MFX_RING; ++i) {
                g_mfx.in_surf[i] = s2_mfx_create_iosurface(in_w, in_h);
                g_mfx.out_surf[i] = s2_mfx_create_iosurface(out_w, out_h);
                if (!g_mfx.in_surf[i] || !g_mfx.out_surf[i]) goto fail;

                g_mfx.in_pbuf[i] = s2_mfx_wrap_iosurface(dpy, use_cfg, g_mfx.in_surf[i], in_w, in_h,
                                                         EGL_IOSURFACE_WRITE_HINT_ANGLE | EGL_IOSURFACE_READ_HINT_ANGLE);
                g_mfx.out_pbuf[i] = s2_mfx_wrap_iosurface(dpy, use_cfg, g_mfx.out_surf[i], out_w, out_h,
                                                          EGL_IOSURFACE_READ_HINT_ANGLE);
                if (g_mfx.in_pbuf[i] == EGL_NO_SURFACE || g_mfx.out_pbuf[i] == EGL_NO_SURFACE) goto fail;

                glGenTextures(1, &g_mfx.in_tex[i]);
                glBindTexture(GL_TEXTURE_2D, g_mfx.in_tex[i]);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                if (!eglBindTexImage(dpy, g_mfx.in_pbuf[i], EGL_BACK_BUFFER)) goto fail;

                glGenTextures(1, &g_mfx.out_tex[i]);
                glBindTexture(GL_TEXTURE_2D, g_mfx.out_tex[i]);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                if (!eglBindTexImage(dpy, g_mfx.out_pbuf[i], EGL_BACK_BUFFER)) goto fail;
                glBindTexture(GL_TEXTURE_2D, 0);

                glGenFramebuffers(1, &g_mfx.in_fbo[i]);
                glBindFramebuffer(GL_FRAMEBUFFER, g_mfx.in_fbo[i]);
                glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, g_mfx.in_tex[i], 0);
                GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
                glBindFramebuffer(GL_FRAMEBUFFER, 0);
                if (st != GL_FRAMEBUFFER_COMPLETE) goto fail;

                g_mfx_in_mtl[i] = [g_mfx_device newTextureWithDescriptor:inDesc iosurface:g_mfx.in_surf[i] plane:0];
                g_mfx_out_mtl[i] = [g_mfx_device newTextureWithDescriptor:outDesc iosurface:g_mfx.out_surf[i] plane:0];
                if (!g_mfx_in_mtl[i] || !g_mfx_out_mtl[i]) goto fail;
            }

            g_mfx_scaler = scaler;
            g_mfx.in_w = in_w; g_mfx.in_h = in_h;
            g_mfx.out_w = out_w; g_mfx.out_h = out_h;
            g_mfx.frame_idx = 0;
            while (glGetError() != GL_NO_ERROR) {}
            void_log("[metalfx] active %ux%u -> %ux%u (MTLFXSpatialScaler, 3-slot ring)", in_w, in_h, out_w, out_h);
            return 1;
        }
    }
#else
    (void)dpy; (void)cfg; (void)in_w; (void)in_h; (void)out_w; (void)out_h;
#endif
fail:
    g_mfx.disabled_runtime = 1;
fail_soft:
    s2_mfx_release_targets();
    while (glGetError() != GL_NO_ERROR) {}
    return 0;
}

GLuint s2_ios_metalfx_upscale(EGLDisplay dpy, EGLConfig cfg, GLuint src_tex,
                              uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h) {
    if (!src_tex || !in_w || !in_h || !out_w || !out_h) return 0;
    if (in_w > out_w || in_h > out_h || (in_w == out_w && in_h == out_h)) return 0;
    if (g_mfx.disabled_runtime) return 0;
    if (!s2_mfx_probe(dpy)) return 0;
    if (g_mfx.in_w != in_w || g_mfx.in_h != in_h || g_mfx.out_w != out_w || g_mfx.out_h != out_h ||
        g_mfx.dpy != dpy || !g_mfx.out_tex[0]) {
        if (!s2_mfx_setup(dpy, cfg, in_w, in_h, out_w, out_h)) return 0;
    }
#if S2_HAS_METALFX_SDK
    if (@available(iOS 16.0, *)) {
        uint32_t slot = g_mfx.frame_idx % S2_MFX_RING;
        g_mfx.frame_idx = (slot + 1u) % S2_MFX_RING;
        id<MTLFXSpatialScaler> scaler = (id<MTLFXSpatialScaler>)g_mfx_scaler;
        if (!scaler || !g_mfx_in_mtl[slot] || !g_mfx_out_mtl[slot]) return 0;

        dispatch_semaphore_t sem = g_mfx_inflight;
        if (sem) dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

        glBindFramebuffer(GL_READ_FRAMEBUFFER, g_mfx.src_fbo);
        glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, src_tex, 0);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, g_mfx.in_fbo[slot]);
        glDisable(GL_SCISSOR_TEST);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
        glBlitFramebuffer(0, 0, (GLint)in_w, (GLint)in_h, 0, 0, (GLint)in_w, (GLint)in_h,
                          GL_COLOR_BUFFER_BIT, GL_NEAREST);
        glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glFinish();

        @autoreleasepool {
            scaler.colorTexture = g_mfx_in_mtl[slot];
            scaler.outputTexture = g_mfx_out_mtl[slot];
            id<MTLCommandBuffer> cb = [g_mfx_queue commandBuffer];
            if (!cb) {
                if (sem) dispatch_semaphore_signal(sem);
                return 0;
            }
            if (sem) {
                [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
                    (void)completed;
                    dispatch_semaphore_signal(sem);
                }];
            }
            [scaler encodeToCommandBuffer:cb];
            [cb commit];
            [cb waitUntilCompleted];
        }
        return g_mfx.out_tex[slot];
    }
#endif
    return 0;
}

static int s2_fg_probe(EGLDisplay dpy) {
    if (g_fg.probed) return g_fg.available;
    g_fg.probed = 1;
    g_fg.available = 0;
    @autoreleasepool {
        if (!s2_mfx_ensure_metal_queue(dpy)) return 0;
        if (!g_fg_pso) {
            NSError *err = nil;
            id<MTLLibrary> lib = [g_mfx_device newLibraryWithSource:kS2FrameGenMSL options:nil error:&err];
            if (!lib) {
                void_log("[framegen] MSL compile failed: %s", err ? err.localizedDescription.UTF8String : "unknown");
                return 0;
            }
            id<MTLFunction> fn = [lib newFunctionWithName:@"s2_fg_interp"];
            if (!fn) return 0;
            g_fg_pso = [g_mfx_device newComputePipelineStateWithFunction:fn error:&err];
            if (!g_fg_pso) {
                void_log("[framegen] compute PSO failed: %s", err ? err.localizedDescription.UTF8String : "unknown");
                return 0;
            }
        }
        g_fg.available = 1;
        void_log("[framegen] Metal GPU 30->60 Frame Interpolation ready on %s", g_mfx_device.name.UTF8String);
        return 1;
    }
}

static int s2_fg_setup(EGLDisplay dpy, EGLConfig cfg, uint32_t w, uint32_t h) {
    @autoreleasepool {
        s2_fg_release_targets();
        g_fg.dpy = dpy;
        EGLConfig use_cfg = s2_mfx_pick_pbuf_cfg(dpy, cfg);

        glGenFramebuffers(1, &g_fg.src_fbo);
        g_fg.curr_surf = s2_mfx_create_iosurface(w, h);
        g_fg.mid_surf = s2_mfx_create_iosurface(w, h);
        if (!g_fg.curr_surf || !g_fg.mid_surf) goto fail;

        g_fg.curr_pbuf = s2_mfx_wrap_iosurface(dpy, use_cfg, g_fg.curr_surf, w, h,
                                               EGL_IOSURFACE_WRITE_HINT_ANGLE | EGL_IOSURFACE_READ_HINT_ANGLE);
        g_fg.mid_pbuf = s2_mfx_wrap_iosurface(dpy, use_cfg, g_fg.mid_surf, w, h,
                                              EGL_IOSURFACE_READ_HINT_ANGLE);
        if (g_fg.curr_pbuf == EGL_NO_SURFACE || g_fg.mid_pbuf == EGL_NO_SURFACE) goto fail;

        glActiveTexture(GL_TEXTURE31);
        glGenTextures(1, &g_fg.curr_tex);
        glBindTexture(GL_TEXTURE_2D, g_fg.curr_tex);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        if (!eglBindTexImage(dpy, g_fg.curr_pbuf, EGL_BACK_BUFFER)) goto fail;

        glGenTextures(1, &g_fg.mid_tex);
        glBindTexture(GL_TEXTURE_2D, g_fg.mid_tex);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        if (!eglBindTexImage(dpy, g_fg.mid_pbuf, EGL_BACK_BUFFER)) goto fail;
        glBindTexture(GL_TEXTURE_2D, 0);

        glGenFramebuffers(1, &g_fg.curr_fbo);
        glBindFramebuffer(GL_FRAMEBUFFER, g_fg.curr_fbo);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, g_fg.curr_tex, 0);
        GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        if (st != GL_FRAMEBUFFER_COMPLETE) goto fail;

        MTLTextureDescriptor *desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:w
                                                              height:h
                                                           mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        desc.storageMode = MTLStorageModeShared;
        g_fg_curr_mtl = [g_mfx_device newTextureWithDescriptor:desc iosurface:g_fg.curr_surf plane:0];
        g_fg_mid_mtl = [g_mfx_device newTextureWithDescriptor:desc iosurface:g_fg.mid_surf plane:0];

        MTLTextureDescriptor *prevDesc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:w
                                                              height:h
                                                           mipmapped:NO];
        prevDesc.usage = MTLTextureUsageShaderRead;
        prevDesc.storageMode = MTLStorageModePrivate;
        g_fg_prev_mtl = [g_mfx_device newTextureWithDescriptor:prevDesc];

        if (!g_fg_curr_mtl || !g_fg_mid_mtl || !g_fg_prev_mtl) goto fail;
        g_fg.w = w; g_fg.h = h;
        g_fg.has_prev = 0;
        while (glGetError() != GL_NO_ERROR) {}
        return 1;
    }
fail:
    g_fg.disabled_runtime = 1;
    s2_fg_release_targets();
    while (glGetError() != GL_NO_ERROR) {}
    return 0;
}

GLuint s2_ios_framegen_interpolate(EGLDisplay dpy, EGLConfig cfg, GLuint curr_tex,
                                   uint32_t w, uint32_t h) {
    if (!s2_ios_framegen_active() || !curr_tex || !w || !h) return 0;
    if (g_fg.disabled_runtime) return 0;
    if (!s2_fg_probe(dpy)) return 0;
    if (g_fg.w != w || g_fg.h != h || g_fg.dpy != dpy || !g_fg.mid_tex) {
        if (!s2_fg_setup(dpy, cfg, w, h)) return 0;
    }

    glBindFramebuffer(GL_READ_FRAMEBUFFER, g_fg.src_fbo);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, curr_tex, 0);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, g_fg.curr_fbo);
    glDisable(GL_SCISSOR_TEST);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
    glBlitFramebuffer(0, 0, (GLint)w, (GLint)h, 0, 0, (GLint)w, (GLint)h,
                      GL_COLOR_BUFFER_BIT, GL_NEAREST);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glFinish();

    int produced_mid = 0;
    @autoreleasepool {
        id<MTLCommandBuffer> cb = [g_mfx_queue commandBuffer];
        if (!cb) return 0;
        if (g_fg.has_prev && g_fg_pso) {
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            if (ce) {
                [ce setComputePipelineState:g_fg_pso];
                [ce setTexture:g_fg_prev_mtl atIndex:0];
                [ce setTexture:g_fg_curr_mtl atIndex:1];
                [ce setTexture:g_fg_mid_mtl atIndex:2];
                MTLSize tg = MTLSizeMake(16, 16, 1);
                MTLSize groups = MTLSizeMake((w + 15u) / 16u, (h + 15u) / 16u, 1);
                [ce dispatchThreadgroups:groups threadsPerThreadgroup:tg];
                [ce endEncoding];
                produced_mid = 1;
            }
        }
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        if (be) {
            [be copyFromTexture:g_fg_curr_mtl
                    sourceSlice:0
                    sourceLevel:0
                   sourceOrigin:MTLOriginMake(0, 0, 0)
                     sourceSize:MTLSizeMake(w, h, 1)
                      toTexture:g_fg_prev_mtl
               destinationSlice:0
               destinationLevel:0
              destinationOrigin:MTLOriginMake(0, 0, 0)];
            [be endEncoding];
        }
        [cb commit];
        [cb waitUntilCompleted];
    }
    g_fg.has_prev = 1;
    return produced_mid ? g_fg.mid_tex : 0;
}

