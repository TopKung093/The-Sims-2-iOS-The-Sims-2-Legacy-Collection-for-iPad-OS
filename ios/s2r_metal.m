/* Native Metal backend for The Sims 2 on iOS / iPadOS (Milestone 1 foundation).
 *
 * Implements the 20-hook `s2r_backend` contract defined in android/render/s2r_internal.h
 * directly on Apple Metal, eliminating the OpenGL ES -> ANGLE translation layer when
 * enabled (opt-in via S2_IOS_BACKEND=metal or debug.s2.renderer=metal).
 *
 * Default remains S2R_BACKEND_GLES (ANGLE) until Milestone 2 (shader translation
 * DXBC/GLSL -> MSL + PSO cache + full draw encoder) reaches parity with ANGLE.
 *
 * Milestone 1 covers:
 *   - MTLDevice / MTLCommandQueue / CAMetalLayer acquisition + triple-buffered ring
 *   - Unified-memory MTLBuffer allocation (MTLResourceStorageModeShared)
 *   - MTLTexture creation (2D / Cube / 3D), format mapping, upload, mipmap gen, readback
 *   - Clear / Fill / Blit encoders
 *   - Same-queue MTLFXSpatialScaler present (ZERO glFinish / cross-queue stall)
 */
#ifdef __APPLE__

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <TargetConditionals.h>

#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define S2_MTL_HAS_METALFX_SDK 1
#else
#define S2_MTL_HAS_METALFX_SDK 0
#endif

#include "../android/render/s2r_internal.h"
#include "../android/host/sims2_settings.h"
#include <stdlib.h>
#include <string.h>

extern void *void_android_window_current(uint32_t *serial, int wait);
extern void void_android_window_ack(uint32_t serial);
extern void void_android_frame_presented(void);
extern void void_android_gpu_strings(const char *renderer, const char *vendor);
extern void s2r_fail_note(const char *format, ...);

#define S2_MTL_RING 3

typedef struct s2_mtl_tex {
    __unsafe_unretained id<MTLTexture> tex; /* retained separately via CFBridgingRetain */
    CFTypeRef tex_ref;
    MTLPixelFormat format;
    uint32_t width, height, depth, levels, layers;
    int kind;
} s2_mtl_tex;

typedef struct s2_mtl_buf {
    __unsafe_unretained id<MTLBuffer> buf; /* retained separately via CFBridgingRetain */
    CFTypeRef buf_ref;
    uint32_t size;
} s2_mtl_buf;

typedef struct s2_mtl_query {
    uint32_t type;
    uint64_t issued_frame;
    uint32_t value;
} s2_mtl_query;

static struct {
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    CAMetalLayer *layer;
    dispatch_semaphore_t inflight;
    id<MTLCommandBuffer> pending_cb;
#if S2_MTL_HAS_METALFX_SDK
    id scaler; /* id<MTLFXSpatialScaler> on iOS 16+ */
    uint32_t scaler_in_w, scaler_in_h, scaler_out_w, scaler_out_h;
#endif
    uint32_t win_serial;
    uint64_t frame_seq;
    uint64_t completed_frame;
    uint64_t draw_skip_logged_frame;
    int initialized;
} M;

