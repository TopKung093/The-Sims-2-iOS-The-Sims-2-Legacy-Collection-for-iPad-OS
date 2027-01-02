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

static s2_metalfx_gl_state g_mfx = {0};
static id<MTLDevice> g_mfx_device = nil;
static id<MTLCommandQueue> g_mfx_queue = nil;
static id<MTLTexture> g_mfx_in_mtl[S2_MFX_RING];
static id<MTLTexture> g_mfx_out_mtl[S2_MFX_RING];
static dispatch_semaphore_t g_mfx_inflight = nil;
#if S2_HAS_METALFX_SDK
static id g_mfx_scaler = nil; /* id<MTLFXSpatialScaler> on iOS 16+ */
#endif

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
        g_mfx.dpy = EGL_NO_DISPLAY;
        g_mfx.pbuf_cfg = NULL;
        g_mfx.disabled_runtime = 0;
        if (!g_mfx_device || !g_mfx_queue) {
            g_mfx.probed = 0;
            g_mfx.available = 0;
        }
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