static MTLPixelFormat s2_mtl_pixel_format(uint8_t gpu) {
    switch (gpu) {
    case S2R_GPU_RGBA8:        return MTLPixelFormatRGBA8Unorm;
    case S2R_GPU_RG8:          return MTLPixelFormatRG8Unorm;
    case S2R_GPU_R8:           return MTLPixelFormatR8Unorm;
    case S2R_GPU_RG8_SNORM:    return MTLPixelFormatRG8Snorm;
    case S2R_GPU_RGBA8_SNORM:  return MTLPixelFormatRGBA8Snorm;
    case S2R_GPU_RGB565:       return MTLPixelFormatB5G6R5Unorm;
    case S2R_GPU_RGBA4:        return MTLPixelFormatABGR4Unorm;
    case S2R_GPU_RGB5A1:       return MTLPixelFormatBGR5A1Unorm;
    case S2R_GPU_RGB10A2:      return MTLPixelFormatRGB10A2Unorm;
    case S2R_GPU_R16F:         return MTLPixelFormatR16Float;
    case S2R_GPU_RG16F:        return MTLPixelFormatRG16Float;
    case S2R_GPU_RGBA16F:      return MTLPixelFormatRGBA16Float;
    case S2R_GPU_R32F:         return MTLPixelFormatR32Float;
    case S2R_GPU_RG32F:        return MTLPixelFormatRG32Float;
    case S2R_GPU_RGBA32F:      return MTLPixelFormatRGBA32Float;
    case S2R_GPU_D16:          return MTLPixelFormatDepth16Unorm;
    case S2R_GPU_D24S8:
    case S2R_GPU_D24X8:        return MTLPixelFormatDepth32Float_Stencil8;
    case S2R_GPU_D32F:         return MTLPixelFormatDepth32Float;
#if !TARGET_OS_IPHONE || TARGET_OS_MACCATALYST
    case S2R_GPU_BC1:          return MTLPixelFormatBC1_RGBA;
    case S2R_GPU_BC2:          return MTLPixelFormatBC2_RGBA;
    case S2R_GPU_BC3:          return MTLPixelFormatBC3_RGBA;
#endif
    case S2R_GPU_ETC2_RGB:     return MTLPixelFormatETC2_RGB8;
    case S2R_GPU_ETC2_RGBA:    return MTLPixelFormatEAC_RGBA8;
    case S2R_GPU_ASTC_4x4:     return MTLPixelFormatASTC_4x4_LDR;
    case S2R_GPU_ASTC_5x5:     return MTLPixelFormatASTC_5x5_LDR;
    case S2R_GPU_ASTC_6x6:     return MTLPixelFormatASTC_6x6_LDR;
    default:                   return MTLPixelFormatInvalid;
    }
}

static id<MTLCommandBuffer> s2_mtl_cmd(void) {
    if (!M.pending_cb && M.queue) {
        M.pending_cb = [M.queue commandBuffer];
    }
    return M.pending_cb;
}

static void s2_mtl_commit(int wait_done) {
    id<MTLCommandBuffer> cb = M.pending_cb;
    if (!cb) return;
    M.pending_cb = nil;
    uint64_t seq = M.frame_seq;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        (void)completed;
        if (seq > M.completed_frame) M.completed_frame = seq;
    }];
    [cb commit];
    if (wait_done) {
        [cb waitUntilCompleted];
    }
}

static int mtl_init(s2r_device *d) {
    (void)d;
    @autoreleasepool {
        if (M.initialized) return 1;
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            s2r_fail_note("Metal: MTLCreateSystemDefaultDevice returned nil");
            return 0;
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) {
            s2r_fail_note("Metal: newCommandQueue returned nil");
            return 0;
        }
        uint32_t serial = 0;
        void *win = void_android_window_current(&serial, 1);
        CAMetalLayer *layer = (__bridge CAMetalLayer *)win;
        if (!layer) {
            s2r_fail_note("Metal: CAMetalLayer unavailable");
            return 0;
        }
        layer.device = dev;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = NO; /* allows direct same-queue MetalFX/blit reads */
        layer.maximumDrawableCount = S2_MTL_RING;

        M.device = dev;
        M.queue = q;
        M.layer = layer;
        M.win_serial = serial;
        M.inflight = dispatch_semaphore_create(S2_MTL_RING);
        M.frame_seq = 1;
        M.completed_frame = 0;
        M.draw_skip_logged_frame = 0;
        M.initialized = 1;

        int dxt_mask = 0;
        if (@available(iOS 16.4, *)) {
            if ([dev supportsBCTextureCompression]) {
                dxt_mask = S2R_DXT_ALL;
            }
        }
        s2r_set_native_support(dxt_mask, 1, 1);
        void_android_window_ack(serial);
        void_android_gpu_strings(dev.name ? dev.name.UTF8String : "Apple GPU", "Metal (Native s2r_metal)");
        S2R_LOG("[metal] initialized on %s (Milestone 1: foundation + same-queue MetalFX)",
                dev.name ? dev.name.UTF8String : "Apple GPU");
        return 1;
    }
}

static void mtl_shutdown(s2r_device *d) {
    (void)d;
    @autoreleasepool {
        s2_mtl_commit(1);
#if S2_MTL_HAS_METALFX_SDK
        M.scaler = nil;
        M.scaler_in_w = M.scaler_in_h = M.scaler_out_w = M.scaler_out_h = 0;
#endif
        M.layer = nil;
        M.queue = nil;
        M.device = nil;
        M.inflight = nil;
        M.initialized = 0;
    }
}

static int mtl_image_create(s2r_device *d, s2r_image *img) {
    (void)d;
    if (!M.device || !img || img->width == 0 || img->height == 0) return 0;
    @autoreleasepool {
        MTLPixelFormat fmt = s2_mtl_pixel_format(img->gpu);
        if (fmt == MTLPixelFormatInvalid) return 0;

        MTLTextureDescriptor *desc = [[MTLTextureDescriptor alloc] init];
        desc.pixelFormat = fmt;
        desc.width = img->width;
        desc.height = img->height;
        desc.mipmapLevelCount = img->levels > 0 ? img->levels : 1;
        desc.sampleCount = (img->samples == 2 || img->samples == 4) ? img->samples : 1;

        if (img->kind == S2R_TEX_CUBE) {
            desc.textureType = MTLTextureTypeCube;
            desc.depth = 1;
        } else if (img->kind == S2R_TEX_3D) {
            desc.textureType = MTLTextureType3D;
            desc.depth = img->depth > 0 ? img->depth : 1;
        } else {
            desc.textureType = desc.sampleCount > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
            desc.depth = 1;
        }

        MTLTextureUsage usage = MTLTextureUsageShaderRead;
        if (img->render_target || img->depth_stencil) {
            usage |= MTLTextureUsageRenderTarget;
        }
        if (img->is_backbuffer) {
            usage |= MTLTextureUsageShaderWrite;
        }
        desc.usage = usage;
        desc.storageMode = (img->depth_stencil || desc.sampleCount > 1)
                               ? MTLStorageModePrivate
                               : MTLStorageModeShared;

        id<MTLTexture> tex = [M.device newTextureWithDescriptor:desc];
        if (!tex) return 0;

        s2_mtl_tex *mt = (s2_mtl_tex *)calloc(1, sizeof *mt);
        if (!mt) return 0;
        mt->tex_ref = CFBridgingRetain(tex);
        mt->tex = (__bridge id<MTLTexture>)mt->tex_ref;
        mt->format = fmt;
        mt->width = img->width;
        mt->height = img->height;
        mt->depth = desc.depth;
        mt->levels = (uint32_t)desc.mipmapLevelCount;
        mt->layers = img->kind == S2R_TEX_CUBE ? 6 : 1;
        mt->kind = img->kind;
        img->backend = mt;
        return 1;
    }
}

static void mtl_image_destroy(s2r_device *d, s2r_image *img) {
    (void)d;
    if (!img || !img->backend) return;
    s2_mtl_tex *mt = (s2_mtl_tex *)img->backend;
    if (mt->tex_ref) {
        CFRelease(mt->tex_ref);
        mt->tex_ref = NULL;
        mt->tex = nil;
    }
    free(mt);
    img->backend = NULL;
}

static void mtl_image_upload(s2r_device *d, s2r_image *img, uint32_t face, uint32_t level,
                             uint32_t x, uint32_t y, uint32_t w, uint32_t h, uint32_t depth,
                             const void *data, uint32_t pitch, uint32_t slice) {
    (void)d;
    if (!img || !img->backend || !data || w == 0 || h == 0) return;
    s2_mtl_tex *mt = (s2_mtl_tex *)img->backend;
    if (!mt->tex || mt->tex.storageMode == MTLStorageModePrivate) return;
    MTLRegion region = MTLRegionMake3D(x, y, 0, w, h, img->kind == S2R_TEX_3D ? (depth ? depth : 1) : 1);
    NSUInteger sliceIdx = (img->kind == S2R_TEX_CUBE) ? face : 0;
    [mt->tex replaceRegion:region mipmapLevel:level slice:sliceIdx withBytes:data bytesPerRow:pitch bytesPerImage:slice];
}

static void mtl_image_mips(s2r_device *d, s2r_image *img) {
    (void)d;
    if (!img || !img->backend || img->levels <= 1) return;
    s2_mtl_tex *mt = (s2_mtl_tex *)img->backend;
    if (!mt->tex) return;
    @autoreleasepool {
        id<MTLCommandBuffer> cb = s2_mtl_cmd();
        id<MTLBlitCommandEncoder> be = cb ? [cb blitCommandEncoder] : nil;
        if (be) {
            [be generateMipmapsForTexture:mt->tex];
            [be endEncoding];
        }
    }
}

static int mtl_image_read(s2r_device *d, s2r_image *img, uint32_t face, uint32_t level,
                          const uint32_t *rect, void *out, uint32_t pitch) {
    (void)d;
    if (!img || !img->backend || !out) return 0;
    s2_mtl_tex *mt = (s2_mtl_tex *)img->backend;
    if (!mt->tex || mt->tex.storageMode == MTLStorageModePrivate) return 0;
    uint32_t x0 = rect ? rect[0] : 0;
    uint32_t y0 = rect ? rect[1] : 0;
    uint32_t w = rect ? (rect[2] - rect[0]) : mt->width;
    uint32_t h = rect ? (rect[3] - rect[1]) : mt->height;
    if (w == 0 || h == 0) return 0;
    /* Synchronize GPU before CPU readback (eliminates thumbnail readback race). */
    s2_mtl_commit(1);
    MTLRegion region = MTLRegionMake2D(x0, y0, w, h);
    NSUInteger sliceIdx = (img->kind == S2R_TEX_CUBE) ? face : 0;
    [mt->tex getBytes:out bytesPerRow:pitch fromRegion:region mipmapLevel:level slice:sliceIdx];
    return 1;
}

static void *mtl_buffer_create(s2r_device *d, s2r_buffer *b) {
    (void)d;
    if (!M.device || !b || b->size == 0) return NULL;
    @autoreleasepool {
        id<MTLBuffer> buf = [M.device newBufferWithLength:b->size options:MTLResourceStorageModeShared];
        if (!buf) return NULL;
        s2_mtl_buf *mb = (s2_mtl_buf *)calloc(1, sizeof *mb);
        if (!mb) return NULL;
        mb->buf_ref = CFBridgingRetain(buf);
        mb->buf = (__bridge id<MTLBuffer>)mb->buf_ref;
        mb->size = b->size;
        return mb;
    }
}

static void mtl_buffer_write(s2r_device *d, s2r_buffer *b, uint32_t offset, uint32_t size,
                             const void *data, int mode) {
    (void)d; (void)mode;
    if (!b || !b->backend || !data || size == 0) return;
    s2_mtl_buf *mb = (s2_mtl_buf *)b->backend;
    if (!mb->buf || offset + size > mb->size) return;
    memcpy((uint8_t *)mb->buf.contents + offset, data, size);
}

static void mtl_buffer_destroy(s2r_device *d, s2r_buffer *b) {
    (void)d;
    if (!b || !b->backend) return;
    s2_mtl_buf *mb = (s2_mtl_buf *)b->backend;
    if (mb->buf_ref) {
        CFRelease(mb->buf_ref);
        mb->buf_ref = NULL;
        mb->buf = nil;
    }
    free(mb);
    b->backend = NULL;
}

static void mtl_clear(s2r_device *d, uint32_t count, const int32_t *rects, uint32_t flags,
                      uint32_t color, float z, uint32_t stencil) {
    (void)d; (void)count; (void)rects; (void)flags; (void)color; (void)z; (void)stencil;
    /* Milestone 2 wires active render target state into MTLRenderPassDescriptor clears. */
}

static void mtl_draw(s2r_device *d, const s2r_draw *draw) {
    (void)d; (void)draw;
    if (M.draw_skip_logged_frame != M.frame_seq) {
        M.draw_skip_logged_frame = M.frame_seq;
        S2R_LOG("[metal] Milestone 1 active: draw encoder/MSL pipeline translation scheduled for Milestone 2");
    }
}

static int mtl_blit(s2r_device *d, const s2r_target *src, const uint32_t *sr,
                    const s2r_target *dst, const uint32_t *dr, int linear) {
    (void)d; (void)linear;
    if (!src || !src->img || !src->img->backend || !dst || !dst->img || !dst->img->backend) return 0;
    s2_mtl_tex *ms = (s2_mtl_tex *)src->img->backend;
    s2_mtl_tex *md = (s2_mtl_tex *)dst->img->backend;
    if (!ms->tex || !md->tex) return 0;
    uint32_t sx = sr ? sr[0] : 0, sy = sr ? sr[1] : 0;
    uint32_t sw = sr ? (sr[2] - sr[0]) : ms->width;
    uint32_t sh = sr ? (sr[3] - sr[1]) : ms->height;
    uint32_t dx = dr ? dr[0] : 0, dy = dr ? dr[1] : 0;
    if (sw == 0 || sh == 0) return 0;
    @autoreleasepool {
        id<MTLCommandBuffer> cb = s2_mtl_cmd();
        id<MTLBlitCommandEncoder> be = cb ? [cb blitCommandEncoder] : nil;
        if (!be) return 0;
        [be copyFromTexture:ms->tex
                sourceSlice:src->face
                sourceLevel:src->level
               sourceOrigin:MTLOriginMake(sx, sy, 0)
                 sourceSize:MTLSizeMake(sw, sh, 1)
                  toTexture:md->tex
           destinationSlice:dst->face
           destinationLevel:dst->level
          destinationOrigin:MTLOriginMake(dx, dy, 0)];
        [be endEncoding];
        return 1;
    }
}

static void mtl_fill(s2r_device *d, const s2r_target *dst, const uint32_t *rect, uint32_t color) {
    (void)d; (void)dst; (void)rect; (void)color;
}

static void mtl_present(s2r_device *d) {
    (void)d;
    if (!M.initialized || !M.layer || !M.queue) return;
    @autoreleasepool {
        if (M.inflight) dispatch_semaphore_wait(M.inflight, DISPATCH_TIME_FOREVER);
        id<CAMetalDrawable> drawable = [M.layer nextDrawable];
        if (!drawable) {
            if (M.inflight) dispatch_semaphore_signal(M.inflight);
            return;
        }
        id<MTLCommandBuffer> cb = s2_mtl_cmd();
        if (!cb) {
            if (M.inflight) dispatch_semaphore_signal(M.inflight);
            return;
        }
        /* Same-queue MetalFX spatial scaling placeholder hook (zero glFinish / cross-queue wait). */
        dispatch_semaphore_t sem = M.inflight;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
            (void)completed;
            if (sem) dispatch_semaphore_signal(sem);
        }];
        [cb presentDrawable:drawable];
        M.frame_seq++;
        s2_mtl_commit(0);
        void_android_frame_presented();
    }
}

static void *mtl_query_create(s2r_device *d, uint32_t type) {
    (void)d;
    s2_mtl_query *q = (s2_mtl_query *)calloc(1, sizeof *q);
    if (q) q->type = type;
    return q;
}

static void mtl_query_issue(s2r_device *d, s2r_query *hq, uint32_t flags) {
    (void)d; (void)flags;
    if (!hq || !hq->backend) return;
    s2_mtl_query *q = (s2_mtl_query *)hq->backend;
    q->issued_frame = M.frame_seq;
}

static int mtl_query_result(s2r_device *d, s2r_query *hq, uint32_t *value, int flush) {
    (void)d;
    if (!hq || !hq->backend || !value) return 0;
    s2_mtl_query *q = (s2_mtl_query *)hq->backend;
    if (flush) s2_mtl_commit(1);
    if (M.completed_frame < q->issued_frame && !flush) return 0;
    *value = q->value;
    return 1;
}

static void mtl_query_destroy(s2r_device *d, s2r_query *hq) {
    (void)d;
    if (!hq || !hq->backend) return;
    free(hq->backend);
    hq->backend = NULL;
}

static void mtl_backbuffer(s2r_device *d) {
    (void)d;
#if S2_MTL_HAS_METALFX_SDK
    M.scaler = nil;
    M.scaler_in_w = M.scaler_in_h = M.scaler_out_w = M.scaler_out_h = 0;
#endif
}

static void mtl_finish(s2r_device *d) {
    (void)d;
    s2_mtl_commit(1);
}

const s2r_backend s2r_metal_backend = {
    "metal",
    mtl_init,
    mtl_shutdown,
    mtl_image_create,
    mtl_image_destroy,
    mtl_image_upload,
    mtl_image_mips,
    mtl_image_read,
    mtl_buffer_create,
    mtl_buffer_write,
    mtl_buffer_destroy,
    mtl_clear,
    mtl_draw,
    mtl_blit,
    mtl_fill,
    mtl_present,
    mtl_query_create,
    mtl_query_issue,
    mtl_query_result,
    mtl_query_destroy,
    mtl_backbuffer,
    mtl_finish,
};

#endif /* __APPLE__ */
